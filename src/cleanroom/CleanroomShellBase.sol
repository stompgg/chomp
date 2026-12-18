// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../Enums.sol";
import {IEngineHook} from "../IEngineHook.sol";
import {BattleEndContext, MonState} from "../Structs.sol";
import {ECDSA} from "../lib/ECDSA.sol";
import {EIP712} from "../lib/EIP712.sol";
import {CleanroomCatalog} from "./CleanroomCatalog.sol";
import {FrameLib} from "./FrameLib.sol";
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

/// @title CleanroomShellBase
/// @notice What the singles and doubles engines share (ARCHITECTURE.md sections 4, 5 and 9): roster
///         handles, frame allocation, the stateless start frame, and the storage-backed PvP shell.
///         - A signed start puts a battle in a client-chosen region at REGION_BASE + index *
///           REGION_WORDS (layout FrameLib.R_*). Regions are reclaimable once finished or stale.
///         - A dual-signed turn is staged into the region's ring, or run with any staged turns in one
///           load and one commit; the load reads only the words a turn touches and the commit writes
///           only dirty words.
///         - Forfeit, stale end and settlement (the PvpEnd record plus the optional end hook; no
///           stored result, see winnerOf).
///         Each leaf supplies its mode, signed offer, active-slot load, staged-turn runner, turn
///         signature scheme and entry points.
/// @dev Kit code lives in the battle's roster version (CleanroomCatalog.publishRoster: one contract
///      holding the version's kit bundle and rows), so a battle runs the kit code it started with and a
///      turn touches one roster account for every kit call and STATIC decode.
abstract contract CleanroomShellBase is EIP712 {
    using FrameLib for uint256;

    uint256 internal constant MODE_SINGLES = 0;
    uint256 internal constant MODE_DOUBLES = 1;

    uint256 internal constant REGION_BASE = uint256(keccak256("chomp.cleanroom.region"));
    uint256 internal constant REGION_WORDS = 128;
    /// @dev A handle is region index << HANDLE_INDEX_SHIFT | region generation.
    uint256 internal constant HANDLE_INDEX_SHIFT = 16;
    uint256 internal constant GEN_MASK = 0xFFFF;
    /// @dev Region indices are below 2^24 (a handle is 40 bits, the compact entries name 3 bytes), so
    ///      REGION_BASE + index * REGION_WORDS stays in the region space and cannot be aimed at another
    ///      mapping's slots (offerNonces) by a crafted index.
    uint256 internal constant MAX_REGIONS = uint256(1) << 24;
    uint256 internal constant START_MASK = 0xFFFFFFFFFF; // P0 start timestamp, 40 bits
    uint256 internal constant MAX_BATTLE_DURATION = 1 hours;
    /// @dev The gas an end hook is given, fixed (not "all but 1/64"): p0 picks the hook, so it must not
    ///      be able to freeze an ending. Settlement reverts NotEnoughGas unless the caller left the cap
    ///      plus the 63/64 holdback plus HOOK_RESERVE, so a hook can fail only by its own doing (revert
    ///      or exceeding the cap), never because a caller starved it. The registry's PvP hook
    ///      (GachaTeamRegistry.onBattleEnd with both players human) measures about 171k on the
    ///      optimized profile for a first game, which writes every reward slot fresh (CleanroomPvpRegistry
    ///      .t.sol), so the cap leaves 3.5x headroom. Callers of a game-ending (or stale-settling)
    ///      transaction must leave about 630k gas beyond the call's own work.
    uint256 internal constant HOOK_GAS = 600_000;
    uint256 internal constant HOOK_RESERVE = 20_000;
    /// @dev IEngineHook.onBattleEnd(bytes32).
    uint256 internal constant ON_BATTLE_END_SELECTOR = 0x1758847e;
    /// @dev HDR rule bit: the region has an end hook (address at FrameLib.R_HOOK).
    uint256 internal constant HOOK_BIT = uint256(1) << FrameLib.HDR_HOOK_SHIFT;
    /// @dev HDR bits 243-248: turns staged in the ring and not yet run (frame P1 bits 250-255).
    uint256 internal constant BUFFERED_SHIFT = FrameLib.HDR_BUFFERED_SHIFT;
    uint256 internal constant BUFFERED_MASK = 0x3F;
    /// @dev The staged-turn ring at FrameLib.R_RING, indexed by turn id.
    uint256 internal constant RING_SIZE = 16;
    /// @dev Stateless frames hold every STATIC word and every bucket.
    uint256 internal constant ALL_LOADED =
        (uint256(0xFF) << FrameLib.LOADED_S_SHIFT) | (uint256(0x1FF) << FrameLib.LOADED_E_SHIFT);

    /// @dev R_HOOK word of a battle with an end hook: hook address 160 | REGISTRY_FLAG @160 | p0 team
    ///      index 16 @176 | p1 team index 16 @192. A registry battle (started from the game-layer
    ///      registry's teams) always has the registry as its hook; the flag makes the engine publish the
    ///      battle's settlement context for the registry's callbacks (getBattleEndContext), and the
    ///      team indices are what that context reports. Catalog battles never set it, so no custom hook
    ///      can use the registry's reward logic on teams that were not registry teams.
    uint256 internal constant REGISTRY_FLAG = uint256(1) << 160;
    uint256 internal constant HOOK_P0_TEAM_SHIFT = 176;
    uint256 internal constant HOOK_P1_TEAM_SHIFT = 192;
    uint256 internal constant ADDRESS_MASK = (uint256(1) << 160) - 1;

    /// @dev Transient settlement snapshot the registry's battle-end callbacks read (one settlement per
    ///      call): +0 CORE | +1 p0 address, p0 team index @160 | +2 p1 address, p1 team index @160 |
    ///      +3 P1 (actives) | +4..+11 per lane: folded stats (5 x 24) | base stamina 4 @120 | base stats
    ///      (5 x 12) @128, stat order attack, defense, spAtk, spDef, speed | +12 the battle key.
    uint256 internal constant SETTLE_SLOT = uint256(keccak256("chomp.cleanroom.settle"));

    address public immutable owner;
    CleanroomCatalog public immutable catalog;

    /// @notice The game-layer registry (teams and rewards). Set once: it is constructed against the
    ///         engines' addresses, so it cannot be an immutable here.
    ICleanroomRegistry public registry;

    mapping(address => uint256) public offerNonces;

    /// @notice A PvP battle's end record: an anonymous log with two topics, the battle handle then the
    ///         winner side + 1 (1 = p0, 2 = p1), and no data. Topic 0 is the handle, as in the turn
    ///         record, so one eth_getLogs filter on the handle returns a battle's turns and its end; the
    ///         topic count tells them apart (turn: 1, end: 2). The engines' named events carry their
    ///         signature as topic 0, which is never a handle (handles are below 2^40). Emitted once, at
    ///         settlement (last turn, forfeit or stale end). There is no stored result: `winnerOf` reads
    ///         the region while the battle still holds it, and this log is the durable record.
    event PvpEnd(uint256 indexed handle, uint256 indexed winnerPlusOne) anonymous;

    error NotOwner();
    error KitDeployFailed();
    error RegionBusy();
    error StaleHandle();
    error NotAPlayer();
    error BadNonce();
    error InvalidSignature();
    error NotPlayers();
    error BufferFull();
    error GameAlreadyOver();
    error NotStale();
    error UnknownRoster();
    error NotEnoughGas();
    error BadRegion();
    error NotSelf();
    error RegistrySet();
    error NoRegistry();
    error NoSettlement();
    error OfferExpired();

    /// @notice The end hook failed (reverted, ran out of its gas cap or had no ABI to answer): the
    ///         battle's end is settled all the same. Cheap: one topic besides the signature.
    event PvpHookFailed(uint256 indexed handle);

    /// @notice A PvP battle started in a region. Everything a replay needs besides the turn records:
    ///         `p0AndVersion` is p0's address in bits 0-159 and the roster version in bits 160-175,
    ///         `p1` the other player and `desc` the match descriptor (TeamDescLib: p0's four mon
    ///         descriptors in the low 128 bits, p1's in the high; each row 12 | facet 4 | picks 16). With
    ///         the roster version's published rows, the descriptor rebuilds both teams exactly as they
    ///         were at the start, whatever the players change afterwards.
    event PvpStart(uint256 indexed handle, uint256 p0AndVersion, uint256 p1, uint256 desc);

    /// @notice A staged batch could not run and was dropped: `count` turns from turn id `turnId`. The
    ///         battle is unchanged; the players re-sign from `turnId`.
    event PvpTurnsDropped(uint256 indexed handle, uint256 turnId, uint256 count);

    /// @notice A player voided their open offers: every offer signed with a nonce below `nonce` is dead.
    event OffersCancelled(address indexed player, uint256 nonce);

    constructor(CleanroomCatalog _catalog) {
        owner = msg.sender;
        catalog = _catalog;
    }

    function setRegistry(ICleanroomRegistry r) external onlyOwner {
        if (address(registry) != address(0)) {
            revert RegistrySet();
        }
        registry = r;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) {
            revert NotOwner();
        }
        _;
    }

    // =========================================================================================
    // Mode hooks
    // =========================================================================================

    /// @dev The battle mode stored in P0 (FrameLib.MODE_SHIFT).
    function _mode() internal pure virtual returns (uint256);

    /// @dev Loads the actives' STATIC words and buckets (plus the global bucket) and their EFFSTAT.
    function _loadActives(uint256 f, uint256 p1Word) internal view virtual;

    /// @dev Runs one turn from a staged ring word.
    function _runStaged(uint256 f, uint256 word) internal virtual returns (uint256 winnerPlusOne);

    // =========================================================================================
    // Rosters
    // =========================================================================================

    /// @dev Roster `version`'s handle (TeamDescLib.open; 0 if unpublished): the contract, published by
    ///      the catalog, that holds the version's kit code and rows.
    function _rosterOf(uint256 version) internal view returns (uint256) {
        return TeamDescLib.open(TeamDescLib.rosterAddress(address(catalog), version));
    }

    /// @dev A stateless frame over two catalog teams: their match descriptor decoded against its roster.
    function _catalogFrame(address p0, address p1, uint256 teamIndices) internal view returns (uint256 f) {
        (uint256 version, uint256 desc) = catalog.getMatchDesc(p0, teamIndices & 0xFFFF, p1, teamIndices >> 16);
        return _descFrame(p0, p1, version, desc);
    }

    /// @dev A stateless frame over a match descriptor and the roster version it names rows of. The frame
    ///      keeps both (descriptor at FrameLib.DESC_OFFSET, version in P0's roster bits), so the game's
    ///      settlement event can carry them: a game replays from its logs and calldata alone.
    function _descFrame(address p0, address p1, uint256 version, uint256 desc) internal view returns (uint256 f) {
        uint256 roster = _rosterOf(version);
        if (roster == 0) {
            revert UnknownRoster();
        }
        f = _statelessFrame(p0, p1, roster, TeamDescLib.decodeMatch(roster, desc));
        f.setDesc(desc);
        f.setWordRaw(FrameLib.W_P0, f.word(FrameLib.W_P0) | (version << FrameLib.ROSTER_SHIFT));
    }

    /// @dev The registry's match descriptor for msg.sender against `cpu`, on its current roster version.
    function _registryFrame(address cpu, uint256 teamIndex, uint256 cpuConfig) internal view returns (uint256 f) {
        (uint256 version, uint256 desc) = registry.getCpuMatchDesc(msg.sender, teamIndex, cpu, cpuConfig);
        return _descFrame(msg.sender, cpu, version, desc);
    }

    /// @dev The match descriptor and roster version of a stateless frame built by _descFrame.
    function _descOf(uint256 f) internal pure returns (uint256 version, uint256 desc) {
        version = (f.word(FrameLib.W_P0) >> FrameLib.ROSTER_SHIFT) & TeamDescLib.MAX_VERSION;
        uint256 at = f + FrameLib.DESC_OFFSET;
        assembly ("memory-safe") {
            desc := mload(at)
        }
    }

    // =========================================================================================
    // Frames
    // =========================================================================================

    /// @dev A zeroed frame with one reserved word before it for the kit CALL word, one after it for
    ///      a hook's extra calldata word (the OnComputeOrder order word), then the step index
    ///      (FrameLib.IDX_OFFSET), the match descriptor and the roster handle.
    function _newFrame() internal pure returns (uint256 f) {
        uint256 alloc = FrameLib.FRAME_ALLOC;
        assembly ("memory-safe") {
            let p := mload(0x40)
            f := add(p, 0x20)
            mstore(0x40, add(f, alloc))
            // Zeroed, from the CALL word on. Memory past msize is zero already: copy zeros only over
            // the part an earlier use touched.
            let len := add(alloc, 0x20)
            let used := msize()
            if gt(used, p) {
                if lt(sub(used, p), len) {
                    len := sub(used, p)
                }
                codecopy(p, codesize(), len)
            }
        }
    }

    /// @dev A stateless battle-start frame (no region): every STATIC word loaded, each side's slot 0
    ///      holding mon 0 (doubles' slot 1 empty until its turn-0 send-in).
    /// @param roster The roster handle every kit call goes to (TeamDescLib.open).
    /// @param w [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4]
    function _statelessFrame(address p0, address p1, uint256 roster, uint256[16] memory w)
        internal
        pure
        returns (uint256 f)
    {
        f = _newFrame();
        f.setRoster(roster);
        for (uint256 i; i < 4; ++i) {
            f.setWordRaw(FrameLib.W_STATIC_S + i, w[i]);
            f.setWordRaw(FrameLib.W_STATIC_M + i, w[4 + i]);
            f.setWordRaw(FrameLib.W_STATIC_S + 4 + i, w[8 + i]);
            f.setWordRaw(FrameLib.W_STATIC_M + 4 + i, w[12 + i]);
        }
        f.setWordRaw(FrameLib.W_CORE, FrameLib.initialCore(w));
        f.setWordRaw(FrameLib.W_P0, uint256(uint160(p0)) | (_mode() << FrameLib.MODE_SHIFT));
        f.setWordRaw(FrameLib.W_P1, uint256(uint160(p1)) | FrameLib.START_ACTIVES);
        f.setWordRaw(FrameLib.W_DIRTY, ALL_LOADED);
        SinglesKernel.refreshEffStatSlot(f, 0);
        SinglesKernel.refreshEffStatSlot(f, 2);
    }

    // =========================================================================================
    // PvP start
    // =========================================================================================

    /// @notice Cancels every open offer the caller signed with a nonce below `newNonce` (offers are
    ///         consumed in nonce order, so raising the nonce kills all the outstanding ones at once).
    function cancelOffers(uint256 newNonce) external {
        if (newNonce <= offerNonces[msg.sender] || newNonce > type(uint64).max) {
            revert BadNonce();
        }
        offerNonces[msg.sender] = newNonce;
        emit OffersCancelled(msg.sender, newNonce);
    }

    /// @dev Checks and consumes p0's signed offer (`digest`: the leaf's EIP-712 offer hash, which
    ///      covers `deadline`, the last second p1 may submit it, and the nonce). Leaves declare the
    ///      offer struct (its typehash is per mode and per team source) and pass its fields.
    function _consumeOffer(
        address p0,
        address p1,
        uint256 nonce,
        bytes32 digest,
        uint256 deadline,
        bytes32 r,
        bytes32 vs
    ) internal {
        if (msg.sender != p1) {
            revert NotAPlayer();
        }
        if (block.timestamp > deadline) {
            revert OfferExpired();
        }
        if (nonce != offerNonces[p0]) {
            revert BadNonce();
        }
        if (ECDSA.recover(digest, r, vs) != p0) {
            revert InvalidSignature();
        }
        offerNonces[p0] = nonce + 1;
    }

    /// @dev The signed start over catalog teams (test stand-in): consumes the offer, then starts the
    ///      battle in region `regionIndex` with `endHook` as its (optional) end hook.
    function _signedStart(
        uint256 regionIndex,
        address p0,
        address p1,
        uint256 teamIndices,
        address endHook,
        uint256 nonce,
        bytes32 digest,
        uint256 deadline,
        bytes32 r,
        bytes32 vs
    ) internal returns (uint256 handle) {
        _consumeOffer(p0, p1, nonce, digest, deadline, r, vs);
        handle = _startRegion(regionIndex, p0, p1, teamIndices, endHook);
    }

    /// @dev The signed start over the game-layer registry's teams: the registry resolves both players'
    ///      live teams (ownership as the legacy registry validates it) against its current roster
    ///      version, and the registry is the battle's end hook with the team indices recorded for its
    ///      reward settlement (see REGISTRY_FLAG).
    function _signedRegistryStart(
        uint256 regionIndex,
        address p0,
        address p1,
        uint256 teams,
        uint256 nonce,
        bytes32 digest,
        uint256 deadline,
        bytes32 r,
        bytes32 vs
    ) internal returns (uint256 handle) {
        ICleanroomRegistry reg = registry;
        if (address(reg) == address(0)) {
            revert NoRegistry();
        }
        _consumeOffer(p0, p1, nonce, digest, deadline, r, vs);
        (uint256 version, uint256 desc) = reg.getPvpMatchDesc(p0, teams & 0xFFFF, p1, teams >> 16);
        handle = _openRegion(
            regionIndex,
            p0,
            p1,
            version,
            desc,
            uint256(uint160(address(reg))) | REGISTRY_FLAG | ((teams & 0xFFFF) << HOOK_P0_TEAM_SHIFT)
                | ((teams >> 16) << HOOK_P1_TEAM_SHIFT)
        );
    }

    /// @dev Starts a battle over catalog teams in a free, finished, or stale (past
    ///      MAX_BATTLE_DURATION) region. teamIndices: p0 team 16 | p1 team 16 @16.
    function _startRegion(uint256 regionIndex, address p0, address p1, uint256 teamIndices, address endHook)
        internal
        returns (uint256 handle)
    {
        (uint256 version, uint256 desc) = catalog.getMatchDesc(p0, teamIndices & 0xFFFF, p1, teamIndices >> 16);
        handle = _openRegion(regionIndex, p0, p1, version, desc, uint256(uint160(endHook)));
    }

    /// @dev Opens region `regionIndex` for a battle (descriptor `desc` over roster `version`; `hookWord`
    ///      the R_HOOK word, 0 for no end hook): the region must be free, finished, or stale, and a
    ///      stale battle is settled first.
    function _openRegion(
        uint256 regionIndex,
        address p0,
        address p1,
        uint256 version,
        uint256 desc,
        uint256 hookWord
    ) internal returns (uint256 handle) {
        if (regionIndex >= MAX_REGIONS) {
            revert BadRegion();
        }
        uint256 region = REGION_BASE + regionIndex * REGION_WORDS;
        uint256 oldHdr = FrameLib.rload(region, FrameLib.R_HDR);
        if (oldHdr != 0) {
            uint256 oldState = FrameLib.rload(region, FrameLib.R_STATE);
            if (FrameLib.stWinner(oldState) == 0) {
                if (block.timestamp < _startOf(oldHdr) + MAX_BATTLE_DURATION) {
                    revert RegionBusy();
                }
                // A stale battle is settled before its region is reused, as endStalePvp would: p0
                // credited, PvpEnd emitted, the hook called (failure tolerated). The players are not
                // known here (the region stores their pair hash), which only matters to rewards, and
                // a timeout grants none.
                _endRegion(
                    region,
                    (regionIndex << HANDLE_INDEX_SHIFT) | ((oldHdr >> FrameLib.GEN_SHIFT) & GEN_MASK),
                    oldHdr,
                    oldState,
                    1,
                    address(0),
                    address(0)
                );
                // The hook ran arbitrary code: the region must be as settled (a re-entrant start would
                // have bumped the generation).
                if (FrameLib.rload(region, FrameLib.R_HDR) != oldHdr) {
                    revert RegionBusy();
                }
            }
        }
        handle = _writeRegion(regionIndex, oldHdr, p0, p1, version, desc, hookWord);
    }

    /// @dev Writes a battle's start words (HDR with the pair hash and roster version, STATE, hook, the
    ///      match descriptor) into a region whose previous HDR is `oldHdr`, bumping its generation. Does not
    ///      check the region is free. The battle is pinned to roster `version`: its STATIC words are
    ///      decoded from the descriptor and that roster (TeamDescLib) each time a turn needs them, so a
    ///      later roster version never changes it.
    function _writeRegion(
        uint256 regionIndex,
        uint256 oldHdr,
        address p0,
        address p1,
        uint256 version,
        uint256 desc,
        uint256 hookWord
    ) internal returns (uint256 handle) {
        if (regionIndex >= MAX_REGIONS) {
            revert BadRegion();
        }
        if (version > TeamDescLib.MAX_VERSION) {
            revert UnknownRoster();
        }
        uint256 roster = _rosterOf(version);
        if (roster == 0) {
            revert UnknownRoster();
        }
        uint256 region = REGION_BASE + regionIndex * REGION_WORDS;
        uint256 gen = ((oldHdr >> FrameLib.GEN_SHIFT) + 1) & GEN_MASK;
        FrameLib.rstore(
            region,
            FrameLib.R_HDR,
            FrameLib.pairHash(p0, p1) | (gen << FrameLib.GEN_SHIFT) | (_mode() << FrameLib.MODE_SHIFT)
                | (uint256(uint40(block.timestamp)) << FrameLib.START_SHIFT) | (version << FrameLib.ROSTER_SHIFT)
                | (hookWord != 0 ? HOOK_BIT : 0)
        );
        FrameLib.rstore(
            region, FrameLib.R_STATE, FrameLib.packState(TeamDescLib.initialCore(roster, desc), FrameLib.START_ACTIVES)
        );
        if (hookWord != 0) {
            FrameLib.rstore(region, FrameLib.R_HOOK, hookWord);
        }
        FrameLib.rstore(region, FrameLib.R_DESC, desc);
        handle = (regionIndex << HANDLE_INDEX_SHIFT) | gen;
        emit PvpStart(handle, uint256(uint160(p0)) | (version << 160), uint256(uint160(p1)), desc);
    }

    // =========================================================================================
    // PvP turns
    // =========================================================================================

    /// @notice Runs every staged turn (permissionless: each was signature-checked when staged).
    ///         `p0` and `p1` are the battle's players (checked against the region's pair hash), which
    ///         a game-ending drain needs to settle rewards. If a staged turn cannot run (the kernel
    ///         reverts: a full effect list, an unsupported command), the whole staged batch is dropped
    ///         (PvpTurnsDropped) and nothing else changes; see _drainStaged. Returns the winner side + 1
    ///         if the batch ended the game, else 0.
    function executeBuffered(uint256 handle, address p0, address p1) external returns (uint256 winnerPlusOne) {
        (uint256 region, uint256 hdr,) = _regionHeader(handle);
        if (FrameLib.pairHash(p0, p1) != hdr & FrameLib.HDR_PAIR_MASK) {
            revert NotPlayers();
        }
        if (_buffered(hdr) == 0) {
            return 0;
        }
        (, winnerPlusOne) = _drainStaged(handle, region, p0, p1);
    }

    /// @dev drainBuffered(uint256) selector (checked by CleanroomPvpShell.t.sol).
    uint256 internal constant DRAIN_SELECTOR = 0xb99f5c55;

    /// @notice Self-call target of _drainStaged: loads the region, runs the staged turns and commits.
    ///         Settlement is left to the caller, so a gas shortfall there cannot look like a failed turn.
    function drainBuffered(uint256 handle) external returns (uint256 winnerPlusOne) {
        if (msg.sender != address(this)) {
            revert NotSelf();
        }
        (uint256 f, uint256 region) = _loadPvp(handle);
        winnerPlusOne = _drain(f, region, handle);
        _commitPvp(f, region);
    }

    /// @dev Runs the region's staged turns in a catchable self-call (the only place the shell catches a
    ///      kernel failure; a turn that is submitted and run directly just reverts, leaving nothing
    ///      behind). Returns (false, 0) if the batch could not run: then every staged turn is dropped,
    ///      the staged count cleared and the battle left exactly where the last executed turn left it,
    ///      so the players can re-sign from that turn id (or forfeit). Returns (true, 0) after a clean
    ///      drain and (true, winner) if the drain ended the game (settled here).
    ///      A caller cannot make a good batch fail by starving it: a failure counts only if the call
    ///      left at least 1/8 of the gas it started with, and an out-of-gas call keeps about 1/64.
    function _drainStaged(uint256 handle, uint256 region, address p0, address p1)
        internal
        returns (bool proceed, uint256 winnerPlusOne)
    {
        uint256 g0 = gasleft();
        bool ok;
        assembly ("memory-safe") {
            mstore(0x00, shl(224, DRAIN_SELECTOR))
            mstore(0x04, handle)
            ok := call(gas(), address(), 0, 0x00, 0x24, 0x00, 0x20)
            if ok {
                winnerPlusOne := mload(0x00)
            }
        }
        uint256 hdr = FrameLib.rload(region, FrameLib.R_HDR);
        if (ok) {
            if (winnerPlusOne != 0) {
                _settlePvp(region, handle, hdr, winnerPlusOne, 0, p0, p1);
                return (false, winnerPlusOne);
            }
            return (true, 0);
        }
        if (gasleft() < (g0 >> 3)) {
            revert NotEnoughGas();
        }
        emit PvpTurnsDropped(handle, FrameLib.stTurnId(FrameLib.rload(region, FrameLib.R_STATE)), _buffered(hdr));
        FrameLib.rstore(region, FrameLib.R_HDR, hdr & ~(BUFFERED_MASK << BUFFERED_SHIFT));
        return (false, 0);
    }

    /// @dev Runs a signature-checked turn `word` (turn id `turnId`) on the region whose header words are
    ///      `hdr` and `state`: staged turns first (if any), then the turn itself, in one load and one
    ///      commit on the clean path. The turn is logged only if it runs: when the staged batch was
    ///      dropped or ended the game, the turn does not run and nothing is logged for it (the call
    ///      returns the batch's winner, 0 when dropped).
    function _runSigned(
        uint256 handle,
        uint256 region,
        uint256 hdr,
        uint256 state,
        uint256 word,
        uint256 turnId,
        address revealer
    ) internal returns (uint256 winnerPlusOne) {
        if (_buffered(hdr) != 0) {
            bool proceed;
            (address a, address b) = turnId & 1 == 0 ? (msg.sender, revealer) : (revealer, msg.sender);
            (proceed, winnerPlusOne) = _drainStaged(handle, region, a, b);
            if (!proceed) {
                return winnerPlusOne;
            }
            hdr = FrameLib.rload(region, FrameLib.R_HDR);
            state = FrameLib.rload(region, FrameLib.R_STATE);
        }
        uint256 f = _loadFrame(region, hdr, state);
        _emitTurn(handle, turnId, word);
        winnerPlusOne = _runStaged(f, word);
        _commitPvp(f, region);
        if (winnerPlusOne != 0) {
            (address a, address b) = turnId & 1 == 0 ? (msg.sender, revealer) : (revealer, msg.sender);
            (uint256 loadedHdr,) = _loadedHeader(f);
            _settlePvp(region, handle, loadedHdr, winnerPlusOne, f, a, b);
        }
    }

    /// @dev A region's stored header words (HDR, STATE) for `handle`; reverts if the region has been
    ///      reused since.
    function _regionHeader(uint256 handle) internal view returns (uint256 region, uint256 hdr, uint256 state) {
        region = REGION_BASE + (handle >> HANDLE_INDEX_SHIFT) * REGION_WORDS;
        hdr = FrameLib.rload(region, FrameLib.R_HDR);
        state = FrameLib.rload(region, FrameLib.R_STATE);
        // A handle is 40 bits: a longer one names no region (and must not alias other storage).
        if ((hdr >> FrameLib.GEN_SHIFT) & GEN_MASK != handle & GEN_MASK || handle >> 40 != 0) {
            revert StaleHandle();
        }
    }

    /// @dev The header of a region with room in its ring for one more staged turn.
    function _stagingHeader(uint256 handle) internal view returns (uint256 region, uint256 hdr, uint256 state) {
        (region, hdr, state) = _regionHeader(handle);
        if (_buffered(hdr) >= RING_SIZE) {
            revert BufferFull();
        }
    }

    /// @dev Appends a validated turn word to the ring (the count lives in HDR).
    function _stage(uint256 region, uint256 hdr, uint256 state, uint256 word) internal {
        FrameLib.rstore(region, FrameLib.R_RING + ((FrameLib.stTurnId(state) + _buffered(hdr)) & (RING_SIZE - 1)), word);
        FrameLib.rstore(region, FrameLib.R_HDR, hdr + (uint256(1) << BUFFERED_SHIFT));
    }

    /// @dev The turn a signature covers (after the staged ones) and whether it is even (p0 commits,
    ///      p1 reveals) or odd. Reverts once the game is over. `hdr` and `state` are the stored words.
    function _committerTurn(uint256 hdr, uint256 state) internal pure returns (uint256 turnId, bool even) {
        if (FrameLib.stWinner(state) != 0) {
            revert GameAlreadyOver();
        }
        turnId = FrameLib.stTurnId(state) + _buffered(hdr);
        even = turnId & 1 == 0;
    }

    /// @dev The committer must be msg.sender and `revealer` the other player: their pair, in turn order
    ///      (p0 commits even turns), must hash to the battle's pair hash.
    function _checkPlayers(uint256 hdr, bool even, address revealer) internal view {
        uint256 h = even ? FrameLib.pairHash(msg.sender, revealer) : FrameLib.pairHash(revealer, msg.sender);
        if (h != hdr & FrameLib.HDR_PAIR_MASK) {
            revert NotPlayers();
        }
    }

    /// @dev The turn record, emitted only for a turn that runs (a direct turn in its own tx, a staged turn
    ///      as the drain reaches it; a dropped batch logs nothing): one anonymous log whose only topic is the battle handle (so a client can
    ///      filter one battle's turns with eth_getLogs), and 34 bytes of data, `turn id 2 | word 32`
    ///      (big-endian), where `word` is the turn as the ring stores it (singles: p0 move 8 | p0 extra
    ///      16 | p0 salt 104 | p1 move 8 | p1 extra 16 | p1 salt 104 from the low bits; doubles: side
    ///      0's word | side 1's << 128, each slot0 move 8 | slot0 extra 16 | slot1 move 8 | slot1 extra
    ///      16 | salt 80). Every move, payload and salt of every turn is in it, so a battle replays from
    ///      logs alone. The engine's other logs have at least two topics (its named events: signature
    ///      and an indexed field; the anonymous PvpEnd: handle and winner), so a one-topic log from the
    ///      engine is always a turn record.
    function _emitTurn(uint256 handle, uint256 turnId, uint256 word) internal {
        assembly ("memory-safe") {
            mstore(0x00, shl(240, turnId))
            mstore(0x02, word)
            log1(0x00, 34, handle)
        }
    }

    /// @dev Runs the staged turns in order and clears the count, logging each turn's record as it runs.
    function _drain(uint256 f, uint256 region, uint256 handle) internal returns (uint256 winnerPlusOne) {
        uint256 p1 = f.word(FrameLib.W_P1);
        uint256 buffered = (p1 >> FrameLib.P1_BUFFERED_SHIFT) & BUFFERED_MASK;
        if (buffered == 0) {
            return 0;
        }
        f.setWord(FrameLib.W_P1, p1 & ~(BUFFERED_MASK << FrameLib.P1_BUFFERED_SHIFT));
        uint256 first = f.turnId();
        for (uint256 k; k < buffered; ++k) {
            uint256 word = FrameLib.rload(region, FrameLib.R_RING + ((first + k) & (RING_SIZE - 1)));
            _emitTurn(handle, first + k, word);
            winnerPlusOne = _runStaged(f, word);
            if (winnerPlusOne != 0) {
                break;
            }
        }
    }

    /// @dev A frame over the region's header words, boost words and actives (the mode's load).
    function _loadPvp(uint256 handle) internal view returns (uint256 f, uint256 region) {
        uint256 hdr;
        uint256 state;
        (region, hdr, state) = _regionHeader(handle);
        f = _loadFrame(region, hdr, state);
    }

    /// @dev A compact entry's region header: it names only the region, so the handle carries the
    ///      region's current generation. Needs no stale check: the turn signature binds the battle key
    ///      (handle and start timestamp), so a signature for an earlier battle in the region does not
    ///      verify.
    function _headerAt(uint256 regionIndex)
        internal
        view
        returns (uint256 region, uint256 hdr, uint256 state, uint256 handle)
    {
        region = REGION_BASE + regionIndex * REGION_WORDS;
        hdr = FrameLib.rload(region, FrameLib.R_HDR);
        state = FrameLib.rload(region, FrameLib.R_STATE);
        handle = (regionIndex << HANDLE_INDEX_SHIFT) | ((hdr >> FrameLib.GEN_SHIFT) & GEN_MASK);
    }

    function _loadFrame(uint256 region, uint256 hdr, uint256 state) internal view returns (uint256 f) {
        f = _newFrame();
        f.setWordRaw(FrameLib.W_TMP, FrameLib.TMP_UNLOADED_UNIONS);
        (uint256 core, uint256 p1Vol) = FrameLib.unpackState(state);
        (uint256 p0Word, uint256 p1Stable) = FrameLib.hdrFrameWords(hdr);
        f.setWordRaw(FrameLib.W_CORE, core);
        f.setWordRaw(FrameLib.W_P0, p0Word);
        f.setWordRaw(FrameLib.W_P1, p1Stable | p1Vol);
        uint256 stash = f + FrameLib.LOADED_HDR_OFFSET;
        assembly ("memory-safe") {
            mstore(stash, state)
            mstore(add(stash, 0x20), hdr)
        }
        f.setWordRaw(FrameLib.W_REGION, region);
        f.setDesc(FrameLib.rload(region, FrameLib.R_DESC));
        f.setRoster(_rosterOf((p0Word >> FrameLib.ROSTER_SHIFT) & TeamDescLib.MAX_VERSION));
        uint256 bw = (FrameLib.boostCountOf(core) + 1) >> 1;
        uint256 src = region + FrameLib.R_BOOST;
        uint256 dst = f + FrameLib.W_BOOST * 32;
        assembly ("memory-safe") {
            for { let i := 0 } lt(i, bw) { i := add(i, 1) } {
                mstore(add(dst, shl(5, i)), sload(add(src, i)))
            }
        }
        _loadActives(f, f.word(FrameLib.W_P1));
    }

    /// @dev The region's STATE and HDR words as `_loadPvp` read them.
    function _loadedHeader(uint256 f) internal pure returns (uint256 hdr, uint256 st) {
        uint256 stash = f + FrameLib.LOADED_HDR_OFFSET;
        assembly ("memory-safe") {
            st := mload(stash)
            hdr := mload(add(stash, 0x20))
        }
    }

    /// @dev Commits and, at game over, settles (players unknown: the unsigned test entry).
    function _finishPvp(uint256 f, uint256 region, uint256 handle, uint256 winnerPlusOne) internal {
        _commitPvp(f, region);
        if (winnerPlusOne != 0) {
            (uint256 hdr,) = _loadedHeader(f);
            _settlePvp(region, handle, hdr, winnerPlusOne, f, address(0), address(0));
        }
    }

    /// @dev Writes only words that changed: STATE (CORE plus P1's per-turn bits) and HDR (P1's other
    ///      bits) when their packed values differ from the loaded ones, and dirty EFFECT and BOOST words.
    ///      EFFECT and BOOST words entirely past the live counts are stale by definition and are never
    ///      written (and so never cleared to zero).
    function _commitPvp(uint256 f, uint256 region) internal {
        uint256 d = f.word(FrameLib.W_DIRTY);
        uint256 c = f.core();
        uint256 p1Word = f.word(FrameLib.W_P1);
        uint256 st = FrameLib.packState(c, p1Word);
        (uint256 loadedHdr, uint256 loadedSt) = _loadedHeader(f);
        if (st != loadedSt) {
            FrameLib.rstore(region, FrameLib.R_STATE, st);
        }
        if (d & (1 << FrameLib.W_P1) != 0) {
            uint256 h = FrameLib.hdrOf(f.word(FrameLib.W_P0), p1Word) | (loadedHdr & FrameLib.HDR_PAIR_MASK);
            if (h != loadedHdr) {
                FrameLib.rstore(region, FrameLib.R_HDR, h);
            }
        }
        // EFFECT words: dirty ones within their bucket's live word count (word w is bucket w / 3's
        // (w % 3)th), visited by set bit.
        uint256 dirty = (d >> FrameLib.W_EFFECT) & ((uint256(1) << (FrameLib.BUCKETS * 3)) - 1);
        while (dirty != 0) {
            uint256 w = _lowestBit32(dirty);
            dirty &= dirty - 1;
            uint256 b = w / 3;
            if (w - 3 * b < FrameLib.bucketWordsOf(p1Word, b)) {
                FrameLib.rstore(region, FrameLib.R_EFFECT + w, f.word(FrameLib.W_EFFECT + w));
            }
        }
        // BOOST words: dirty ones within the live count.
        dirty = (d >> FrameLib.W_BOOST) & ((uint256(1) << ((FrameLib.boostCountOf(c) + 1) >> 1)) - 1);
        while (dirty != 0) {
            uint256 j = _lowestBit32(dirty);
            dirty &= dirty - 1;
            FrameLib.rstore(region, FrameLib.R_BOOST + j, f.word(FrameLib.W_BOOST + j));
        }
    }

    /// @dev Index of the lowest set bit of a nonzero x below 2^28 (the commit's dirty masks: 27 EFFECT
    ///      words, 16 BOOST words). The lowest bit is 2^r, and 2^r mod 29 is different for every r
    ///      below 28, so it indexes a byte table: byte (2^r mod 29) holds r.
    function _lowestBit32(uint256 x) internal pure returns (uint256 r) {
        assembly ("memory-safe") {
            r := byte(mod(and(x, sub(0, x)), 29), 0x000001050216060c030a171907120d1b04150b0918111a140810130f0e000000)
        }
    }

    // =========================================================================================
    // PvP end
    // =========================================================================================

    /// @notice Concede: the other side wins. `opponent` is the other player (the region stores only
    ///         the pair's hash).
    function forfeitPvp(uint256 handle, address opponent) external {
        (uint256 region, uint256 hdr, uint256 state) = _liveRegion(handle);
        uint256 pair = hdr & FrameLib.HDR_PAIR_MASK;
        uint256 winnerPlusOne;
        address a;
        address b;
        if (FrameLib.pairHash(msg.sender, opponent) == pair) {
            winnerPlusOne = 2;
            (a, b) = (msg.sender, opponent);
        } else if (FrameLib.pairHash(opponent, msg.sender) == pair) {
            winnerPlusOne = 1;
            (a, b) = (opponent, msg.sender);
        } else {
            revert NotAPlayer();
        }
        _endRegion(region, handle, hdr, state, winnerPlusOne, a, b);
    }

    /// @notice Anyone may end a battle older than MAX_BATTLE_DURATION; p0 is credited (legacy end()).
    function endStalePvp(uint256 handle) external {
        (uint256 region, uint256 hdr, uint256 state) = _liveRegion(handle);
        if (block.timestamp < _startOf(hdr) + MAX_BATTLE_DURATION) {
            revert NotStale();
        }
        _endRegion(region, handle, hdr, state, 1, address(0), address(0));
    }

    function _liveRegion(uint256 handle)
        internal
        view
        returns (uint256 region, uint256 hdr, uint256 state)
    {
        (region, hdr, state) = _regionHeader(handle);
        if (FrameLib.stWinner(state) != 0) {
            revert GameAlreadyOver();
        }
    }

    function _endRegion(
        uint256 region,
        uint256 handle,
        uint256 hdr,
        uint256 state,
        uint256 winnerPlusOne,
        address p0,
        address p1
    ) internal {
        FrameLib.rstore(region, FrameLib.R_STATE, FrameLib.stWithWinner(state, winnerPlusOne));
        _settlePvp(region, handle, hdr, winnerPlusOne, 0, p0, p1);
    }

    /// @notice A PvP battle's winner side + 1 (1 = p0, 2 = p1), or 0 while it is in progress. Read from
    ///         the region's STATE word, so it answers only while the handle is current: it reverts
    ///         StaleHandle once a later battle has reused the region (from then on the PvpEnd log is
    ///         the record). An end hook may call it: the winner is committed before the hook runs.
    function winnerOf(uint256 handle) external view returns (uint256) {
        (,, uint256 state) = _regionHeader(handle);
        return FrameLib.stWinner(state);
    }

    /// @dev Game over: the PvpEnd record and the end hook (same interface as the legacy engine hooks).
    ///      The winner is already in the region's STATE word (committed by the caller). The hook is a
    ///      low-level call with a fixed gas cap and no return data copied: a hook that reverts, burns
    ///      its cap or returns a huge blob cannot block the ending (PvpHookFailed is emitted instead).
    ///      A registry battle first publishes its settlement context for the registry's callbacks
    ///      (`f`: the committed battle's frame, or 0 to reload it from the region; `p0` and `p1`: the
    ///      players if the caller knows them, which only a rewarded ending needs).
    function _settlePvp(
        uint256 region,
        uint256 handle,
        uint256 hdr,
        uint256 winnerPlusOne,
        uint256 f,
        address p0,
        address p1
    ) internal {
        emit PvpEnd(handle, winnerPlusOne);
        if (hdr & HOOK_BIT != 0) {
            uint256 hookWord = FrameLib.rload(region, FrameLib.R_HOOK);
            if (hookWord & REGISTRY_FLAG != 0) {
                if (f == 0) {
                    f = _loadFrame(region, hdr, FrameLib.rload(region, FrameLib.R_STATE));
                }
                _stash(
                    f,
                    handle,
                    uint256(uint160(p0)) | (((hookWord >> HOOK_P0_TEAM_SHIFT) & 0xFFFF) << 160),
                    uint256(uint160(p1)) | (((hookWord >> HOOK_P1_TEAM_SHIFT) & 0xFFFF) << 160)
                );
            }
            address hook = address(uint160(hookWord & ADDRESS_MASK));
            bool ok;
            bool starved;
            assembly ("memory-safe") {
                starved := lt(gas(), add(add(HOOK_GAS, div(HOOK_GAS, 63)), HOOK_RESERVE))
                if iszero(starved) {
                    mstore(0x00, shl(224, ON_BATTLE_END_SELECTOR))
                    mstore(0x04, handle)
                    ok := call(HOOK_GAS, hook, 0, 0x00, 0x24, 0, 0)
                }
            }
            if (starved) {
                revert NotEnoughGas();
            }
            if (!ok) {
                emit PvpHookFailed(handle);
            }
        }
    }

    // =========================================================================================
    // Settlement context (the legacy views the registry's battle-end code calls back)
    // =========================================================================================

    /// @dev Publishes a finished battle's context in transient storage: `a` and `b` are p0's and p1's
    ///      address with their team index at bit 160. A lane the battle never loaded is decoded from
    ///      its descriptor (STATIC_S only) first.
    function _stash(uint256 f, uint256 key, uint256 a, uint256 b) internal {
        uint256 base = SETTLE_SLOT;
        uint256 c = f.core();
        uint256 p1w = f.word(FrameLib.W_P1);
        assembly ("memory-safe") {
            tstore(base, c)
            tstore(add(base, 1), a)
            tstore(add(base, 2), b)
            tstore(add(base, 3), p1w)
            tstore(add(base, 12), key)
        }
        for (uint256 l; l < 8; ++l) {
            f.ensureStaticS(l);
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
    }

    /// @notice The finished battle's summary, served while its end hook runs (a registry battle's PvP
    ///         settlement, or a registry CPU game's). Reverts for any other key.
    function getBattleEndContext(bytes32 key) external view returns (BattleEndContext memory ctx) {
        uint256 base = SETTLE_SLOT;
        uint256 c;
        uint256 a;
        uint256 b;
        uint256 p1w;
        uint256 k;
        assembly ("memory-safe") {
            c := tload(base)
            a := tload(add(base, 1))
            b := tload(add(base, 2))
            p1w := tload(add(base, 3))
            k := tload(add(base, 12))
        }
        if (k != uint256(key) || k == 0) {
            revert NoSettlement();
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

    function getMonStatesForSide(bytes32 key, uint256 playerIndex) external view returns (MonState[] memory states) {
        states = new MonState[](4);
        for (uint256 m; m < 4; ++m) {
            states[m] = _stashedState(key, (playerIndex << 2) | m);
        }
    }

    function getMonStateForBattle(bytes32 key, uint256 playerIndex, uint256 monIndex, MonStateIndexName stateVarIndex)
        external
        view
        returns (int32)
    {
        MonState memory st = _stashedState(key, (playerIndex << 2) | monIndex);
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

    function _stashedState(bytes32 key, uint256 l) internal view returns (MonState memory st) {
        uint256 base = SETTLE_SLOT;
        uint256 c;
        uint256 v;
        uint256 k;
        assembly ("memory-safe") {
            c := tload(base)
            v := tload(add(base, add(4, l)))
            k := tload(add(base, 12))
        }
        if (k != uint256(key) || k == 0) {
            revert NoSettlement();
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

    // =========================================================================================
    // Word decoders
    // =========================================================================================

    /// @dev The start timestamp of a HDR or frame P0 word.
    function _startOf(uint256 hdr) internal pure returns (uint256) {
        return (hdr >> FrameLib.START_SHIFT) & START_MASK;
    }

    /// @dev The battle key turn signatures bind (the DualSigned*Reveal `battleKey`): the handle (region
    ///      index and 16-bit generation) with the battle's start timestamp above it, bits 40-79. The
    ///      generation alone repeats after 65,536 starts in a region, and then an old reveal signature
    ///      would verify again; the start timestamp (already in HDR, so no extra read) makes the key
    ///      unique to the battle for as long as two battles in one region start in different seconds.
    function _battleKey(uint256 handle, uint256 hdr) internal pure returns (bytes32) {
        return bytes32(handle | (_startOf(hdr) << 40));
    }

    /// @dev The staged-turn count of a HDR word.
    function _buffered(uint256 hdr) internal pure returns (uint256) {
        return (hdr >> BUFFERED_SHIFT) & BUFFERED_MASK;
    }
}
