// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngineHook} from "../IEngineHook.sol";
import {SignedCommitLib} from "../commit-manager/SignedCommitLib.sol";
import {ECDSA} from "../lib/ECDSA.sol";
import {EIP712} from "../lib/EIP712.sol";
import {CleanroomCatalog} from "./CleanroomCatalog.sol";
import {FrameLib} from "./FrameLib.sol";
import {SinglesKernel} from "./SinglesKernel.sol";
import {TwoSlotKernel} from "./TwoSlotKernel.sol";

/// @title CleanroomDoublesEngine
/// @notice Clean-room doubles behind the two shells of the singles engine:
///         - stateless: start, every turn and settlement in one transaction on a memory frame (the
///           PvE doubles shape: legacy CPU start plus executeBatchedSlotTurns);
///         - storage-backed PvP: a signed start into a region, then dual-signed slot turns (the legacy
///           built-in DualSignedSlotReveal flow), staged or executed, committing only dirty words.
///         A separate contract from the singles engine so each stays under the size limit; kits are
///         published here too (CREATE3 from this address).
contract CleanroomDoublesEngine is EIP712 {
    using FrameLib for uint256;

    uint256 internal constant SALT_MASK = (uint256(1) << 80) - 1;
    uint256 internal constant MODE_DOUBLES = 1;
    uint256 internal constant REGION_BASE = uint256(keccak256("chomp.cleanroom.doubles.region"));
    uint256 internal constant REGION_WORDS = 128;
    uint256 internal constant BUFFERED_SHIFT = 250; // CORE limb 3: staged turns 6
    uint256 internal constant HOOK_BIT = 1 << 176; // P1: the region has an end hook
    uint256 internal constant MAX_BATTLE_DURATION = 1 hours;
    /// @dev Legacy doubles start lanes: each side's slot 0 holds mon 0, slot 1 is empty.
    uint256 internal constant START_ACTIVES = uint256(0xF0F0) << 160;

    struct PvpOffer {
        address p0;
        address p1;
        uint16 p0Team;
        uint16 p1Team;
        address endHook;
        uint64 nonce;
    }

    bytes32 internal constant DOUBLES_OFFER_TYPEHASH =
        keccak256("DoublesOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce)");

    /// @notice One word per finished PvP battle: winner side + 1 | end timestamp << 8.
    mapping(uint256 => uint256) public results;
    mapping(address => uint256) public offerNonces;

    address public immutable owner;
    CleanroomCatalog public immutable catalog;

    event DoublesBattle(address indexed player, uint256 packed);
    event DoublesPvpStart(uint256 indexed handle, address p0, address p1);
    event SlotTurnMoves(uint40 indexed handle, uint256 side0, uint256 side1);

    error NotOwner();
    error KitDeployFailed();
    error OddEntries();
    error RegionBusy();
    error StaleHandle();
    error NotAPlayer();
    error BadNonce();
    error InvalidSignature();
    error NotCommitter();
    error BufferFull();
    error GameAlreadyOver();
    error NotStale();
    error SideWordOverflow();

    constructor(CleanroomCatalog _catalog) {
        owner = msg.sender;
        catalog = _catalog;
    }

    /// @notice CREATE3-style kit deployment (the same scheme as CleanroomEngine.publishKit).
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

    /// @notice A doubles game against `cpu` over catalog teams, from legacy wire-word pairs
    ///         (executeBatchedSlotTurns layout: [m0 8 | e0 16 | m1 8 | e1 16 | salt 80] per side), run
    ///         until game over or the entries run out.
    function playDoublesRaw(address cpu, uint256 teamIndices, uint256[] calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _frame(msg.sender, cpu, catalog.getMatchWords(msg.sender, teamIndices & 0xFFFF, cpu, teamIndices >> 16));
        uint256 n;
        (winnerPlusOne, n) = _run(f, entries, entries.length);
        uint256 c = f.core();
        uint256 ko;
        for (uint256 l; l < 8; ++l) {
            if (FrameLib.isKo(FrameLib.laneOf(c, l))) {
                ko |= 1 << l;
            }
        }
        emit DoublesBattle(
            msg.sender, winnerPlusOne | (n << 2) | ((teamIndices & 0xFFFFFFFF) << 18) | (ko << 50)
                | (FrameLib.turnIdOf(c) << 58)
        );
    }

    /// @dev Runs entry pairs until game over; returns the winner and the number of turns run.
    function _run(uint256 f, uint256[] calldata entries, uint256 len) internal returns (uint256 winnerPlusOne, uint256 t) {
        if (len & 1 != 0) {
            revert OddEntries();
        }
        for (uint256 i; i < len; i += 2) {
            uint256 a = entries[i];
            uint256 b = entries[i + 1];
            uint256 moves = (a & 0xFFFFFF) | (((a >> 24) & 0xFFFFFF) << 64) | ((b & 0xFFFFFF) << 128)
                | (((b >> 24) & 0xFFFFFF) << 192);
            uint256 rng;
            if (f.storedFlag() == 2) {
                rng = uint256(keccak256(abi.encode((a >> 48) & SALT_MASK, (b >> 48) & SALT_MASK)));
            }
            ++t;
            winnerPlusOne = TwoSlotKernel.turn(f, moves, rng);
            if (winnerPlusOne != 0) {
                break;
            }
        }
    }

    /// @dev A doubles frame: every STATIC word loaded, slot 0 of each side holding mon 0.
    function _frame(address p0, address p1, uint256[16] memory w) internal pure returns (uint256 f) {
        f = _allocFrame();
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
        f.setWordRaw(FrameLib.W_P0, uint256(uint160(p0)) | (MODE_DOUBLES << FrameLib.MODE_SHIFT));
        // Legacy doubles start: each side's slot 0 holds mon 0, slot 1 is empty until the send-in.
        f.setWordRaw(FrameLib.W_P1, uint256(uint160(p1)) | START_ACTIVES);
        f.setWordRaw(
            FrameLib.W_DIRTY, (uint256(0xFF) << FrameLib.LOADED_S_SHIFT) | (uint256(0x1FF) << FrameLib.LOADED_E_SHIFT)
        );
        SinglesKernel.refreshEffStatSlot(f, 0);
        SinglesKernel.refreshEffStatSlot(f, 2);
    }
    // =========================================================================================
    // Storage-backed PvP shell
    // Region layout: FrameLib.R_* (P0, P1, CORE, end hook, STATIC_S / STATIC_M, EFFECT buckets,
    // BOOST, staged-turn ring); a ring word is side0 | side1 << 128
    // =========================================================================================

    function _domainNameAndVersion() internal pure override returns (string memory, string memory) {
        return ("CleanroomDoublesEngine", "1");
    }

    /// @notice Starts a doubles PvP battle in a client-chosen region: p0 signs, p1 submits.
    function startDoublesPvpSigned(uint256 regionIndex, PvpOffer calldata o, bytes32 r, bytes32 vs)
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
            keccak256(abi.encode(DOUBLES_OFFER_TYPEHASH, o.p0, o.p1, o.p0Team, o.p1Team, o.endHook, o.nonce))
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
        p0Word = FrameLib.rload(region, FrameLib.R_P0);
        oldCore = FrameLib.rload(region, FrameLib.R_CORE);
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
        uint256 newP0 = uint256(uint160(p0)) | (gen << FrameLib.GEN_SHIFT) | (MODE_DOUBLES << FrameLib.MODE_SHIFT)
            | (uint256(uint40(block.timestamp)) << FrameLib.START_SHIFT);
        uint256 newP1 = uint256(uint160(p1)) | START_ACTIVES | (endHook != address(0) ? HOOK_BIT : 0);
        FrameLib.rstore(region, FrameLib.R_P0, newP0);
        FrameLib.rstore(region, FrameLib.R_P1, newP1);
        FrameLib.rstore(region, FrameLib.R_CORE, core);
        if (endHook != address(0)) {
            FrameLib.rstore(region, FrameLib.R_HOOK, uint256(uint160(endHook)));
        }
        for (uint256 i; i < 4; ++i) {
            FrameLib.rstore(region, FrameLib.R_STATIC_S + i, w[i]);
            FrameLib.rstore(region, FrameLib.R_STATIC_M + i, w[4 + i]);
            FrameLib.rstore(region, FrameLib.R_STATIC_S + 4 + i, w[8 + i]);
            FrameLib.rstore(region, FrameLib.R_STATIC_M + 4 + i, w[12 + i]);
        }
        handle = (regionIndex << 16) | gen;
        emit DoublesPvpStart(handle, p0, p1);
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
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 f = _loadPvp(region, handle);
        uint256 pair = _validateSlotTurn(
            handle, f.word(FrameLib.W_P0), f.word(FrameLib.W_P1), f.core(), committerSidePacked, revealerSidePacked, r, vs
        );
        emit SlotTurnMoves(uint40(handle), pair & ((uint256(1) << 128) - 1), pair >> 128);
        winnerPlusOne = _drain(f, region);
        if (winnerPlusOne == 0) {
            winnerPlusOne = _runPair(f, pair & ((uint256(1) << 128) - 1), pair >> 128);
        }
        _finishPvp(f, region, handle, winnerPlusOne);
    }

    /// @notice Stages a signed doubles turn (one ring word); executeBuffered or the next submit runs it.
    function submitSlotTurn(
        uint256 handle,
        uint256 committerSidePacked,
        uint256 revealerSidePacked,
        bytes32 r,
        bytes32 vs
    ) external {
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 p0Word;
        uint256 p1Word;
        uint256 core;
        p0Word = FrameLib.rload(region, FrameLib.R_P0);
        p1Word = FrameLib.rload(region, FrameLib.R_P1);
        core = FrameLib.rload(region, FrameLib.R_CORE);
        if ((p0Word >> FrameLib.GEN_SHIFT) & 0xFFFF != handle & 0xFFFF) {
            revert StaleHandle();
        }
        uint256 buffered = (core >> BUFFERED_SHIFT) & 0x3F;
        if (buffered >= 16) {
            revert BufferFull();
        }
        uint256 pair =
            _validateSlotTurn(handle, p0Word, p1Word, core, committerSidePacked, revealerSidePacked, r, vs);
        FrameLib.rstore(region, FrameLib.R_RING + ((FrameLib.turnIdOf(core) + buffered) & 15), pair);
        FrameLib.rstore(region, FrameLib.R_CORE, core + (uint256(1) << BUFFERED_SHIFT));
        emit SlotTurnMoves(uint40(handle), pair & ((uint256(1) << 128) - 1), pair >> 128);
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
        p0Word = FrameLib.rload(region, FrameLib.R_P0);
        p1Word = FrameLib.rload(region, FrameLib.R_P1);
        core = FrameLib.rload(region, FrameLib.R_CORE);
        if ((p0Word >> FrameLib.GEN_SHIFT) & 0xFFFF != handle & 0xFFFF) {
            revert StaleHandle();
        }
        if (FrameLib.winnerOf(core) != 0) {
            revert GameAlreadyOver();
        }
    }

    function _endRegion(uint256 region, uint256 handle, uint256 p1Word, uint256 core, uint256 winnerPlusOne) internal {
        core = (core & ~(uint256(3) << FrameLib.WINNER_SHIFT)) | (winnerPlusOne << FrameLib.WINNER_SHIFT);
        FrameLib.rstore(region, FrameLib.R_CORE, core);
        _settlePvp(region, handle, p1Word, winnerPlusOne);
    }

    /// @dev Legacy _validateAndPackSlotTurn (doubles): committer by turn parity, revealer signs
    ///      DualSignedSlotReveal(handle, turn id, keccak(committer side word), revealer side word).
    ///      Returns side0 | side1 << 128.
    function _validateSlotTurn(
        uint256 handle,
        uint256 p0Word,
        uint256 p1Word,
        uint256 core,
        uint256 committerSidePacked,
        uint256 revealerSidePacked,
        bytes32 r,
        bytes32 vs
    ) internal view returns (uint256) {
        if (committerSidePacked >> 128 != 0 || revealerSidePacked >> 128 != 0) {
            revert SideWordOverflow();
        }
        if (FrameLib.winnerOf(core) != 0) {
            revert GameAlreadyOver();
        }
        uint256 turnId = FrameLib.turnIdOf(core) + ((core >> BUFFERED_SHIFT) & 0x3F);
        bool even = turnId & 1 == 0;
        if (msg.sender != address(uint160(even ? p0Word : p1Word))) {
            revert NotCommitter();
        }
        bytes32 digest = _hashTypedData(
            SignedCommitLib.hashDualSignedSlotReveal(
                SignedCommitLib.DualSignedSlotReveal({
                    battleKey: bytes32(handle),
                    turnId: uint64(turnId),
                    committerMovesHash: keccak256(abi.encodePacked(committerSidePacked)),
                    revealerSidePacked: revealerSidePacked
                })
            )
        );
        if (ECDSA.recover(digest, r, vs) != address(uint160(even ? p1Word : p0Word))) {
            revert InvalidSignature();
        }
        return even
            ? committerSidePacked | (revealerSidePacked << 128)
            : revealerSidePacked | (committerSidePacked << 128);
    }

    function _drain(uint256 f, uint256 region) internal returns (uint256 winnerPlusOne) {
        uint256 c = f.core();
        uint256 buffered = (c >> BUFFERED_SHIFT) & 0x3F;
        if (buffered == 0) {
            return 0;
        }
        f.setCore(c & ~(uint256(0x3F) << BUFFERED_SHIFT));
        uint256 first = FrameLib.turnIdOf(c);
        for (uint256 k; k < buffered; ++k) {
            uint256 pair = FrameLib.rload(region, FrameLib.R_RING + ((first + k) & 15));
            winnerPlusOne = _runPair(f, pair & ((uint256(1) << 128) - 1), pair >> 128);
            if (winnerPlusOne != 0) {
                break;
            }
        }
    }

    /// @dev One turn from two side wire words ([m0 8 | e0 16 | m1 8 | e1 16 | salt 80]).
    function _runPair(uint256 f, uint256 a, uint256 b) internal returns (uint256) {
        uint256 moves = (a & 0xFFFFFF) | (((a >> 24) & 0xFFFFFF) << 64) | ((b & 0xFFFFFF) << 128)
            | (((b >> 24) & 0xFFFFFF) << 192);
        uint256 rng;
        if (f.storedFlag() == 2) {
            rng = uint256(keccak256(abi.encode((a >> 48) & SALT_MASK, (b >> 48) & SALT_MASK)));
        }
        return TwoSlotKernel.turn(f, moves, rng);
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

    function _settlePvp(uint256 region, uint256 handle, uint256 p1Word, uint256 winnerPlusOne) internal {
        results[handle] = winnerPlusOne | (block.timestamp << 8);
        if (p1Word & HOOK_BIT != 0) {
            IEngineHook(address(uint160(FrameLib.rload(region, FrameLib.R_HOOK)))).onBattleEnd(bytes32(handle));
        }
    }

    /// @dev Loads the four actives' STATIC words and buckets plus the global bucket.
    function _loadPvp(uint256 region, uint256 handle) internal view returns (uint256 f) {
        f = _allocFrame();
        uint256 p0Word;
        uint256 p1Word;
        uint256 core;
        p0Word = FrameLib.rload(region, FrameLib.R_P0);
        p1Word = FrameLib.rload(region, FrameLib.R_P1);
        core = FrameLib.rload(region, FrameLib.R_CORE);
        if ((p0Word >> FrameLib.GEN_SHIFT) & 0xFFFF != handle & 0xFFFF) {
            revert StaleHandle();
        }
        f.setWordRaw(FrameLib.W_CORE, core);
        f.setWordRaw(FrameLib.W_P0, p0Word);
        f.setWordRaw(FrameLib.W_P1, p1Word);
        f.setWordRaw(FrameLib.W_REGION, region);
        uint256 bw = (FrameLib.boostCountOf(core) + 1) >> 1;
        uint256 src = region + FrameLib.R_BOOST;
        uint256 dst = f + FrameLib.W_BOOST * 32;
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, bw) { i := add(i, 1) } {
                mstore(add(dst, shl(5, i)), sload(add(src, i)))
            }
        }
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

    /// @dev Writes only dirty words (EFFECT and BOOST words past the live counts are never written).
    function _commitPvp(uint256 f, uint256 region) internal {
        uint256 d = f.word(FrameLib.W_DIRTY);
        uint256 c = f.core();
        FrameLib.rstore(region, FrameLib.R_CORE, c);
        if (d & (1 << FrameLib.W_P1) != 0) {
            FrameLib.rstore(region, FrameLib.R_P1, f.word(FrameLib.W_P1));
        }
        uint256 effDirty = (d >> FrameLib.W_EFFECT) & ((uint256(1) << (FrameLib.BUCKETS * 3)) - 1);
        if (effDirty != 0) {
            uint256 p1Word = f.word(FrameLib.W_P1);
            for (uint256 b; b < FrameLib.BUCKETS; ++b) {
                uint256 n = FrameLib.bucketWordsOf(p1Word, b);
                for (uint256 k; k < n; ++k) {
                    uint256 w = 3 * b + k;
                    if ((effDirty >> w) & 1 != 0) {
                        FrameLib.rstore(region, FrameLib.R_EFFECT + w, f.word(FrameLib.W_EFFECT + w));
                    }
                }
            }
        }
        uint256 bc = FrameLib.boostCountOf(c);
        for (uint256 j; j << 1 < bc; ++j) {
            if (d & (1 << (FrameLib.W_BOOST + j)) != 0) {
                FrameLib.rstore(region, FrameLib.R_BOOST + j, f.word(FrameLib.W_BOOST + j));
            }
        }
    }

    /// @dev A zeroed frame: CALL word before it; after it the extra calldata word, the step index
    ///      (FrameLib.IDX_OFFSET) and the kit address cache (FrameLib.KIT_CACHE_OFFSET).
    function _allocFrame() internal pure returns (uint256 f) {
        uint256 alloc = FrameLib.FRAME_ALLOC;
        assembly ("memory-safe") {
            let p := mload(0x40)
            f := add(p, 0x20)
            mstore(0x40, add(f, alloc))
            codecopy(p, codesize(), add(alloc, 0x20)) // zeroed, from the CALL word on
        }
    }
}
