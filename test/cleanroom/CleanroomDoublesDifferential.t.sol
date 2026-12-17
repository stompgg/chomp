// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {ITeamRegistry} from "../../src/game-layer/ITeamRegistry.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {KitIds} from "../../src/cleanroom/kits/KitIds.sol";
import {StatusKit} from "../../src/cleanroom/kits/StatusKit.sol";
import {EmbursaKit} from "../../src/cleanroom/kits/EmbursaKit.sol";
import {SofabbiKit} from "../../src/cleanroom/kits/SofabbiKit.sol";
import {InutiaKit} from "../../src/cleanroom/kits/InutiaKit.sol";
import {PengymKit} from "../../src/cleanroom/kits/PengymKit.sol";
import {GorillaxKit} from "../../src/cleanroom/kits/GorillaxKit.sol";
import {GhouliathKit} from "../../src/cleanroom/kits/GhouliathKit.sol";
import {MalalienKit} from "../../src/cleanroom/kits/MalalienKit.sol";
import {IblivionKit} from "../../src/cleanroom/kits/IblivionKit.sol";
import {CleanroomDifferentialTest} from "./CleanroomDifferential.t.sol";
import {DoublesHarness} from "./DoublesHarness.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";
import {console} from "forge-std/console.sol";

/// @notice Doubles differential: the singles fuzzer's random teams played as a doubles battle on the
///         legacy Engine (startBattleWithMode(DOUBLES) + executeBatchedSlotTurns, one turn per call) and
///         on the clean-room TwoSlotKernel, compared after every turn (all eight lanes, all four slots,
///         the forced-switch mask, winner and turn id). CLEANROOM_DIFF_SEED replays one seed.
contract CleanroomDoublesDifferentialTest is CleanroomDifferentialTest, IMatchmaker {
    DoublesHarness dh;

    function setUp() public override {
        super.setUp();
        dh = new DoublesHarness(catalog);
        dh.publishKit(0, type(StatusKit).creationCode);
        dh.publishKit(
            KitIds.EMBURSA, abi.encodePacked(type(EmbursaKit).creationCode, abi.encode(ReplayData.MAINNET_TINDERCLAWS))
        );
        dh.publishKit(KitIds.SOFABBI, type(SofabbiKit).creationCode);
        dh.publishKit(KitIds.INUTIA, type(InutiaKit).creationCode);
        dh.publishKit(KitIds.PENGYM, type(PengymKit).creationCode);
        dh.publishKit(KitIds.GORILLAX, type(GorillaxKit).creationCode);
        dh.publishKit(KitIds.GHOULIATH, type(GhouliathKit).creationCode);
        dh.publishKit(KitIds.MALALIEN, type(MalalienKit).creationCode);
        dh.publishKit(KitIds.IBLIVION, type(IblivionKit).creationCode);
    }

    /// @dev The singles fuzz case is covered by its own suite.
    function testFuzz_differential(uint256) public override {}

    function _startLegacyDoubles() internal returns (bytes32 key) {
        address[] memory toAdd = new address[](1);
        toAdd[0] = address(this);
        vm.prank(p0);
        legacy.updateMatchmakers(toAdd, new address[](0));
        vm.prank(p1);
        legacy.updateMatchmakers(toAdd, new address[](0));
        Battle memory battle = Battle({
            p0: p0,
            p0TeamIndex: 0,
            p1: p1,
            p1TeamIndex: 0,
            p2: address(0),
            p2TeamIndex: 0,
            p3: address(0),
            p3TeamIndex: 0,
            teamRegistry: ITeamRegistry(address(legacyRegistry)),
            rngOracle: IRandomnessOracle(address(0)),
            ruleset: IRuleset(INLINE_STAMINA_REGEN_RULESET),
            moveManager: address(this),
            matchmaker: IMatchmaker(address(this)),
            engineHooks: new IEngineHook[](0)
        });
        (key,) = legacy.computeBattleKey(p0, p1);
        legacy.startBattleWithMode(battle, BATTLE_MODE_DOUBLES);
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
        if (mustSwitch || roll < 10) {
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
        if (roll < 20) {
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
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        legacyRegistry.setTeam(p0, a.legacy);
        legacyRegistry.setTeam(p1, b.legacy);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _startLegacyDoubles();
        uint256[16] memory w;
        for (uint256 i; i < 4; i++) {
            w[i] = a.s[i];
            w[4 + i] = a.m[i];
            w[8 + i] = b.s[i];
            w[12 + i] = b.m[i];
        }
        dh.startWords(p0, p1, w);
        if (vm.envOr("CLEANROOM_DIFF_LOG", false)) {
            for (uint256 i; i < 8; i++) {
                uint256 sw = i < 4 ? a.s[i] : b.s[i - 4];
                console.log("lane/monId/speed", i, (sw >> 88) & 0xFF, (sw >> 64) & 0xFFF);
            }
        }

        ReplaySnapshot memory st = _legacySnapshot(key);
        Slots memory sl = _legacySlots(key);
        for (uint256 t; t < MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 5000 + t);
            uint256[2] memory side;
            for (uint256 s; s < 4; s++) {
                uint256 rs = _rand(r, s);
                bool forced = sl.flag != 2 && (sl.flag & (1 << s)) != 0;
                uint256 limb = _pickSlot(rs, st, sl, s, forced || st.turnId == 0);
                side[s >> 1] |= limb << ((s & 1) * 24);
            }
            side[0] |= (uint256(uint80(r >> 48))) << 48;
            side[1] |= (uint256(uint80(r >> 160))) << 48;
            uint256[] memory pair = new uint256[](2);
            pair[0] = side[0];
            pair[1] = side[1];
            if (vm.envOr("CLEANROOM_DIFF_LOG", false)) {
                console.log("turn", t);
                for (uint256 s; s < 4; s++) {
                    uint256 limb = (side[s >> 1] >> ((s & 1) * 24)) & 0xFFFFFF;
                    uint256 act = sl.actives[s];
                    uint256 rec = act < 4 && (limb & 0xFF) < 4 ? (w[(s >> 1) * 8 + 4 + act] >> ((limb & 0xFF) * 64)) & 0xFFFFFFFFFFFFFFFF : 0;
                    console.log("  slot/active/move", s, act, limb & 0xFF);
                    console.log("     extra/rec", limb >> 8, rec);
                }
                for (uint256 l; l < 8; l++) {
                    console.log("  lane hp/st", l, uint256(st.hpDelta[l] + 100000), uint256(st.stamina[l]));
                }
            }
            legacy.executeBatchedSlotTurns(key, pair);
            legacy.resetCallContext();
            dh.step(side[0], side[1]);

            st = _legacySnapshot(key);
            sl = _legacySlots(key);
            uint256[69] memory fr = dh.frame();
            ReplaySnapshot memory cs = _frameSnapshot(fr);
            Slots memory csl = _crSlots(fr);
            if (vm.envOr("CLEANROOM_DIFF_LOG", false)) {
                for (uint256 l; l < 8; l++) {
                    console.log("  after lane legacy/cr hp", l, uint256(st.hpDelta[l] + 100000), uint256(cs.hpDelta[l] + 100000));
                    console.log("     legacy/cr stamina", uint256(st.stamina[l]), uint256(cs.stamina[l]));
                }
            }
            // Slot lanes compared below; the singles-shaped fields are not meaningful in doubles.
            cs.actives = st.actives;
            cs.flag = st.flag;
            _assertSame(st, cs, t, "doubles");
            for (uint256 i; i < 4; i++) {
                assertEq(csl.actives[i], sl.actives[i], string.concat("doubles turn ", vm.toString(t), " slot ", vm.toString(i)));
            }
            assertEq(csl.flag, sl.flag, string.concat("doubles turn ", vm.toString(t), " flag"));
        }
    }
}
