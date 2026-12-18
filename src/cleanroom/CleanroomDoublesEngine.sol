// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {SignedCommitLib} from "../commit-manager/SignedCommitLib.sol";
import {ECDSA} from "../lib/ECDSA.sol";
import {CleanroomCatalog} from "./CleanroomCatalog.sol";
import {CleanroomShellBase} from "./CleanroomShellBase.sol";
import {FrameLib} from "./FrameLib.sol";
import {PackedEntries} from "./PackedEntries.sol";
import {SinglesKernel} from "./SinglesKernel.sol";
import {TwoSlotKernel} from "./TwoSlotKernel.sol";

/// @title CleanroomDoublesEngine
/// @notice Clean-room doubles behind the two shells of the singles engine:
///         - stateless: start, every turn and settlement in one transaction on a memory frame (the
///           PvE doubles shape: legacy CPU start plus executeBatchedSlotTurns);
///         - storage-backed PvP (CleanroomShellBase): a signed start into a region, then dual-signed
///           slot turns (the legacy built-in DualSignedSlotReveal flow), staged or executed,
///           committing only dirty words.
///         A separate contract from the singles engine so each stays under the size limit; kits are
///         published here too (CREATE3 from this address).
contract CleanroomDoublesEngine is CleanroomShellBase {
    using FrameLib for uint256;

    uint256 internal constant SALT_MASK = (uint256(1) << 80) - 1;
    uint256 internal constant SIDE_MASK = (uint256(1) << 128) - 1;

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

    /// @notice A doubles PvP start offer over the game-layer registry's teams (see CleanroomEngine).
    struct RegistryOffer {
        address p0;
        address p1;
        uint16 p0Team;
        uint16 p1Team;
        uint64 nonce;
        uint64 deadline;
    }

    bytes32 internal constant DOUBLES_REGISTRY_OFFER_TYPEHASH = keccak256(
        "DoublesRegistryOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,uint64 nonce,uint64 deadline)"
    );

    bytes32 internal constant DOUBLES_OFFER_TYPEHASH =
        keccak256("DoublesOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce,uint64 deadline)");

    /// @notice A stateless doubles game settled. `packed`: winner side + 1 (2 bits) | turns run 16 @2 |
    ///         team indices 32 @18 | KO bitmap 8 @50 | turn id 16 @58 | roster version 16 @74; `desc` the
    ///         match descriptor (see CleanroomEngine.CpuBattle).
    event DoublesBattle(address indexed player, uint256 packed, uint256 desc);

    error OddEntries();
    error NoWinner();
    error SideWordOverflow();

    constructor(CleanroomCatalog _catalog) CleanroomShellBase(_catalog) {}

    // =========================================================================================
    // Stateless shell
    // =========================================================================================

    /// @notice A doubles game against `cpu` over catalog teams, from legacy wire-word pairs
    ///         (executeBatchedSlotTurns layout: [m0 8 | e0 16 | m1 8 | e1 16 | salt 80] per side), run
    ///         until game over or the entries run out.
    function playDoublesRaw(address cpu, uint256 teamIndices, uint256[] calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _catalogFrame(msg.sender, cpu, teamIndices);
        uint256 n;
        (winnerPlusOne, n) = _run(f, entries);
        _emitDoubles(f, winnerPlusOne, n, teamIndices);
    }

    /// @notice Packed-entry twin of playDoublesRaw: `packed` is an 8-byte seed then fixed 7-bit slot
    ///         codes, four per turn, with implicit per-turn salts (PackedEntries). Turn i's rng equals the
    ///         raw path's with side-0 salt seed << 16 | (i + 1) and side-1 salt 0.
    function playDoublesPacked(address cpu, uint256 teamIndices, bytes calldata packed)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _catalogFrame(msg.sender, cpu, teamIndices);
        uint256 n;
        (winnerPlusOne, n) = _runPacked(f, packed);
        _emitDoubles(f, winnerPlusOne, n, teamIndices);
    }

    function _emitDoubles(uint256 f, uint256 winnerPlusOne, uint256 n, uint256 teamIndices) internal {
        uint256 c = f.core();
        (uint256 version, uint256 desc) = _descOf(f);
        emit DoublesBattle(
            msg.sender,
            winnerPlusOne | (n << 2) | ((teamIndices & 0xFFFFFFFF) << 18) | (FrameLib.koMask(c) << 50)
                | (FrameLib.turnIdOf(c) << 58) | (version << 74),
            desc
        );
    }

    /// @notice playDoublesRaw against the game-layer registry: msg.sender's live team (facets and move
    ///         selections resolved by the registry) against the CPU side configured in `cpuConfig`
    ///         (GachaTeamRegistry.getCpuMatchDesc), then the registry's battle-end rewards, in one tx.
    ///         Requires a finished game.
    function playDoublesRegistry(address cpu, uint256 teamIndex, uint256 cpuConfig, uint256[] calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _registryFrame(cpu, teamIndex, cpuConfig);
        uint256 n;
        (winnerPlusOne, n) = _run(f, entries);
        _settleRegistry(f, cpu, teamIndex, cpuConfig, winnerPlusOne, n);
    }

    /// @notice Packed-entry twin of playDoublesRegistry (playDoublesPacked's format).
    function playDoublesRegistryPacked(address cpu, uint256 teamIndex, uint256 cpuConfig, bytes calldata packed)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _registryFrame(cpu, teamIndex, cpuConfig);
        uint256 n;
        (winnerPlusOne, n) = _runPacked(f, packed);
        _settleRegistry(f, cpu, teamIndex, cpuConfig, winnerPlusOne, n);
    }

    function _settleRegistry(
        uint256 f,
        address cpu,
        uint256 teamIndex,
        uint256 cpuConfig,
        uint256 winnerPlusOne,
        uint256 n
    ) internal {
        if (winnerPlusOne == 0) {
            revert NoWinner();
        }
        bytes32 key = keccak256(abi.encode(msg.sender, cpu, block.timestamp, teamIndex, cpuConfig));
        _stash(
            f,
            uint256(key),
            uint256(uint160(msg.sender)) | (teamIndex << 160),
            uint256(uint160(cpu)) | (uint256(uint16(uint160(msg.sender))) << 160)
        );
        registry.onBattleEnd(key);
        _emitDoubles(f, winnerPlusOne, n, teamIndex);
    }

    /// @dev Runs packed doubles turns (28 bits of slot codes, then escapes in slot order) until game
    ///      over or the stream runs out; returns the winner and the number of turns run.
    function _runPacked(uint256 f, bytes calldata packed) internal returns (uint256 winnerPlusOne, uint256 t) {
        unchecked {
            (uint256 salt, uint256 cur, uint256 end) = PackedEntries.cursors(packed);
            uint256 salt0 = salt;
            while (cur + 28 <= end) {
                uint256 v = PackedEntries.readAt(cur, 28);
                cur += 28;
                (uint256 moves, uint256 special) = PackedEntries.doublesMoves(v);
                if (special != 0) {
                    moves = 0;
                    bool short;
                    for (uint256 s; s < 4; ++s) {
                        uint256 code = (v >> (21 - 7 * s)) & 0x7F;
                        uint256 limb;
                        if (code < 0x70) {
                            limb = PackedEntries.doublesLimb(code);
                        } else {
                            if (cur + 24 > end) {
                                short = true;
                                break;
                            }
                            limb = PackedEntries.escapeLimb(PackedEntries.readAt(cur, 24));
                            cur += 24;
                        }
                        moves |= limb << (s << 6);
                    }
                    if (short) {
                        break;
                    }
                }
                uint256 rng;
                if (f.storedFlag() == FrameLib.FLAG_BOTH_ACT) {
                    rng = PackedEntries.saltRng(salt);
                }
                ++salt;
                winnerPlusOne = TwoSlotKernel.turn(f, moves, rng);
                if (winnerPlusOne != 0) {
                    break;
                }
            }
            t = salt - salt0;
        }
    }

    /// @dev Runs entry pairs until game over; returns the winner and the number of turns run.
    function _run(uint256 f, uint256[] calldata entries) internal returns (uint256 winnerPlusOne, uint256 t) {
        uint256 len = entries.length;
        if (len & 1 != 0) {
            revert OddEntries();
        }
        for (uint256 i; i < len; i += 2) {
            ++t;
            winnerPlusOne = _runPair(f, entries[i], entries[i + 1]);
            if (winnerPlusOne != 0) {
                break;
            }
        }
    }

    /// @dev One turn from two side wire words ([m0 8 | e0 16 | m1 8 | e1 16 | salt 80]).
    function _runPair(uint256 f, uint256 a, uint256 b) internal returns (uint256) {
        uint256 moves =
            (a & 0xFFFFFF) | (((a >> 24) & 0xFFFFFF) << 64) | ((b & 0xFFFFFF) << 128) | (((b >> 24) & 0xFFFFFF) << 192);
        uint256 rng;
        if (f.storedFlag() == FrameLib.FLAG_BOTH_ACT) {
            rng = uint256(keccak256(abi.encode((a >> 48) & SALT_MASK, (b >> 48) & SALT_MASK)));
        }
        return TwoSlotKernel.turn(f, moves, rng);
    }

    // =========================================================================================
    // Storage-backed PvP shell (region layout: FrameLib.R_*; a ring word is side0 | side1 << 128)
    // =========================================================================================

    function _domainNameAndVersion() internal pure override returns (string memory, string memory) {
        return ("CleanroomDoublesEngine", "1");
    }

    function _mode() internal pure override returns (uint256) {
        return MODE_DOUBLES;
    }

    /// @notice The EIP-712 digest p0 signs for `o`.
    function hashOffer(PvpOffer calldata o) public view returns (bytes32) {
        bytes32 structHash =
            keccak256(abi.encode(DOUBLES_OFFER_TYPEHASH, o.p0, o.p1, o.p0Team, o.p1Team, o.endHook, o.nonce, o.deadline));
        return _hashTypedData(structHash);
    }

    /// @notice Starts a doubles PvP battle in a client-chosen region: p0 signs, p1 submits.
    function startDoublesPvpSigned(uint256 regionIndex, PvpOffer calldata o, bytes32 r, bytes32 vs)
        external
        returns (uint256 handle)
    {
        uint256 teamIndices = uint256(o.p0Team) | (uint256(o.p1Team) << 16);
        handle = _signedStart(regionIndex, o.p0, o.p1, teamIndices, o.endHook, o.nonce, hashOffer(o), o.deadline, r, vs);
    }

    /// @notice The EIP-712 digest p0 signs for a registry offer.
    function hashRegistryOffer(RegistryOffer calldata o) public view returns (bytes32) {
        return _hashTypedData(
            keccak256(abi.encode(DOUBLES_REGISTRY_OFFER_TYPEHASH, o.p0, o.p1, o.p0Team, o.p1Team, o.nonce, o.deadline))
        );
    }

    /// @notice Starts a doubles PvP battle over the game-layer registry's live teams (the production
    ///         start; see CleanroomEngine.startPvpRegistrySigned): p0 signs, p1 submits.
    function startDoublesRegistrySigned(uint256 regionIndex, RegistryOffer calldata o, bytes32 r, bytes32 vs)
        external
        returns (uint256 handle)
    {
        handle = _signedRegistryStart(
            regionIndex,
            o.p0,
            o.p1,
            uint256(o.p0Team) | (uint256(o.p1Team) << 16),
            o.nonce,
            hashRegistryOffer(o),
            o.deadline,
            r,
            vs
        );
    }

    /// @notice Real-time doubles turn: the committer (side 0's player on even turns, side 1's on odd)
    ///         submits both side words; the revealer's EIP-712 DualSignedSlotReveal covers them (the
    ///         legacy built-in 2-slot flow). Staged turns run first, all in one load and one commit.
    function submitSlotTurnAndExecute(
        uint256 handle,
        uint256 committerSidePacked,
        uint256 revealerSidePacked,
        bytes32 r,
        bytes32 vs
    ) external returns (uint256 winnerPlusOne) {
        (uint256 region, uint256 hdr, uint256 state) = _regionHeader(handle);
        (uint256 pair, uint256 turnId, address revealer) =
            _validateSlotTurn(handle, hdr, state, committerSidePacked, revealerSidePacked, r, vs);
        winnerPlusOne = _runSigned(handle, region, hdr, state, pair, turnId, revealer);
    }

    /// @notice The compact doubles turn entry, "submitSlotTurnCompact": submitSlotTurnAndExecute without
    ///         ABI encoding. Named `slotTviqK1` for its selector, 0x000000dd (three zero bytes, 396 Mega
    ///         per turn; see CleanroomEngine.turnStUVA1). After the selector, calldata is exactly
    ///         `region index 3 | committer side word 16 | revealer side word 16 | r 32 | vs 32` (99 bytes,
    ///         big-endian; side words as submitSlotTurnAndExecute's). The handle's generation is the
    ///         region's current one; the revealer signs the same DualSignedSlotReveal.
    function slotTviqK1() external returns (uint256 winnerPlusOne) {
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
        (uint256 pair, uint256 turnId, address revealer) = _validateSlotTurn(handle, hdr, state, c, rv, r, vs);
        winnerPlusOne = _runSigned(handle, region, hdr, state, pair, turnId, revealer);
    }

    /// @notice Stages a signed doubles turn (one ring word); executeBuffered or the next submit runs it.
    function submitSlotTurn(
        uint256 handle,
        uint256 committerSidePacked,
        uint256 revealerSidePacked,
        bytes32 r,
        bytes32 vs
    ) external {
        (uint256 region, uint256 hdr, uint256 state) = _stagingHeader(handle);
        (uint256 pair,,) = _validateSlotTurn(handle, hdr, state, committerSidePacked, revealerSidePacked, r, vs);
        _stage(region, hdr, state, pair);
    }

    /// @dev Legacy _validateAndPackSlotTurn (doubles): committer by turn parity, revealer signs
    ///      DualSignedSlotReveal(battle key, turn id, keccak(committer side word), revealer side word); the
    ///      pair (committer, revealer) must be the battle's players in turn order.
    ///      Returns side0 | side1 << 128 and the turn id.
    function _validateSlotTurn(
        uint256 handle,
        uint256 hdr,
        uint256 state,
        uint256 committerSidePacked,
        uint256 revealerSidePacked,
        bytes32 r,
        bytes32 vs
    ) internal view returns (uint256, uint256 turnId, address revealer) {
        if (committerSidePacked >> 128 != 0 || revealerSidePacked >> 128 != 0) {
            revert SideWordOverflow();
        }
        bool even;
        (turnId, even) = _committerTurn(hdr, state);
        bytes32 digest = _hashTypedData(
            SignedCommitLib.hashDualSignedSlotReveal(
                SignedCommitLib.DualSignedSlotReveal({
                    battleKey: _battleKey(handle, hdr),
                    turnId: uint64(turnId),
                    committerMovesHash: keccak256(abi.encodePacked(committerSidePacked)),
                    revealerSidePacked: revealerSidePacked
                })
            )
        );
        revealer = ECDSA.recover(digest, r, vs);
        _checkPlayers(hdr, even, revealer);
        return (
            even ? committerSidePacked | (revealerSidePacked << 128) : revealerSidePacked | (committerSidePacked << 128),
            turnId,
            revealer
        );
    }

    function _runStaged(uint256 f, uint256 pair) internal override returns (uint256) {
        return _runPair(f, pair & SIDE_MASK, pair >> 128);
    }

    /// @dev The four actives' STATIC words and buckets plus the global bucket.
    function _loadActives(uint256 f, uint256) internal view override {
        for (uint256 s; s < 4; ++s) {
            uint256 mon = f.activeAt(s);
            if (mon != FrameLib.EMPTY_SLOT) {
                uint256 l = ((s >> 1) << 2) | mon;
                f.ensureStatic(l);
                SinglesKernel.ensureBucket(f, l);
            }
        }
        SinglesKernel.ensureBucket(f, FrameLib.GLOBAL_BUCKET);
        for (uint256 s; s < 4; ++s) {
            SinglesKernel.refreshEffStatSlot(f, s);
        }
    }
}
