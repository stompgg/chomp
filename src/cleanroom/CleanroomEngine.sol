// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../Enums.sol";
import {IEngineHook} from "../IEngineHook.sol";
import {BattleEndContext, MonState} from "../Structs.sol";
import {SignedCommitLib} from "../commit-manager/SignedCommitLib.sol";
import {ECDSA} from "../lib/ECDSA.sol";
import {EIP712} from "../lib/EIP712.sol";
import {CleanroomCatalog} from "./CleanroomCatalog.sol";
import {FrameLib} from "./FrameLib.sol";
import {SinglesKernel} from "./SinglesKernel.sol";

/// @title CleanroomEngine
/// @notice Milestone-1 clean-room engine: the singles kernel behind its two shells
///         (ARCHITECTURE.md sections 4, 5 and 9).
///         - Stateless CPU shell: start, every entry and settlement in one transaction on a memory
///           frame; no battle storage is read or written, one event is emitted.
///         - Storage-backed PvP shell (no signatures yet): a battle lives in a fixed region at
///           REGION_BASE + index * 96; a turn loads the few words it touches, runs the kernel and
///           commits only dirty words. Regions are client-chosen and reclaimable.
///         Kits are deployed CREATE3-style from their kit id, so the kernel derives their address
///         with two hashes and no storage read.
/// @notice The team and reward surface a production CPU game needs from the game layer
///         (GachaTeamRegistry): packed team words in, the battle-end summary out.
interface ICleanroomRegistry {
    function getPackedMatch(address p0, uint256 p0TeamIndex, address cpu, uint256 cpuConfig)
        external
        view
        returns (uint256[16] memory);
    function onBattleEnd(bytes32 battleKey) external;
}

contract CleanroomEngine is EIP712 {
    using FrameLib for uint256;

    uint256 internal constant REGION_BASE = uint256(keccak256("chomp.cleanroom.region"));
    uint256 internal constant REGION_WORDS = 128;
    uint256 internal constant MAX_BATTLE_DURATION = 1 hours;
    uint256 internal constant RAW_ENTRY_BYTES = 19;
    uint256 internal constant SEED_ENTRY_BYTES = 8;
    uint256 internal constant FORFEIT = 0xFF;

    address public immutable owner;
    CleanroomCatalog public immutable catalog;

    /// @notice One word per finished PvP battle: winner side + 1 | end timestamp << 8.
    mapping(uint256 => uint256) public results;

    /// @notice The game-layer registry (teams and rewards). Set once: it is constructed against this
    ///         engine's address, so it cannot be an immutable here.
    ICleanroomRegistry public registry;

    /// @dev Transient settlement snapshot the registry's battle-end callbacks read (one CPU game per
    ///      call): +0 CORE | +1 p0 address, p0 team index @160 | +2 cpu address, phantom index @160
    ///      | +3 P1 (actives) | +4..+11 per lane: folded stats (5 x 16) | base stamina @80
    ///      | base stats (5 x 12) @96; stat order attack, defense, spAtk, spDef, speed.
    uint256 internal constant SETTLE_SLOT = uint256(keccak256("chomp.cleanroom.settle"));

    event CpuBattle(address indexed player, uint256 packed);
    event PvpStart(uint256 indexed handle, address p0, address p1);
    event TurnMoves(uint40 indexed handle, uint256 packed);

    error NotOwner();
    error KitDeployFailed();
    error RegionBusy();
    error StaleHandle();
    error NotAPlayer();
    error NoWinner();
    error BadSalts();
    error BadNonce();
    error InvalidSignature();
    error NotCommitter();
    error BufferFull();
    error GameAlreadyOver();
    error NotStale();
    error RegistrySet();

    constructor(CleanroomCatalog _catalog) {
        owner = msg.sender;
        catalog = _catalog;
    }

    // =========================================================================================
    // Kits
    // =========================================================================================

    /// @notice Deploys a kit at the address SinglesKernel.kitAddress(kitId) derives (CREATE3).
    function publishKit(uint256 kitId, bytes calldata initcode) external returns (address kit) {
        if (msg.sender != owner) {
            revert NotOwner();
        }
        bytes memory code = initcode;
        assembly ("memory-safe") {
            mstore(0x00, 0x67363d3d37363d34f03d5260086018f3)
            let proxy := create2(0, 0x10, 0x10, kitId)
            if iszero(proxy) {
                mstore(0x00, 0x7f9b0d7f) // KitDeployFailed()
                revert(0x1c, 0x04)
            }
            mstore(0x14, proxy)
            mstore(0x00, 0xd694)
            mstore8(0x34, 0x01)
            kit := and(keccak256(0x1e, 0x17), 0xffffffffffffffffffffffffffffffffffffffff)
            if iszero(call(gas(), proxy, 0, add(code, 0x20), mload(code), 0x00, 0x00)) {
                mstore(0x00, 0x7f9b0d7f)
                revert(0x1c, 0x04)
            }
        }
        if (kit.code.length == 0) {
            revert KitDeployFailed();
        }
    }

    function setRegistry(ICleanroomRegistry r) external {
        if (msg.sender != owner) {
            revert NotOwner();
        }
        if (address(registry) != address(0)) {
            revert RegistrySet();
        }
        registry = r;
    }

    function kitAddress(uint256 kitId) external view returns (address) {
        return SinglesKernel.kitAddress(kitId);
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
        uint256 n = entries.length / SEED_ENTRY_BYTES;
        uint256 lastSalt;
        uint256 i;
        for (; i < n; ++i) {
            uint256 e;
            assembly ("memory-safe") {
                e := shr(192, calldataload(add(entries.offset, mul(i, 8))))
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
            if (f.storedFlag() == 2) {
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
        uint256 f = _cpuFrameWords(msg.sender, cpu, registry.getPackedMatch(msg.sender, teamIndex, cpu, cpuConfig));
        uint256 n = entries.length / SEED_ENTRY_BYTES;
        uint256 lastSalt;
        uint256 i;
        for (; i < n; ++i) {
            uint256 e;
            assembly ("memory-safe") {
                e := shr(192, calldataload(add(entries.offset, mul(i, 8))))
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
            if (f.storedFlag() == 2) {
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
        _settleCpuRegistry(f, cpu, teamIndex, winnerPlusOne, i, cpuConfig, uint64(uint128(seed)));
    }

    /// @notice Raw-salt twin of playCpuGameRegistry for replaying recorded games (19-byte entries).
    function playCpuGameRegistryRaw(address cpu, uint256 teamIndex, uint256 cpuConfig, bytes calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _cpuFrameWords(msg.sender, cpu, registry.getPackedMatch(msg.sender, teamIndex, cpu, cpuConfig));
        uint256 i;
        (winnerPlusOne, i) = _runRaw(f, entries, entries.length / RAW_ENTRY_BYTES);
        _settleCpuRegistry(f, cpu, teamIndex, winnerPlusOne, i, cpuConfig, 0);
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
            // Folded stats 24 x 5 | base stamina 4 @120 | base stats 12 x 5 @128.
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
        uint256 ko;
        for (uint256 l; l < 8; ++l) {
            if (FrameLib.isKo(FrameLib.laneOf(c, l))) {
                ko |= 1 << l;
            }
        }
        emit CpuBattle(
            msg.sender,
            (winnerPlusOne - 1) | (entriesRun << 1) | ((teamIndex & 0xFFFF) << 17)
                | ((cpuConfig & ((1 << 64) - 1)) << 33) | (ko << 97) | (FrameLib.turnIdOf(c) << 105) | (seedLow << 121)
        );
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
        for (uint256 m; m < 4; ++m) {
            if (FrameLib.isKo(FrameLib.laneOf(c, m))) {
                ctx.p0KOBitmap |= uint8(1 << m);
            }
            if (FrameLib.isKo(FrameLib.laneOf(c, 4 | m))) {
                ctx.p1KOBitmap |= uint8(1 << m);
            }
        }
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

    function _runRaw(uint256 f, bytes calldata entries, uint256 n) internal returns (uint256 winnerPlusOne, uint256 i) {
        for (; i < n; ++i) {
            uint256 e;
            assembly ("memory-safe") {
                e := shr(104, calldataload(add(entries.offset, mul(i, 19))))
            }
            uint256 p0Move = e >> 144;
            if (p0Move == FORFEIT) {
                winnerPlusOne = 2;
                break;
            }
            uint256 rng;
            if (f.storedFlag() == 2) {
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

    function _settleCpu(uint256 f, uint256 winnerPlusOne, uint256 entriesRun, uint256 teamIndices, uint256 seedLow)
        internal
    {
        if (winnerPlusOne == 0) {
            revert NoWinner();
        }
        uint256 c = f.core();
        uint256 ko;
        for (uint256 l; l < 8; ++l) {
            if (FrameLib.isKo(FrameLib.laneOf(c, l))) {
                ko |= 1 << l;
            }
        }
        uint256 cpuMons;
        for (uint256 m; m < 4; ++m) {
            cpuMons |= ((f.word(FrameLib.W_STATIC_S + 4 + m) >> FrameLib.S_MON_ID_SHIFT) & 0xFF) << (m << 3);
        }
        // Reward and progression hooks (out of milestone scope) would run here on the final frame.
        emit CpuBattle(
            msg.sender,
            (winnerPlusOne - 1) | (entriesRun << 1) | ((teamIndices & 0xFFFF) << 17) | (cpuMons << 33) | (ko << 97)
                | (FrameLib.turnIdOf(c) << 105) | (seedLow << 121)
        );
    }

    function _cpuFrame(address p0, address cpu, uint256 teamIndices) internal view returns (uint256 f) {
        return _cpuFrameWords(p0, cpu, catalog.getMatchWords(p0, teamIndices & 0xFFFF, cpu, teamIndices >> 16));
    }

    function _cpuFrameWords(address p0, address cpu, uint256[16] memory w) internal pure returns (uint256 f) {
        f = _newFrame();
        uint256 core = uint256(2) << FrameLib.FLAG_SHIFT;
        for (uint256 i; i < 4; ++i) {
            f.setWordRaw(FrameLib.W_STATIC_S + i, w[i]);
            f.setWordRaw(FrameLib.W_STATIC_M + i, w[4 + i]);
            f.setWordRaw(FrameLib.W_STATIC_S + 4 + i, w[8 + i]);
            f.setWordRaw(FrameLib.W_STATIC_M + 4 + i, w[12 + i]);
            core |= FrameLib.baseStaminaOf(w[i]) << (FrameLib.laneShift(i) + FrameLib.STAMINA_SHIFT);
            core |= FrameLib.baseStaminaOf(w[8 + i]) << (FrameLib.laneShift(4 + i) + FrameLib.STAMINA_SHIFT);
        }
        f.setWordRaw(FrameLib.W_CORE, core);
        f.setWordRaw(FrameLib.W_P0, uint256(uint160(p0)));
        f.setWordRaw(FrameLib.W_P1, uint256(uint160(cpu)));
        f.setWordRaw(
            FrameLib.W_DIRTY, (uint256(0xFF) << FrameLib.LOADED_S_SHIFT) | (uint256(0x1FF) << FrameLib.LOADED_E_SHIFT)
        );
        SinglesKernel.refreshEffStat(f, 0);
        SinglesKernel.refreshEffStat(f, 1);
    }

    // =========================================================================================
    // Storage-backed PvP shell
    // Region words: 0 P0 | 1 P1 | 2 CORE | 3 end hook | 8-15 STATIC_S | 24-31 STATIC_M | 40-66 EFFECT
    // buckets (3 words each, bucket b at 40 + 3b) | 80-95 BOOST | 96-111 staged-turn ring
    // =========================================================================================

    /// @notice Signs a PvP start: p0 signs, p1 submits. `nonce` must equal offerNonces[p0].
    struct PvpOffer {
        address p0;
        address p1;
        uint16 p0Team;
        uint16 p1Team;
        address endHook;
        uint64 nonce;
    }

    bytes32 internal constant PVP_OFFER_TYPEHASH =
        keccak256("PvpOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce)");
    uint256 internal constant HOOK_BIT = 1 << 176; // P1 rule bit: the region has an end hook
    uint256 internal constant BUFFERED_SHIFT = 250; // CORE limb 3: staged turns 6
    uint256 internal constant RING = 96;

    mapping(address => uint256) public offerNonces;

    function _domainNameAndVersion() internal pure override returns (string memory, string memory) {
        return ("CleanroomEngine", "1");
    }

    /// @notice Starts a PvP battle in a client-chosen region (free, finished, or stale past
    ///         MAX_BATTLE_DURATION) and snapshots both teams' STATIC words into it.
    function startPvpSigned(uint256 regionIndex, PvpOffer calldata o, bytes32 r, bytes32 vs)
        external
        returns (uint256 handle)
    {
        if (msg.sender != o.p1) {
            revert NotAPlayer();
        }
        if (o.nonce != offerNonces[o.p0]) {
            revert BadNonce();
        }
        bytes32 digest = _hashTypedData(
            keccak256(abi.encode(PVP_OFFER_TYPEHASH, o.p0, o.p1, o.p0Team, o.p1Team, o.endHook, o.nonce))
        );
        if (ECDSA.recover(digest, r, vs) != o.p0) {
            revert InvalidSignature();
        }
        offerNonces[o.p0] = o.nonce + 1;
        handle = _startRegion(regionIndex, o.p0, o.p1, uint256(o.p0Team) | (uint256(o.p1Team) << 16), o.endHook);
    }

    function _startRegion(uint256 regionIndex, address p0, address p1, uint256 teamIndices, address endHook)
        internal
        returns (uint256 handle)
    {
        uint256 region = REGION_BASE + regionIndex * REGION_WORDS;
        uint256 p0Word;
        uint256 oldCore;
        assembly ("memory-safe") {
            p0Word := sload(region)
            oldCore := sload(add(region, 2))
        }
        if (p0Word != 0 && FrameLib.winnerOf(oldCore) == 0) {
            if (block.timestamp < ((p0Word >> FrameLib.START_SHIFT) & 0xFFFFFFFFFF) + MAX_BATTLE_DURATION) {
                revert RegionBusy();
            }
        }
        uint256 gen = ((p0Word >> FrameLib.GEN_SHIFT) + 1) & 0xFFFF;
        uint256[16] memory w = catalog.getMatchWords(p0, teamIndices & 0xFFFF, p1, teamIndices >> 16);
        uint256 core = uint256(2) << FrameLib.FLAG_SHIFT;
        for (uint256 i; i < 4; ++i) {
            core |= FrameLib.baseStaminaOf(w[i]) << (FrameLib.laneShift(i) + FrameLib.STAMINA_SHIFT);
            core |= FrameLib.baseStaminaOf(w[8 + i]) << (FrameLib.laneShift(4 + i) + FrameLib.STAMINA_SHIFT);
        }
        uint256 newP0 = uint256(uint160(p0)) | (gen << FrameLib.GEN_SHIFT)
            | (uint256(uint40(block.timestamp)) << FrameLib.START_SHIFT);
        uint256 newP1 = uint256(uint160(p1)) | (endHook != address(0) ? HOOK_BIT : 0);
        assembly ("memory-safe") {
            sstore(region, newP0)
            sstore(add(region, 1), newP1)
            sstore(add(region, 2), core)
            if endHook { sstore(add(region, 3), endHook) }
            for { let i := 0 } lt(i, 4) { i := add(i, 1) } {
                let o := shl(5, i)
                sstore(add(region, add(8, i)), mload(add(w, o)))
                sstore(add(region, add(24, i)), mload(add(w, add(0x80, o))))
                sstore(add(region, add(12, i)), mload(add(w, add(0x100, o))))
                sstore(add(region, add(28, i)), mload(add(w, add(0x180, o))))
            }
        }
        handle = (regionIndex << 16) | gen;
        emit PvpStart(handle, p0, p1);
    }

    /// @notice Real-time turn: the committer (p0 on even turns, p1 on odd) submits both moves; the
    ///         revealer's EIP-712 DualSignedReveal signature covers them. Any staged turns run first,
    ///         then this one, in one load and one commit. Same packing as the legacy built-in flow:
    ///         committer in the low 128 bits (move 8 | extra 16 | salt 104), revealer in the high.
    function submitTurnAndExecute(uint256 handle, uint256 packedMoves, bytes32 r, bytes32 vs)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 f = _loadPvp(region, handle);
        uint256 packed =
            _validateTurn(handle, f.word(FrameLib.W_P0), f.word(FrameLib.W_P1), f.core(), packedMoves, r, vs);
        emit TurnMoves(uint40(handle), packed);
        winnerPlusOne = _drain(f, region);
        if (winnerPlusOne == 0) {
            winnerPlusOne = _runPacked(f, packed);
        }
        _finishPvp(f, region, handle, winnerPlusOne);
    }

    /// @notice Stages a signed turn without executing it (one buffer word); executeBuffered or the
    ///         next submitTurnAndExecute runs it.
    function submitTurn(uint256 handle, uint256 packedMoves, bytes32 r, bytes32 vs) external {
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 p0Word;
        uint256 p1Word;
        uint256 core;
        assembly ("memory-safe") {
            p0Word := sload(region)
            p1Word := sload(add(region, 1))
            core := sload(add(region, 2))
        }
        if ((p0Word >> FrameLib.GEN_SHIFT) & 0xFFFF != handle & 0xFFFF) {
            revert StaleHandle();
        }
        uint256 buffered = (core >> BUFFERED_SHIFT) & 0x3F;
        if (buffered >= 16) {
            revert BufferFull();
        }
        uint256 packed = _validateTurn(handle, p0Word, p1Word, core, packedMoves, r, vs);
        uint256 slot = region + RING + ((FrameLib.turnIdOf(core) + buffered) & 15);
        assembly ("memory-safe") {
            sstore(slot, packed)
            sstore(add(region, 2), add(core, shl(250, 1)))
        }
        emit TurnMoves(uint40(handle), packed);
    }

    /// @notice Runs every staged turn (permissionless: each was signature-checked when staged).
    function executeBuffered(uint256 handle) external returns (uint256 winnerPlusOne) {
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 f = _loadPvp(region, handle);
        winnerPlusOne = _drain(f, region);
        _finishPvp(f, region, handle, winnerPlusOne);
    }

    /// @notice Concede: the other side wins.
    function forfeitPvp(uint256 handle) external {
        (uint256 region, uint256 p0Word, uint256 p1Word, uint256 core) = _liveRegion(handle);
        uint256 winnerPlusOne;
        if (msg.sender == address(uint160(p0Word))) {
            winnerPlusOne = 2;
        } else if (msg.sender == address(uint160(p1Word))) {
            winnerPlusOne = 1;
        } else {
            revert NotAPlayer();
        }
        _endRegion(region, handle, p1Word, core, winnerPlusOne);
    }

    /// @notice Anyone may end a battle older than MAX_BATTLE_DURATION; p0 is credited (legacy end()).
    function endStalePvp(uint256 handle) external {
        (uint256 region, uint256 p0Word, uint256 p1Word, uint256 core) = _liveRegion(handle);
        if (block.timestamp < ((p0Word >> FrameLib.START_SHIFT) & 0xFFFFFFFFFF) + MAX_BATTLE_DURATION) {
            revert NotStale();
        }
        _endRegion(region, handle, p1Word, core, 1);
    }

    function _liveRegion(uint256 handle)
        internal
        view
        returns (uint256 region, uint256 p0Word, uint256 p1Word, uint256 core)
    {
        region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        assembly ("memory-safe") {
            p0Word := sload(region)
            p1Word := sload(add(region, 1))
            core := sload(add(region, 2))
        }
        if ((p0Word >> FrameLib.GEN_SHIFT) & 0xFFFF != handle & 0xFFFF) {
            revert StaleHandle();
        }
        if (FrameLib.winnerOf(core) != 0) {
            revert GameAlreadyOver();
        }
    }

    function _endRegion(uint256 region, uint256 handle, uint256 p1Word, uint256 core, uint256 winnerPlusOne) internal {
        core = (core & ~(uint256(3) << FrameLib.WINNER_SHIFT)) | (winnerPlusOne << FrameLib.WINNER_SHIFT);
        assembly ("memory-safe") {
            sstore(add(region, 2), core)
        }
        _settlePvp(region, handle, p1Word, winnerPlusOne);
    }

    /// @dev The revealer signs (handle, turn id, committer move hash, own move); the committer must be
    ///      msg.sender. Returns the turn as a (p0 | p1) word.
    function _validateTurn(
        uint256 handle,
        uint256 p0Word,
        uint256 p1Word,
        uint256 core,
        uint256 packedMoves,
        bytes32 r,
        bytes32 vs
    ) internal view returns (uint256 packed) {
        if (FrameLib.winnerOf(core) != 0) {
            revert GameAlreadyOver();
        }
        uint256 turnId = FrameLib.turnIdOf(core) + ((core >> BUFFERED_SHIFT) & 0x3F);
        bool even = turnId & 1 == 0;
        if (msg.sender != address(uint160(even ? p0Word : p1Word))) {
            revert NotCommitter();
        }
        bytes32 committerMoveHash =
            keccak256(abi.encodePacked(uint8(packedMoves), uint104(packedMoves >> 24), uint16(packedMoves >> 8)));
        bytes32 digest = _hashTypedData(
            SignedCommitLib.hashDualSignedReveal(
                SignedCommitLib.DualSignedReveal({
                    battleKey: bytes32(handle),
                    turnId: uint64(turnId),
                    committerMoveHash: committerMoveHash,
                    revealerMoveIndex: uint8(packedMoves >> 128),
                    revealerSalt: uint104(packedMoves >> 152),
                    revealerExtraData: uint16(packedMoves >> 136)
                })
            )
        );
        if (ECDSA.recover(digest, r, vs) != address(uint160(even ? p1Word : p0Word))) {
            revert InvalidSignature();
        }
        packed = even ? packedMoves : (packedMoves >> 128) | (packedMoves << 128);
    }

    /// @dev Runs the staged turns in order and clears the count.
    function _drain(uint256 f, uint256 region) internal returns (uint256 winnerPlusOne) {
        uint256 c = f.core();
        uint256 buffered = (c >> BUFFERED_SHIFT) & 0x3F;
        if (buffered == 0) {
            return 0;
        }
        f.setCore(c & ~(uint256(0x3F) << BUFFERED_SHIFT));
        uint256 first = FrameLib.turnIdOf(c);
        for (uint256 k; k < buffered; ++k) {
            uint256 packed;
            uint256 slot = region + RING + ((first + k) & 15);
            assembly ("memory-safe") {
                packed := sload(slot)
            }
            winnerPlusOne = _runPacked(f, packed);
            if (winnerPlusOne != 0) {
                break;
            }
        }
    }

    /// @dev One turn from a (p0 | p1) word: p0Move 8 | p0Extra 16 | p0Salt 104 | p1Move 8 | p1Extra 16
    ///      | p1Salt 104. Turn rng is the legacy keccak(p0Salt, p1Salt); forced-switch turns take none.
    function _runPacked(uint256 f, uint256 packed) internal returns (uint256) {
        uint256 rng;
        if (f.storedFlag() == 2) {
            rng = uint256(keccak256(abi.encode(uint104(packed >> 24), uint104(packed >> 152))));
        }
        return SinglesKernel.turn(
            f,
            (packed & 0xFF) | (((packed >> 8) & 0xFFFF) << 8),
            ((packed >> 128) & 0xFF) | (((packed >> 136) & 0xFFFF) << 8),
            rng
        );
    }

    function _finishPvp(uint256 f, uint256 region, uint256 handle, uint256 winnerPlusOne) internal {
        uint256 c = f.core();
        uint256 elapsed = block.timestamp - ((f.word(FrameLib.W_P0) >> FrameLib.START_SHIFT) & 0xFFFFFFFFFF);
        f.setCore((c & ~(uint256(0xFFFF) << FrameLib.ELAPSED_SHIFT)) | ((elapsed & 0xFFFF) << FrameLib.ELAPSED_SHIFT));
        _commitPvp(f, region);
        if (winnerPlusOne != 0) {
            _settlePvp(region, handle, f.word(FrameLib.W_P1), winnerPlusOne);
        }
    }

    /// @dev Game over: one result word and the end hook (same interface as the legacy engine hooks).
    function _settlePvp(uint256 region, uint256 handle, uint256 p1Word, uint256 winnerPlusOne) internal {
        results[handle] = winnerPlusOne | (block.timestamp << 8);
        if (p1Word & HOOK_BIT != 0) {
            address hook;
            assembly ("memory-safe") {
                hook := sload(add(region, 3))
            }
            IEngineHook(hook).onBattleEnd(bytes32(handle));
        }
    }

    function _loadPvp(uint256 region, uint256 handle) internal view returns (uint256 f) {
        f = _newFrame();
        uint256 p0Word;
        uint256 p1Word;
        uint256 core;
        assembly ("memory-safe") {
            p0Word := sload(region)
            p1Word := sload(add(region, 1))
            core := sload(add(region, 2))
        }
        if ((p0Word >> FrameLib.GEN_SHIFT) & 0xFFFF != handle & 0xFFFF) {
            revert StaleHandle();
        }
        f.setWordRaw(FrameLib.W_CORE, core);
        f.setWordRaw(FrameLib.W_P0, p0Word);
        f.setWordRaw(FrameLib.W_P1, p1Word);
        f.setWordRaw(FrameLib.W_REGION, region);
        uint256 bw = (FrameLib.boostCountOf(core) + 1) >> 1;
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, bw) { i := add(i, 1) } {
                mstore(add(f, shl(5, add(53, i))), sload(add(region, add(80, i))))
            }
        }
        uint256 a0 = FrameLib.activeOf(p1Word, 0);
        uint256 a1 = 4 | FrameLib.activeOf(p1Word, 1);
        f.ensureStatic(a0);
        f.ensureStatic(a1);
        // Only the buckets a turn touches: both actives and global (with the side markers). Empty
        // buckets cost nothing; a bench mon's bucket loads when it switches in.
        SinglesKernel.ensureBucket(f, a0);
        SinglesKernel.ensureBucket(f, a1);
        SinglesKernel.ensureBucket(f, FrameLib.GLOBAL_BUCKET);
        SinglesKernel.refreshEffStat(f, 0);
        SinglesKernel.refreshEffStat(f, 1);
    }

    /// @dev Writes only dirty words. EFFECT and BOOST words entirely past the live counts are stale
    ///      by definition and are never written (and so never cleared to zero).
    function _commitPvp(uint256 f, uint256 region) internal {
        uint256 d = f.word(FrameLib.W_DIRTY);
        uint256 c = f.core();
        assembly ("memory-safe") {
            sstore(add(region, 2), c)
        }
        if (d & (1 << FrameLib.W_P1) != 0) {
            uint256 p1Word = f.word(FrameLib.W_P1);
            assembly ("memory-safe") {
                sstore(add(region, 1), p1Word)
            }
        }
        // EFFECT words: bucket b's first (word count) words, dirty ones only.
        uint256 effDirty = (d >> FrameLib.W_EFFECT) & ((uint256(1) << 27) - 1);
        if (effDirty != 0) {
            uint256 p1Word = f.word(FrameLib.W_P1);
            for (uint256 b; b < FrameLib.BUCKETS; ++b) {
                uint256 n = FrameLib.bucketWordsOf(p1Word, b);
                for (uint256 k; k < n; ++k) {
                    uint256 w = 3 * b + k;
                    if ((effDirty >> w) & 1 != 0) {
                        uint256 v = f.word(FrameLib.W_EFFECT + w);
                        assembly ("memory-safe") {
                            sstore(add(region, add(40, w)), v)
                        }
                    }
                }
            }
        }
        uint256 bc = FrameLib.boostCountOf(c);
        for (uint256 j; j << 1 < bc; ++j) {
            if (d & (1 << (FrameLib.W_BOOST + j)) != 0) {
                uint256 v = f.word(FrameLib.W_BOOST + j);
                assembly ("memory-safe") {
                    sstore(add(region, add(80, j)), v)
                }
            }
        }
    }

    // =========================================================================================
    // Frame allocation
    // =========================================================================================

    /// @dev A zeroed frame with one reserved word before it for the kit CALL word, one after it for
    ///      a hook's extra calldata word (the OnComputeOrder order word), then the step index
    ///      (SinglesKernel.IDX_OFFSET) and the kit address cache (SinglesKernel.KIT_CACHE_OFFSET).
    function _newFrame() internal pure returns (uint256 f) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            f := add(p, 0x20)
            mstore(0x40, add(f, 3840)) // frame 2208 + extra word + spare + step index (9 words) + kit cache (32)
            codecopy(p, codesize(), 3872)
        }
    }
}
