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

    /// @notice A PvP start offer: p0 signs, p1 submits. `nonce` must equal offerNonces[p0].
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

    event DoublesBattle(address indexed player, uint256 packed);
    event DoublesPvpStart(uint256 indexed handle, address p0, address p1);
    event SlotTurnMoves(uint40 indexed handle, uint256 side0, uint256 side1);

    error OddEntries();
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
        uint256 f = _statelessFrame(
            msg.sender, cpu, catalog.getMatchWords(msg.sender, teamIndices & 0xFFFF, cpu, teamIndices >> 16)
        );
        uint256 n;
        (winnerPlusOne, n) = _run(f, entries);
        uint256 c = f.core();
        emit DoublesBattle(
            msg.sender,
            winnerPlusOne | (n << 2) | ((teamIndices & 0xFFFFFFFF) << 18) | (FrameLib.koMask(c) << 50)
                | (FrameLib.turnIdOf(c) << 58)
        );
    }

    /// @notice Packed-entry twin of playDoublesRaw: `packed` is an 8-byte seed then fixed 7-bit slot
    ///         codes, four per turn, with implicit per-turn salts (PackedEntries). Turn i's rng equals the
    ///         raw path's with side-0 salt seed << 16 | (i + 1) and side-1 salt 0.
    function playDoublesPacked(address cpu, uint256 teamIndices, bytes calldata packed)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _statelessFrame(
            msg.sender, cpu, catalog.getMatchWords(msg.sender, teamIndices & 0xFFFF, cpu, teamIndices >> 16)
        );
        uint256 n;
        (winnerPlusOne, n) = _runPacked(f, packed);
        uint256 c = f.core();
        emit DoublesBattle(
            msg.sender,
            winnerPlusOne | (n << 2) | ((teamIndices & 0xFFFFFFFF) << 18) | (FrameLib.koMask(c) << 50)
                | (FrameLib.turnIdOf(c) << 58)
        );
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
            keccak256(abi.encode(DOUBLES_OFFER_TYPEHASH, o.p0, o.p1, o.p0Team, o.p1Team, o.endHook, o.nonce));
        return _hashTypedData(structHash);
    }

    /// @notice Starts a doubles PvP battle in a client-chosen region: p0 signs, p1 submits.
    function startDoublesPvpSigned(uint256 regionIndex, PvpOffer calldata o, bytes32 r, bytes32 vs)
        external
        returns (uint256 handle)
    {
        uint256 teamIndices = uint256(o.p0Team) | (uint256(o.p1Team) << 16);
        handle = _signedStart(regionIndex, o.p0, o.p1, teamIndices, o.endHook, o.nonce, hashOffer(o), r, vs);
        emit DoublesPvpStart(handle, o.p0, o.p1);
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
        (uint256 f, uint256 region) = _loadPvp(handle);
        uint256 pair = _validateSlotTurn(
            handle,
            f.word(FrameLib.W_P0),
            f.word(FrameLib.W_P1),
            _loadedState(f),
            committerSidePacked,
            revealerSidePacked,
            r,
            vs
        );
        emit SlotTurnMoves(uint40(handle), pair & SIDE_MASK, pair >> 128);
        winnerPlusOne = _drainThenRun(f, region, handle, pair);
    }

    /// @notice Stages a signed doubles turn (one ring word); executeBuffered or the next submit runs it.
    function submitSlotTurn(
        uint256 handle,
        uint256 committerSidePacked,
        uint256 revealerSidePacked,
        bytes32 r,
        bytes32 vs
    ) external {
        (uint256 region, uint256 p0Word, uint256 p1Word, uint256 state) = _stagingHeader(handle);
        uint256 pair = _validateSlotTurn(handle, p0Word, p1Word, state, committerSidePacked, revealerSidePacked, r, vs);
        _stage(region, p1Word, state, pair);
        emit SlotTurnMoves(uint40(handle), pair & SIDE_MASK, pair >> 128);
    }

    /// @dev Legacy _validateAndPackSlotTurn (doubles): committer by turn parity, revealer signs
    ///      DualSignedSlotReveal(handle, turn id, keccak(committer side word), revealer side word).
    ///      Returns side0 | side1 << 128.
    function _validateSlotTurn(
        uint256 handle,
        uint256 p0Word,
        uint256 p1Word,
        uint256 state,
        uint256 committerSidePacked,
        uint256 revealerSidePacked,
        bytes32 r,
        bytes32 vs
    ) internal view returns (uint256) {
        if (committerSidePacked >> 128 != 0 || revealerSidePacked >> 128 != 0) {
            revert SideWordOverflow();
        }
        (uint256 turnId, bool even) = _committerTurn(p0Word, p1Word, state);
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
        return
            even ? committerSidePacked | (revealerSidePacked << 128) : revealerSidePacked | (committerSidePacked << 128);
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
