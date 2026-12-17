// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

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
contract CleanroomEngine {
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
        f = _newFrame();
        uint256[16] memory w = catalog.getMatchWords(p0, teamIndices & 0xFFFF, cpu, teamIndices >> 16);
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
    // Storage-backed PvP shell (signatures and stage-then-drain are milestone 3)
    // Region words: 0 P0 | 1 P1 | 2 CORE | 8-15 STATIC_S | 24-31 STATIC_M | 40-66 EFFECT buckets (3 words
    // each, bucket b at 40 + 3b) | 80-95 BOOST
    // =========================================================================================

    function startPvp(uint256 regionIndex, address p1, uint256 teamIndices) external returns (uint256 handle) {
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
        uint256[16] memory w = catalog.getMatchWords(msg.sender, teamIndices & 0xFFFF, p1, teamIndices >> 16);
        uint256 core = uint256(2) << FrameLib.FLAG_SHIFT;
        for (uint256 i; i < 4; ++i) {
            core |= FrameLib.baseStaminaOf(w[i]) << (FrameLib.laneShift(i) + FrameLib.STAMINA_SHIFT);
            core |= FrameLib.baseStaminaOf(w[8 + i]) << (FrameLib.laneShift(4 + i) + FrameLib.STAMINA_SHIFT);
        }
        uint256 newP0 = uint256(uint160(msg.sender)) | (gen << FrameLib.GEN_SHIFT)
            | (uint256(uint40(block.timestamp)) << FrameLib.START_SHIFT);
        assembly ("memory-safe") {
            sstore(region, newP0)
            sstore(add(region, 1), p1)
            sstore(add(region, 2), core)
            for { let i := 0 } lt(i, 4) { i := add(i, 1) } {
                let o := shl(5, i)
                sstore(add(region, add(8, i)), mload(add(w, o)))
                sstore(add(region, add(24, i)), mload(add(w, add(0x80, o))))
                sstore(add(region, add(12, i)), mload(add(w, add(0x100, o))))
                sstore(add(region, add(28, i)), mload(add(w, add(0x180, o))))
            }
        }
        handle = (regionIndex << 16) | gen;
        emit PvpStart(handle, msg.sender, p1);
    }

    /// @notice One PvP turn from the legacy wire word (p0Move 8 | p0Extra 16 | p0Salt 104 | p1Move 8
    ///         | p1Extra 16 | p1Salt 104). The caller must be one of the two players; the signed
    ///         dual-commit flow replaces this check in milestone 3.
    function executePvpTurn(uint256 handle, uint256 entry) external returns (uint256 winnerPlusOne) {
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 f = _loadPvp(region, handle);
        uint256 rng;
        if (f.storedFlag() == 2) {
            rng = uint256(keccak256(abi.encode(uint104(entry >> 24), uint104(entry >> 152))));
        }
        winnerPlusOne = SinglesKernel.turn(
            f,
            (entry & 0xFF) | (((entry >> 8) & 0xFFFF) << 8),
            ((entry >> 128) & 0xFF) | (((entry >> 136) & 0xFFFF) << 8),
            rng
        );
        uint256 c = f.core();
        uint256 elapsed = block.timestamp - ((f.word(FrameLib.W_P0) >> FrameLib.START_SHIFT) & 0xFFFFFFFFFF);
        f.setCore((c & ~(uint256(0xFFFF) << FrameLib.ELAPSED_SHIFT)) | ((elapsed & 0xFFFF) << FrameLib.ELAPSED_SHIFT));
        _commitPvp(f, region);
        emit TurnMoves(
            uint40(handle),
            (FrameLib.turnIdOf(c) << 240) | ((entry & 0xFFFFFF) << 216) | (((entry >> 24) & ((1 << 96) - 1)) << 120)
                | (((entry >> 128) & 0xFFFFFF) << 96) | ((entry >> 152) & ((1 << 96) - 1))
        );
        if (winnerPlusOne != 0) {
            results[handle] = winnerPlusOne | (block.timestamp << 8);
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
        if (msg.sender != address(uint160(p0Word)) && msg.sender != address(uint160(p1Word))) {
            revert NotAPlayer();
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
    ///      a hook's extra calldata word (the OnComputeOrder order word), then the kit address cache.
    function _newFrame() internal pure returns (uint256 f) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            f := add(p, 0x20)
            mstore(0x40, add(f, 2496)) // frame 2208 + extra calldata word + kit cache 256
            codecopy(p, codesize(), 2528)
        }
    }
}
