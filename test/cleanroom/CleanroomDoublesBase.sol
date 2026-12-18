// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {BATTLE_MODE_DOUBLES, NO_OP_MOVE_INDEX, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {CleanroomGasBase} from "./CleanroomGasBase.sol";
import {DoublesHarness} from "./DoublesHarness.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";

/// @notice Shared plumbing of the doubles gas suites: both engines with every kit, this contract as the
///         legacy matchmaker and move manager, and the random doubles script generator.
abstract contract CleanroomDoublesBase is CleanroomGasBase, IMatchmaker {
    uint256 constant DOUBLES_MAX_TURNS = 80; // then a forfeit
    // Script move mix per slot: switch below 8%, rest below 15%, else a move at a live opposing slot.
    uint256 constant DOUBLES_SWITCH_PCT = 8;
    uint256 constant DOUBLES_REST_PCT = 15;

    CleanroomDoublesEngine dce;
    /// @dev The coverage mirror (CORPUS_COVERAGE=true): each corpus game replayed on the doubles kernel.
    DoublesHarness covDh;

    function setUp() public virtual override {
        super.setUp();
        dce = new CleanroomDoublesEngine(catalog);
        _approveMatchmaker(address(this));
        if (covOn) {
            covDh = new DoublesHarness(catalog);
        }
    }

    /// @dev Starts the clean-room mirror of a doubles corpus game.
    function _covStartDoubles() internal {
        (uint256 version, uint256 desc) = _covTeams();
        uint256 roster = TeamDescLib.open(catalog.rosterAddress(version));
        uint256[16] memory w;
        for (uint256 l; l < 8; l++) {
            uint256 at = (l >> 2) * 8 + (l & 3);
            (w[at], w[at + 4]) = TeamDescLib.decode(roster, TeamDescLib.monAt(desc, l));
        }
        covDh.startWords(p0, p1, version, w);
    }

    /// @dev Calldata of a p0-signed CleanroomDoublesEngine.startDoublesPvpSigned for p0 vs p1 (team 0 each)
    ///      in `region`, submitted by p1.
    function _doublesStartCd(uint256 region, address endHook) internal view returns (bytes memory) {
        return _doublesStartCd(region, endHook, type(uint64).max);
    }

    function _doublesStartCd(uint256 region, address endHook, uint64 deadline) internal view returns (bytes memory) {
        CleanroomDoublesEngine.PvpOffer memory o = CleanroomDoublesEngine.PvpOffer({
            p0: p0,
            p1: p1,
            p0Team: 0,
            p1Team: 0,
            endHook: endHook,
            nonce: uint64(dce.offerNonces(p0)),
            deadline: deadline
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "DoublesOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce,uint64 deadline)"
                ),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.endHook,
                o.nonce,
                o.deadline
            )
        );
        (bytes32 r, bytes32 vs) =
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomDoublesEngine", address(dce)), structHash);
        return abi.encodeCall(dce.startDoublesPvpSigned, (region, o, r, vs));
    }

    function _cooled() internal view virtual override returns (address[] memory) {
        return _set(address(catalog), address(legacyRegistry));
    }

    /// @dev One slot's random limb (move 8 | extra 16) from the current legacy state: a switch below
    ///      DOUBLES_SWITCH_PCT% (or when forced), a rest below DOUBLES_REST_PCT%, else a move at a live
    ///      opposing slot, the move weighted by _weightedSlot against that target. `st` needs the actives'
    ///      stamina and status.
    function _limb(
        uint256 r,
        ReplaySnapshot memory st,
        uint256[4] memory act,
        uint256 slot,
        bool mustSwitch,
        uint256 match_
    ) internal pure returns (uint256) {
        uint256 side = slot >> 1;
        if (mustSwitch || r % 100 < DOUBLES_SWITCH_PCT) {
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && t != act[slot] && t != act[slot ^ 1]) {
                    target = t;
                    break;
                }
            }
            return SWITCH_MOVE_INDEX | (target << 8);
        }
        if (r % 100 < DOUBLES_REST_PCT) {
            return NO_OP_MOVE_INDEX;
        }
        // A move at a live opposing slot.
        uint256 opp = (side ^ 1) * 2 + ((r >> 32) & 1);
        if (act[opp] == 0xFF || st.ko[(side ^ 1) * 4 + act[opp]]) {
            opp ^= 1;
        }
        if (act[slot] == 0xFF) {
            return NO_OP_MOVE_INDEX; // an empty slot acts only on a send-in
        }
        uint256 lane = side * 4 + act[slot];
        uint256 targetStatus = act[opp] == 0xFF ? 0 : st.status[(side ^ 1) * 4 + act[opp]];
        uint256 move = _weightedSlot(r >> 16, match_, lane, st.stamina[lane], targetStatus);
        return move | ((((r >> 24) % 4) | ((uint256(1) << opp) << 12)) << 8);
    }

    /// @dev The policy's move for slot `slot` in place of `limb` (see _policySlot): the strongest affordable
    ///      damaging move against a live opposing slot, chosen as _limb chooses its target, with the target
    ///      bits set in the payload.
    function _policyLimb(
        uint256 limb,
        uint256 rr,
        uint256[4] memory act,
        uint256 slot,
        ReplaySnapshot memory st,
        uint256 match_
    ) internal view returns (uint256) {
        uint256 side = slot >> 1;
        uint256 opp = (side ^ 1) * 2 + ((rr >> 32) & 1);
        if (act[opp] == 0xFF || st.ko[(side ^ 1) * 4 + act[opp]]) {
            opp ^= 1;
        }
        if (act[opp] == 0xFF) {
            return limb;
        }
        uint256 lane = side * 4 + act[slot];
        (bool hit, uint256 pick) = _policySlot(rr, match_, lane, st.stamina[lane], (side ^ 1) * 4 + act[opp]);
        return hit ? pick | ((((rr >> 24) % 4) | ((uint256(1) << opp) << 12)) << 8) : limb;
    }

    /// @dev Plays a legal random doubles game on the legacy Engine (one turn per call, until game over
    ///      or DOUBLES_MAX_TURNS, then a forfeit) and returns its wire-word pairs. Turn t's rng is
    ///      `_rand(seed, saltBase + t)`.
    function _generateDoubles(uint256 seed, uint256 saltBase)
        internal
        returns (uint256[] memory entries, bool finished)
    {
        (bytes32 key,) = legacy.computeBattleKey(p0, p1);
        legacy.startBattleWithMode(_doublesBattle(), BATTLE_MODE_DOUBLES);
        delete genKinds;
        uint256[] memory buf = new uint256[](DOUBLES_MAX_TURNS * 2);
        uint256 n;
        ReplaySnapshot memory st = _legacyPickState(key);
        uint256 match_ = _speciesMatch();
        if (covOn) {
            _covStartDoubles();
        }
        for (uint256 t; t < DOUBLES_MAX_TURNS; t++) {
            uint256[4] memory act = legacy.getActiveSlots(key);
            uint256 r = _rand(seed, saltBase + t);
            uint256[] memory pair = new uint256[](2);
            if (st.flag == 2 && st.turnId != 0) {
                uint256 lanes;
                for (uint256 s; s < 4; s++) {
                    if (act[s] != 0xFF) {
                        lanes |= uint256(1) << ((s >> 1) * 4 + act[s]);
                    }
                }
                _withLanes(key, st, lanes);
            }
            uint256[4] memory played;
            uint256 acting;
            for (uint256 s; s < 4; s++) {
                bool forced = st.flag != 2 && (st.flag & (1 << s)) != 0;
                uint256 limb = _limb(_rand(r, s), st, act, s, forced || st.turnId == 0, match_);
                if (policyPct != 0 && st.flag == 2 && st.turnId != 0 && act[s] != 0xFF) {
                    limb = _policyLimb(limb, _rand(r, s), act, s, st, match_);
                }
                pair[s >> 1] |= limb << ((s & 1) * 24);
                if (act[s] != 0xFF) {
                    played[acting++] = limb & 0xFF;
                }
            }
            genKinds.push(bytes1(uint8(_turnKind(st.turnId == 0, st.flag != 2, played, acting))));
            if (saltSeed == 0) {
                pair[0] |= uint256(uint80(r >> 48)) << 48;
                pair[1] |= uint256(uint80(r >> 160)) << 48;
            } else {
                pair[0] |= ((saltSeed << 16) | (t + 1)) << 48;
            }
            legacy.executeBatchedSlotTurns(key, pair);
            legacy.resetCallContext();
            if (covOn) {
                // Acting slots only: every slot on a full turn (an empty one only on turn 0, its
                // send-in), the masked slots on a forced-switch turn.
                for (uint256 s; s < 4; s++) {
                    bool acts = st.flag == 2 ? (act[s] != 0xFF || st.turnId == 0) : (st.flag & (1 << s)) != 0;
                    if (acts) {
                        _covChoice((s >> 1) * 4 + (act[s] == 0xFF ? 0 : act[s]), pair[s >> 1] >> ((s & 1) * 24));
                    }
                }
                covDh.step(pair[0], pair[1]);
                _covFrame(covDh.frame());
            }
            buf[n++] = pair[0];
            buf[n++] = pair[1];
            if (legacy.getBattleContext(key).winnerIndex != 2) {
                finished = true; // snapshot views read freed storage once the battle is over
                break;
            }
            st = _legacyPickState(key);
        }
        if (!finished) {
            vm.prank(p0);
            legacy.forfeit(key);
        }
        entries = _prefix(buf, n);
    }
}
