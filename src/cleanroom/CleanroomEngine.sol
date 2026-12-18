// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../Enums.sol";
import {BattleEndContext, MonState} from "../Structs.sol";
import {SignedCommitLib} from "../commit-manager/SignedCommitLib.sol";
import {ECDSA} from "../lib/ECDSA.sol";
import {CleanroomCatalog} from "./CleanroomCatalog.sol";
import {CleanroomShellBase} from "./CleanroomShellBase.sol";
import {FrameLib} from "./FrameLib.sol";
import {PackedEntries} from "./PackedEntries.sol";
import {SinglesKernel} from "./SinglesKernel.sol";
import {TeamDescLib} from "./TeamDescLib.sol";

/// @notice The team and reward surface a production game needs from the game layer
///         (GachaTeamRegistry): the roster version and match descriptor of a CPU game or a PvP battle
///         in, the battle-end hook out.
interface ICleanroomRegistry {
    function getCpuMatchDesc(address p0, uint256 p0TeamIndex, address cpu, uint256 cpuConfig)
        external
        view
        returns (uint256 version, uint256 desc);
    function getPvpMatchDesc(address p0, uint256 p0TeamIndex, address p1, uint256 p1TeamIndex)
        external
        view
        returns (uint256 version, uint256 desc);
    function onBattleEnd(bytes32 battleKey) external;
}

/// @title CleanroomEngine
/// @notice Clean-room singles engine: the singles kernel behind its two shells
///         (ARCHITECTURE.md sections 4, 5 and 9).
///         - Stateless CPU shell: start, every entry and settlement in one transaction on a memory
///           frame; no battle storage is read or written, one event is emitted.
///         - Storage-backed PvP shell (CleanroomShellBase): a signed start into a region, then
///           dual-signed turns, staged or executed, committing only dirty words.
contract CleanroomEngine is CleanroomShellBase {
    using FrameLib for uint256;

    uint256 internal constant RAW_ENTRY_BYTES = 19;
    uint256 internal constant SEED_ENTRY_BYTES = 8;
    uint256 internal constant FORFEIT = 0xFF;

    /// @notice A PvP start offer: p0 signs, p1 submits. `nonce` must equal offerNonces[p0]; `deadline` is
    ///         the last block timestamp p1 may submit it at (cancelOffers voids open ones early).
    struct PvpOffer {
        address p0;
        address p1;
        uint16 p0Team;
        uint16 p1Team;
        address endHook;
        uint64 nonce;
        uint64 deadline;
    }

    bytes32 internal constant PVP_OFFER_TYPEHASH =
        keccak256("PvpOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce,uint64 deadline)");

    /// @notice The game-layer registry (teams and rewards). Set once: it is constructed against this
    ///         engine's address, so it cannot be an immutable here.
    ICleanroomRegistry public registry;

    /// @dev Transient settlement snapshot the registry's battle-end callbacks read (one CPU game per
    ///      call): +0 CORE | +1 p0 address, p0 team index @160 | +2 cpu address, phantom index @160
    ///      | +3 P1 (actives) | +4..+11 per lane: folded stats (5 x 24) | base stamina 4 @120
    ///      | base stats (5 x 12) @128; stat order attack, defense, spAtk, spDef, speed.
    uint256 internal constant SETTLE_SLOT = uint256(keccak256("chomp.cleanroom.settle"));

    /// @notice A stateless CPU game settled. `packed`: winner side (0 p0, 1 cpu) bit 0 | entries run 16 @1
    ///         | p0 team index 16 @17 | roster version 16 @33 | KO bitmap 8 @49 | turn id 16 @57 |
    ///         seed low 64 @73. `desc` is the match descriptor (TeamDescLib; p0's team low, the CPU's
    ///         high): with the roster version it rebuilds both teams as played, whatever the player
    ///         edits later. The moves are the call's calldata.
    event CpuBattle(address indexed player, uint256 packed, uint256 desc);

    error NoWinner();
    error BadSalts();
    error RegistrySet();

    constructor(CleanroomCatalog _catalog) CleanroomShellBase(_catalog) {}

    function setRegistry(ICleanroomRegistry r) external onlyOwner {
        if (address(registry) != address(0)) {
            revert RegistrySet();
        }
        registry = r;
    }

    // =========================================================================================
    // Stateless CPU shell
    // =========================================================================================

    /// @notice Production entry: a 16-byte seed once per game, then 8-byte entries
    ///         [p0 move 1 | p0 extra 2 | turn salt 2 | cpu move 1 | cpu extra 2]. Turn salts must
    ///         strictly increase; turn rng = keccak(seed || turn salt, 0).
    function playCpuGame(address cpu, uint256 teamIndices, bytes16 seed, bytes calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _cpuFrame(msg.sender, cpu, teamIndices);
        uint256 i;
        (winnerPlusOne, i) = _runSeeded(f, seed, entries);
        _settleCpu(f, winnerPlusOne, i, teamIndices, uint64(uint128(seed)));
    }

    /// @notice Raw-salt entry for replaying historical games (13-byte p0 salts, CPU salt 0): 19-byte
    ///         entries [p0 move 1 | p0 extra 2 | p0 salt 13 | cpu move 1 | cpu extra 2]; turn rng is the
    ///         legacy keccak(p0Salt, 0).
    function playCpuGameRaw(address cpu, uint256 teamIndices, bytes calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _cpuFrame(msg.sender, cpu, teamIndices);
        uint256 i;
        (winnerPlusOne, i) = _runRaw(f, entries, entries.length / RAW_ENTRY_BYTES);
        _settleCpu(f, winnerPlusOne, i, teamIndices, 0);
    }

    /// @notice Production CPU game against the game-layer registry: p0's live team and a CPU side
    ///         configured in calldata (mon ids, facets, move selections; see getPackedMatch), the
    ///         seeded entries of playCpuGame, and the registry's battle-end rewards, all in one tx.
    function playCpuGameRegistry(
        address cpu,
        uint256 teamIndex,
        uint256 cpuConfig,
        bytes16 seed,
        bytes calldata entries
    ) external returns (uint256 winnerPlusOne) {
        uint256 f = _registryFrame(cpu, teamIndex, cpuConfig);
        uint256 i;
        (winnerPlusOne, i) = _runSeeded(f, seed, entries);
        _settleCpuRegistry(f, cpu, teamIndex, winnerPlusOne, i, cpuConfig, uint64(uint128(seed)));
    }

    /// @notice Raw-salt twin of playCpuGameRegistry for replaying recorded games (19-byte entries).
    function playCpuGameRegistryRaw(address cpu, uint256 teamIndex, uint256 cpuConfig, bytes calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _registryFrame(cpu, teamIndex, cpuConfig);
        uint256 i;
        (winnerPlusOne, i) = _runRaw(f, entries, entries.length / RAW_ENTRY_BYTES);
        _settleCpuRegistry(f, cpu, teamIndex, winnerPlusOne, i, cpuConfig, 0);
    }

    /// @notice Packed-entry twin of playCpuGame: `packed` is an 8-byte seed then a bit-packed stream of
    ///         fixed 5-bit side codes with implicit per-turn salts (PackedEntries).
    function playCpuGamePacked(address cpu, uint256 teamIndices, bytes calldata packed)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _cpuFrame(msg.sender, cpu, teamIndices);
        uint256 i;
        (winnerPlusOne, i) = _runPackedFixed(f, packed);
        _settleCpu(f, winnerPlusOne, i, teamIndices, PackedEntries.seedOf(packed));
    }

    /// @notice playCpuGamePacked without ABI encoding: after the selector, calldata is
    ///         `cpu 20 | teamIndices 4 | packed` (no argument words, offset, length or padding).
    function playCpuGamePackedCompact() external returns (uint256 winnerPlusOne) {
        address cpu;
        uint256 teamIndices;
        assembly ("memory-safe") {
            cpu := shr(96, calldataload(4))
            teamIndices := shr(224, calldataload(24))
        }
        bytes calldata packed = msg.data[28:];
        uint256 f = _cpuFrame(msg.sender, cpu, teamIndices);
        uint256 i;
        (winnerPlusOne, i) = _runPackedFixed(f, packed);
        _settleCpu(f, winnerPlusOne, i, teamIndices, PackedEntries.seedOf(packed));
    }

    /// @notice Prefix-code variant of playCpuGamePacked (PackedEntries singles prefix codes).
    function playCpuGamePackedPrefix(address cpu, uint256 teamIndices, bytes calldata packed)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _cpuFrame(msg.sender, cpu, teamIndices);
        uint256 i;
        (winnerPlusOne, i) = _runPackedPrefix(f, packed);
        _settleCpu(f, winnerPlusOne, i, teamIndices, PackedEntries.seedOf(packed));
    }

    /// @notice Packed-entry twin of playCpuGameRegistry (fixed 5-bit side codes).
    function playCpuGameRegistryPacked(address cpu, uint256 teamIndex, uint256 cpuConfig, bytes calldata packed)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _registryFrame(cpu, teamIndex, cpuConfig);
        uint256 i;
        (winnerPlusOne, i) = _runPackedFixed(f, packed);
        _settleCpuRegistry(f, cpu, teamIndex, winnerPlusOne, i, cpuConfig, PackedEntries.seedOf(packed));
    }

    /// @dev Stashes the final frame for the registry's callbacks, runs its battle-end rewards, emits.
    function _settleCpuRegistry(
        uint256 f,
        address cpu,
        uint256 teamIndex,
        uint256 winnerPlusOne,
        uint256 entriesRun,
        uint256 cpuConfig,
        uint256 seedLow
    ) internal {
        if (winnerPlusOne == 0) {
            revert NoWinner();
        }
        uint256 base = SETTLE_SLOT;
        uint256 c = f.core();
        uint256 a = uint256(uint160(msg.sender)) | (teamIndex << 160);
        uint256 b = uint256(uint160(cpu)) | (uint256(uint16(uint160(msg.sender))) << 160);
        uint256 p1w = f.word(FrameLib.W_P1);
        assembly ("memory-safe") {
            tstore(base, c)
            tstore(add(base, 1), a)
            tstore(add(base, 2), b)
            tstore(add(base, 3), p1w)
        }
        for (uint256 l; l < 8; ++l) {
            uint256 s = f.word(FrameLib.W_STATIC_S + l);
            uint256 v = FrameLib.baseStaminaOf(s) << 120;
            for (uint256 k; k < 5; ++k) {
                v |= (SinglesKernel.foldStat(f, l, k, 0) << (k * FrameLib.EFFSTAT_BITS))
                    | (FrameLib.baseStatOf(s, k) << (128 + 12 * k));
            }
            assembly ("memory-safe") {
                tstore(add(base, add(4, l)), v)
            }
        }
        bytes32 key = keccak256(abi.encode(msg.sender, cpu, block.timestamp, teamIndex, cpuConfig));
        registry.onBattleEnd(key);
        _emitCpuBattle(f, winnerPlusOne, entriesRun, teamIndex, seedLow);
    }

    // ---- Legacy views the registry's battle-end code calls back (served from the settlement stash) ----

    function getBattleEndContext(bytes32) external view returns (BattleEndContext memory ctx) {
        uint256 base = SETTLE_SLOT;
        uint256 c;
        uint256 a;
        uint256 b;
        uint256 p1w;
        assembly ("memory-safe") {
            c := tload(base)
            a := tload(add(base, 1))
            b := tload(add(base, 2))
            p1w := tload(add(base, 3))
        }
        ctx.p0 = address(uint160(a));
        ctx.p1 = address(uint160(b));
        ctx.p0TeamIndex = uint16(a >> 160);
        ctx.p1TeamIndex = uint16(b >> 160);
        uint256 w = FrameLib.winnerOf(c);
        ctx.winner = w == 1 ? ctx.p0 : (w == 2 ? ctx.p1 : address(0));
        uint256 ko = FrameLib.koMask(c);
        ctx.p0KOBitmap = uint8(ko & 0xF);
        ctx.p1KOBitmap = uint8(ko >> 4);
        ctx.p0ActiveMonIndex = uint8(FrameLib.activeOf(p1w, 0));
        ctx.p1ActiveMonIndex = uint8(FrameLib.activeOf(p1w, 1));
        ctx.turnId = uint64(FrameLib.turnIdOf(c));
    }

    function getMonStatesForSide(bytes32, uint256 playerIndex) external view returns (MonState[] memory states) {
        states = new MonState[](4);
        for (uint256 m; m < 4; ++m) {
            states[m] = _stashedState((playerIndex << 2) | m);
        }
    }

    function getMonStateForBattle(bytes32, uint256 playerIndex, uint256 monIndex, MonStateIndexName stateVarIndex)
        external
        view
        returns (int32)
    {
        MonState memory st = _stashedState((playerIndex << 2) | monIndex);
        if (stateVarIndex == MonStateIndexName.Hp) {
            return st.hpDelta;
        }
        if (stateVarIndex == MonStateIndexName.Stamina) {
            return st.staminaDelta;
        }
        if (stateVarIndex == MonStateIndexName.Speed) {
            return st.speedDelta;
        }
        if (stateVarIndex == MonStateIndexName.Attack) {
            return st.attackDelta;
        }
        if (stateVarIndex == MonStateIndexName.Defense) {
            return st.defenceDelta;
        }
        if (stateVarIndex == MonStateIndexName.SpecialAttack) {
            return st.specialAttackDelta;
        }
        if (stateVarIndex == MonStateIndexName.SpecialDefense) {
            return st.specialDefenceDelta;
        }
        if (stateVarIndex == MonStateIndexName.IsKnockedOut) {
            return st.isKnockedOut ? int32(1) : int32(0);
        }
        if (stateVarIndex == MonStateIndexName.ShouldSkipTurn) {
            return st.shouldSkipTurn ? int32(1) : int32(0);
        }
        return 0;
    }

    function _stashedState(uint256 l) internal view returns (MonState memory st) {
        uint256 base = SETTLE_SLOT;
        uint256 c;
        uint256 v;
        assembly ("memory-safe") {
            c := tload(base)
            v := tload(add(base, add(4, l)))
        }
        uint256 ln = FrameLib.laneOf(c, l);
        st.hpDelta = int32(FrameLib.hpDeltaOf(ln));
        st.staminaDelta = int32(int256(FrameLib.staminaOf(ln)) - int256((v >> 120) & 0xF));
        st.isKnockedOut = FrameLib.isKo(ln);
        st.shouldSkipTurn = ln & FrameLib.SKIP_BIT != 0;
        st.attackDelta = _statDelta(v, 0);
        st.defenceDelta = _statDelta(v, 1);
        st.specialAttackDelta = _statDelta(v, 2);
        st.specialDefenceDelta = _statDelta(v, 3);
        st.speedDelta = _statDelta(v, 4);
    }

    function _statDelta(uint256 v, uint256 k) internal pure returns (int32) {
        return int32(int256(FrameLib.effStatOf(v, k)) - int256((v >> (128 + 12 * k)) & 0xFFF));
    }

    /// @dev Runs seeded 8-byte entries until game over, a forfeit or the entries run out; returns the
    ///      winner and the number of entries consumed.
    function _runSeeded(uint256 f, bytes16 seed, bytes calldata entries)
        internal
        returns (uint256 winnerPlusOne, uint256 i)
    {
        uint256 n = entries.length / SEED_ENTRY_BYTES;
        uint256 lastSalt;
        for (; i < n; ++i) {
            uint256 e;
            assembly ("memory-safe") {
                e := shr(192, calldataload(add(entries.offset, mul(i, SEED_ENTRY_BYTES))))
            }
            uint256 p0Move = e >> 56;
            if (p0Move == FORFEIT) {
                winnerPlusOne = 2;
                break;
            }
            uint256 salt = (e >> 24) & 0xFFFF;
            if (i != 0 && salt <= lastSalt) {
                revert BadSalts();
            }
            lastSalt = salt;
            uint256 rng;
            if (f.storedFlag() == FrameLib.FLAG_BOTH_ACT) {
                rng = uint256(keccak256(abi.encode((uint256(uint128(seed)) << 16) | salt, uint256(0))));
            }
            winnerPlusOne = SinglesKernel.turn(
                f, p0Move | (((e >> 40) & 0xFFFF) << 8), ((e >> 16) & 0xFF) | ((e & 0xFFFF) << 8), rng
            );
            if (winnerPlusOne != 0) {
                ++i;
                break;
            }
        }
    }

    function _runRaw(uint256 f, bytes calldata entries, uint256 n) internal returns (uint256 winnerPlusOne, uint256 i) {
        for (; i < n; ++i) {
            uint256 e;
            assembly ("memory-safe") {
                e := shr(104, calldataload(add(entries.offset, mul(i, RAW_ENTRY_BYTES))))
            }
            uint256 p0Move = e >> 144;
            if (p0Move == FORFEIT) {
                winnerPlusOne = 2;
                break;
            }
            uint256 rng;
            if (f.storedFlag() == FrameLib.FLAG_BOTH_ACT) {
                rng = uint256(keccak256(abi.encode((e >> 24) & ((1 << 104) - 1), uint256(0))));
            }
            winnerPlusOne = SinglesKernel.turn(
                f, p0Move | (((e >> 128) & 0xFFFF) << 8), ((e >> 16) & 0xFF) | ((e & 0xFFFF) << 8), rng
            );
            if (winnerPlusOne != 0) {
                ++i;
                break;
            }
        }
    }

    /// @dev Runs fixed-width packed turns (10 bits: p0 code 5 | p1 code 5, then any escapes) until game
    ///      over, a forfeit or the stream runs out. Same results and entry count as _runSeeded with salts
    ///      1, 2, 3, ... The turn counter lives in the salt word's low 16 bits.
    function _runPackedFixed(uint256 f, bytes calldata packed) internal returns (uint256 winnerPlusOne, uint256 i) {
        unchecked {
            (uint256 salt, uint256 cur, uint256 end) = PackedEntries.cursors(packed);
            uint256 salt0 = salt;
            while (cur + 10 <= end) {
                uint256 v = PackedEntries.readAt(cur, 10);
                cur += 10;
                (uint256 l0, uint256 l1, uint256 special) = PackedEntries.fixedPair(v);
                if (special != 0) {
                    uint256 c0 = v >> 5;
                    uint256 c1 = v & 31;
                    if (c0 >> 2 == 6 || c1 >> 2 == 6) {
                        winnerPlusOne = 2;
                        break;
                    }
                    if (c0 >= 28) {
                        if (cur + 24 > end) {
                            break;
                        }
                        l0 = PackedEntries.escapeLimb(PackedEntries.readAt(cur, 24));
                        cur += 24;
                    }
                    if (c1 >= 28) {
                        if (cur + 24 > end) {
                            break;
                        }
                        l1 = PackedEntries.escapeLimb(PackedEntries.readAt(cur, 24));
                        cur += 24;
                    }
                }
                uint256 rng;
                if (f.storedFlag() == FrameLib.FLAG_BOTH_ACT) {
                    rng = PackedEntries.saltRng(salt);
                }
                ++salt;
                winnerPlusOne = SinglesKernel.turn(f, l0, l1, rng);
                if (winnerPlusOne != 0) {
                    break;
                }
            }
            // A forfeit or a short stream stops before the increment; a finished turn counts.
            i = salt - salt0;
        }
    }

    /// @dev Prefix-code twin of _runPackedFixed: p0's code then p1's, each 3 to 29 bits.
    function _runPackedPrefix(uint256 f, bytes calldata packed) internal returns (uint256 winnerPlusOne, uint256 i) {
        unchecked {
            (uint256 salt, uint256 cur, uint256 end) = PackedEntries.cursors(packed);
            uint256 salt0 = salt;
            while (true) {
                (uint256 l0, uint256 n0) = PackedEntries.prefixSide(cur);
                if (cur + n0 > end) {
                    break;
                }
                cur += n0;
                if (l0 == PackedEntries.FORFEIT_LIMB) {
                    winnerPlusOne = 2;
                    break;
                }
                (uint256 l1, uint256 n1) = PackedEntries.prefixSide(cur);
                if (cur + n1 > end) {
                    break;
                }
                cur += n1;
                if (l1 == PackedEntries.FORFEIT_LIMB) {
                    winnerPlusOne = 2;
                    break;
                }
                uint256 rng;
                if (f.storedFlag() == FrameLib.FLAG_BOTH_ACT) {
                    rng = PackedEntries.saltRng(salt);
                }
                ++salt;
                winnerPlusOne = SinglesKernel.turn(f, l0, l1, rng);
                if (winnerPlusOne != 0) {
                    break;
                }
            }
            i = salt - salt0;
        }
    }

    function _settleCpu(uint256 f, uint256 winnerPlusOne, uint256 entriesRun, uint256 teamIndices, uint256 seedLow)
        internal
    {
        if (winnerPlusOne == 0) {
            revert NoWinner();
        }
        // The catalog path grants no rewards; playCpuGameRegistry runs the registry's battle-end hook.
        _emitCpuBattle(f, winnerPlusOne, entriesRun, teamIndices, seedLow);
    }

    function _emitCpuBattle(uint256 f, uint256 winnerPlusOne, uint256 entriesRun, uint256 teamIndex, uint256 seedLow)
        internal
    {
        uint256 c = f.core();
        (uint256 version, uint256 desc) = _descOf(f);
        emit CpuBattle(
            msg.sender,
            (winnerPlusOne - 1) | (entriesRun << 1) | ((teamIndex & 0xFFFF) << 17) | (version << 33)
                | (FrameLib.koMask(c) << 49) | (FrameLib.turnIdOf(c) << 57) | (seedLow << 73),
            desc
        );
    }

    function _cpuFrame(address p0, address cpu, uint256 teamIndices) internal view returns (uint256 f) {
        return _catalogFrame(p0, cpu, teamIndices);
    }

    /// @dev The registry's match descriptor for msg.sender against `cpu`, on its current roster version.
    function _registryFrame(address cpu, uint256 teamIndex, uint256 cpuConfig) internal view returns (uint256 f) {
        (uint256 version, uint256 desc) = registry.getCpuMatchDesc(msg.sender, teamIndex, cpu, cpuConfig);
        return _descFrame(msg.sender, cpu, version, desc);
    }

    // =========================================================================================
    // Storage-backed PvP shell (region layout: FrameLib.R_*; a ring word is one (p0 | p1) turn)
    // =========================================================================================

    function _domainNameAndVersion() internal pure override returns (string memory, string memory) {
        return ("CleanroomEngine", "1");
    }

    function _mode() internal pure override returns (uint256) {
        return MODE_SINGLES;
    }

    /// @notice The EIP-712 digest p0 signs for `o`.
    function hashOffer(PvpOffer calldata o) public view returns (bytes32) {
        bytes32 structHash =
            keccak256(abi.encode(PVP_OFFER_TYPEHASH, o.p0, o.p1, o.p0Team, o.p1Team, o.endHook, o.nonce, o.deadline));
        return _hashTypedData(structHash);
    }

    /// @notice Starts a PvP battle in a client-chosen region (free, finished, or stale past
    ///         MAX_BATTLE_DURATION) and snapshots both teams' descriptors into it (one word; TeamDescLib).
    function startPvpSigned(uint256 regionIndex, PvpOffer calldata o, bytes32 r, bytes32 vs)
        external
        returns (uint256 handle)
    {
        uint256 teamIndices = uint256(o.p0Team) | (uint256(o.p1Team) << 16);
        handle = _signedStart(regionIndex, o.p0, o.p1, teamIndices, o.endHook, o.nonce, hashOffer(o), o.deadline, r, vs);
    }

    /// @notice Real-time turn: the committer (p0 on even turns, p1 on odd) submits both moves; the
    ///         revealer's EIP-712 DualSignedReveal signature covers them. Any staged turns run first,
    ///         then this one, in one load and one commit. Same packing as the legacy built-in flow:
    ///         committer in the low 128 bits (move 8 | extra 16 | salt 104), revealer in the high.
    function submitTurnAndExecute(uint256 handle, uint256 packedMoves, bytes32 r, bytes32 vs)
        external
        returns (uint256 winnerPlusOne)
    {
        (uint256 region, uint256 hdr, uint256 state) = _regionHeader(handle);
        (uint256 packed, uint256 turnId) = _validateTurn(handle, hdr, state, packedMoves, r, vs);
        winnerPlusOne = _runSigned(handle, region, hdr, state, packed, turnId);
    }

    /// @notice submitTurnAndExecute without ABI encoding: after the selector, calldata is exactly
    ///         `region index 3 | committer half 16 | revealer half 16 | r 32 | vs 32` (99 bytes,
    ///         big-endian), a half being submitTurnAndExecute's 128-bit side (salt 104 | extra 16 |
    ///         move 8, so its bytes are salt 13 | extra 2 | move 1). The handle's generation is the
    ///         region's current one; the revealer signs the same DualSignedReveal.
    function submitTurnCompact() external returns (uint256 winnerPlusOne) {
        uint256 index;
        uint256 c;
        uint256 rv;
        bytes32 r;
        bytes32 vs;
        assembly ("memory-safe") {
            if iszero(eq(calldatasize(), 103)) {
                revert(0, 0)
            }
            index := shr(232, calldataload(4))
            c := shr(128, calldataload(7))
            rv := shr(128, calldataload(23))
            r := calldataload(39)
            vs := calldataload(71)
        }
        (uint256 region, uint256 hdr, uint256 state, uint256 handle) = _headerAt(index);
        (uint256 packed, uint256 turnId) = _validateTurn(handle, hdr, state, c | (rv << 128), r, vs);
        winnerPlusOne = _runSigned(handle, region, hdr, state, packed, turnId);
    }

    /// @notice Stages a signed turn without executing it (one ring word); executeBuffered or the
    ///         next submitTurnAndExecute runs it.
    function submitTurn(uint256 handle, uint256 packedMoves, bytes32 r, bytes32 vs) external {
        (uint256 region, uint256 hdr, uint256 state) = _stagingHeader(handle);
        (uint256 packed,) = _validateTurn(handle, hdr, state, packedMoves, r, vs);
        _stage(region, hdr, state, packed);
    }

    /// @dev The revealer signs (battle key, turn id, committer move hash, own move) where the battle key
    ///      is the handle with the start timestamp above it (CleanroomShellBase._battleKey); the committer must be
    ///      msg.sender and the pair (committer, revealer) must be the battle's players in turn order.
    ///      Returns the turn as a (p0 | p1) word and its turn id.
    function _validateTurn(uint256 handle, uint256 hdr, uint256 state, uint256 packedMoves, bytes32 r, bytes32 vs)
        internal
        view
        returns (uint256 packed, uint256 turnId)
    {
        bool even;
        (turnId, even) = _committerTurn(hdr, state);
        bytes32 committerMoveHash =
            keccak256(abi.encodePacked(uint8(packedMoves), uint104(packedMoves >> 24), uint16(packedMoves >> 8)));
        bytes32 digest = _hashTypedData(
            SignedCommitLib.hashDualSignedReveal(
                SignedCommitLib.DualSignedReveal({
                    battleKey: _battleKey(handle, hdr),
                    turnId: uint64(turnId),
                    committerMoveHash: committerMoveHash,
                    revealerMoveIndex: uint8(packedMoves >> 128),
                    revealerSalt: uint104(packedMoves >> 152),
                    revealerExtraData: uint16(packedMoves >> 136)
                })
            )
        );
        _checkPlayers(hdr, even, ECDSA.recover(digest, r, vs));
        packed = even ? packedMoves : (packedMoves >> 128) | (packedMoves << 128);
    }

    function _runStaged(uint256 f, uint256 packed) internal virtual override returns (uint256) {
        return _runPacked(f, packed);
    }

    /// @dev One turn from a (p0 | p1) word: p0Move 8 | p0Extra 16 | p0Salt 104 | p1Move 8 | p1Extra 16
    ///      | p1Salt 104. Turn rng is the legacy keccak(p0Salt, p1Salt); forced-switch turns take none.
    function _runPacked(uint256 f, uint256 packed) internal returns (uint256) {
        uint256 rng;
        if (f.storedFlag() == FrameLib.FLAG_BOTH_ACT) {
            rng = uint256(keccak256(abi.encode(uint104(packed >> 24), uint104(packed >> 152))));
        }
        return SinglesKernel.turn(
            f,
            (packed & 0xFF) | (((packed >> 8) & 0xFFFF) << 8),
            ((packed >> 128) & 0xFF) | (((packed >> 136) & 0xFFFF) << 8),
            rng
        );
    }

    /// @dev Only the words a turn touches: both actives' STATIC words and buckets and the global
    ///      bucket (with the side markers). Empty buckets cost nothing; a bench mon's bucket loads when
    ///      it switches in.
    function _loadActives(uint256 f, uint256 p1Word) internal view override {
        uint256 a0 = FrameLib.activeOf(p1Word, 0);
        uint256 a1 = 4 | FrameLib.activeOf(p1Word, 1);
        f.ensureStatic(a0);
        f.ensureStatic(a1);
        SinglesKernel.ensureBucket(f, a0);
        SinglesKernel.ensureBucket(f, a1);
        SinglesKernel.ensureBucket(f, FrameLib.GLOBAL_BUCKET);
        SinglesKernel.refreshEffStat(f, 0);
        SinglesKernel.refreshEffStat(f, 1);
    }
}
