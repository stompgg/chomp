// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {IKitPublisher} from "./CleanroomReplayBase.sol";
import {DifferentialBase} from "./DifferentialBase.sol";
import {DoublesHarness} from "./DoublesHarness.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {console} from "forge-std/console.sol";

/// @notice Doubles differential: the singles fuzzer's random teams played as a doubles battle on the
///         legacy Engine (startBattleWithMode(DOUBLES) + executeBatchedSlotTurns, one turn per call) and
///         on the clean-room TwoSlotKernel, compared after every turn (all eight lanes, all four slots,
///         the forced-switch mask, winner and turn id). CLEANROOM_DIFF_SEED replays one seed.
contract CleanroomDoublesDifferentialTest is DifferentialBase, IMatchmaker {
    // Move mix per slot: switch below 10%, rest below 20%, else a move slot at a random target.
    uint256 constant SWITCH_PCT = 10;
    uint256 constant REST_PCT = 20;

    DoublesHarness dh;

    function setUp() public override {
        super.setUp();
        dh = new DoublesHarness(catalog);
        _publishKits(IKitPublisher(address(dh)));
    }

    function _startLegacyDoubles() internal returns (bytes32 key) {
        _approveMatchmaker(address(this));
        (key,) = legacy.computeBattleKey(p0, p1);
        legacy.startBattleWithMode(_doublesBattle(), BATTLE_MODE_DOUBLES);
    }

    struct Slots {
        uint256[4] actives;
        uint256 flag;
    }

    function _legacySlots(bytes32 key) internal view returns (Slots memory s) {
        uint256[4] memory a = legacy.getActiveSlots(key);
        for (uint256 i; i < 4; i++) {
            s.actives[i] = a[i] == 0xFF ? 0xF : a[i];
        }
        s.flag = legacy.getBattleContext(key).playerSwitchForTurnFlag;
    }

    function _crSlots(uint256[69] memory fr) internal pure returns (Slots memory s) {
        for (uint256 i; i < 4; i++) {
            s.actives[i] = (fr[FrameLib.W_P1] >> (FrameLib.ACTIVES_SHIFT + 4 * i)) & 0xF;
        }
        s.flag = FrameLib.flagOf(fr[FrameLib.W_CORE]);
    }

    /// @dev One slot's limb (move 8 | extra 16) for the coming turn.
    function _pickSlot(uint256 r, ReplaySnapshot memory st, Slots memory sl, uint256 slot, bool mustSwitch)
        internal
        pure
        returns (uint256)
    {
        uint256 side = slot >> 1;
        uint256 roll = r % 100;
        if (mustSwitch || roll < SWITCH_PCT) {
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && t != sl.actives[slot] && t != sl.actives[slot ^ 1]) {
                    target = t;
                    break;
                }
            }
            return SWITCH_MOVE_INDEX | (target << 8);
        }
        if (roll < REST_PCT) {
            return NO_OP_MOVE_INDEX;
        }
        uint256 payload = (r >> 24) % 4;
        uint256 tr = (r >> 32) % 16;
        uint256 targetBits;
        if (tr < 9) {
            targetBits = 1 << ((side ^ 1) * 2 + (tr & 1)); // an opposing slot
        } else if (tr < 12) {
            targetBits = 1 << (slot ^ 1); // the ally
        } else if (tr < 13) {
            targetBits = 1 << slot; // self
        }
        return ((r >> 16) % 4) | ((payload | (targetBits << 12)) << 8);
    }

    function testFuzz_doublesDifferential(uint256 seed) public {
        seed = vm.envOr("CLEANROOM_DIFF_SEED", seed);
        uint256[16] memory w = _teams(_side(seed, 0), _side(seed, 1));
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _startLegacyDoubles();
        dh.startWords(p0, p1, w);

        ReplaySnapshot memory st = _legacySnapshot(key);
        Slots memory sl = _legacySlots(key);
        for (uint256 t; t < MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 5000 + t);
            uint256[] memory pair = new uint256[](2);
            for (uint256 s; s < 4; s++) {
                bool forced = sl.flag != 2 && (sl.flag & (1 << s)) != 0;
                pair[s >> 1] |= _pickSlot(_rand(r, s), st, sl, s, forced || st.turnId == 0) << ((s & 1) * 24);
            }
            pair[0] |= uint256(uint80(r >> 48)) << 48;
            pair[1] |= uint256(uint80(r >> 160)) << 48;
            if (diffLog) {
                console.log("turn", t);
                for (uint256 s; s < 4; s++) {
                    uint256 limb = (pair[s >> 1] >> ((s & 1) * 24)) & 0xFFFFFF;
                    uint256 act = sl.actives[s];
                    uint256 rec = act < 4 && (limb & 0xFF) < 4
                        ? (w[(s >> 1) * 8 + 4 + act] >> ((limb & 0xFF) * 64)) & 0xFFFFFFFFFFFFFFFF
                        : 0;
                    console.log("  slot/active/move", s, act, limb & 0xFF);
                    console.log("     extra/rec", limb >> 8, rec);
                }
            }
            legacy.executeBatchedSlotTurns(key, pair);
            legacy.resetCallContext();
            dh.step(pair[0], pair[1]);

            st = _legacySnapshot(key);
            sl = _legacySlots(key);
            uint256[69] memory fr = dh.frame();
            ReplaySnapshot memory cs = _frameSnapshot(fr);
            Slots memory csl = _crSlots(fr);
            if (diffLog) {
                _logAfter(st, cs);
                console.log(
                    "  after slots legacy",
                    sl.actives[0] * 1000 + sl.actives[1] * 100 + sl.actives[2] * 10 + sl.actives[3],
                    sl.flag
                );
                console.log(
                    "  after slots cr    ",
                    csl.actives[0] * 1000 + csl.actives[1] * 100 + csl.actives[2] * 10 + csl.actives[3],
                    csl.flag
                );
            }
            // Slot lanes compared below; the singles-shaped fields are not meaningful in doubles.
            cs.actives = st.actives;
            cs.flag = st.flag;
            _assertSame(st, cs, t, "doubles");
            for (uint256 i; i < 4; i++) {
                assertEq(
                    csl.actives[i],
                    sl.actives[i],
                    string.concat("doubles turn ", vm.toString(t), " slot ", vm.toString(i))
                );
            }
            assertEq(csl.flag, sl.flag, string.concat("doubles turn ", vm.toString(t), " flag"));
        }
    }
}
