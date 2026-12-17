// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {NO_OP_MOVE_INDEX, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {Cmd} from "../../src/cleanroom/Cmd.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {RosterLib} from "../../src/cleanroom/RosterLib.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {KitBundle} from "../../src/cleanroom/kits/KitBundle.sol";
import {KitIds} from "../../src/cleanroom/kits/KitIds.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ParityKitBundle} from "./ParityKitBundle.sol";

/// @notice A kit upgrade as it ships: a new bundle holding the new kit code under a new kit id (here Get
///         Slippery v2, x2 attack and speed instead of x1.5), and a new roster version whose records
///         name that id. The bundle keeps every v1 kit, so v2 delegates its other hooks to v1 code.
/// @dev Test sentinel: this bundle's copy of kit 14's Get Slippery gives x3. A real upgrade never
///      changes an existing kit id's code; here it makes any old-version battle that ran on this
///      bundle (instead of its own version's) show up as x3.
contract UpgradedGlobBundle is ParityKitBundle {
    uint256 internal constant GLOB_V2 = 17;

    function _resolve(uint256 c, Out memory o) internal view override {
        uint256 kit = Cmd.callKit(c);
        bool slippery = (Cmd.callLocalId(c) == (KitIds.GET_SLIPPERY & 63)) && Cmd.callHook(c) == Cmd.HOOK_MOVE;
        if (slippery && (kit == GLOB_V2 || kit == KitIds.GLOB)) {
            uint256 lane = Cmd.boostLane(kit == GLOB_V2 ? 100 : 200, true);
            _push(o, Cmd.boostAdd(Cmd.callSelfLane(c), false, lane | (lane << 64)));
            return;
        }
        if (kit == GLOB_V2) {
            _resolveGlob(c, o);
            return;
        }
        super._resolve(c, o);
    }
}

library UpgradeIds {
    uint256 internal constant GET_SLIPPERY_V2 = (17 << 6) | (KitIds.GET_SLIPPERY & 63);
}

/// @notice Roster versions pin kit code: publishing a version with an upgraded kit changes battles
///         started under it and leaves battles pinned to the old version exactly as they were.
contract RosterVersioningTest is CleanroomReplayBase {
    uint256 constant V_UPGRADED = 3;
    uint256 constant GLOB_MON = KitIds.GLOB - 1;

    function setUp() public {
        p0 = address(0xA11CE);
        p1 = address(0xB0B);
        _setUpCleanroom();
    }

    /// @dev Glob (row GLOB_MON) leads p0's team; p1 brings four other CSV species.
    function _desc() internal pure returns (uint256) {
        uint256 d = TeamDescLib.DEFAULT_PICKS;
        return _team(GLOB_MON, 0, 1, 2, d) | (_team(3, 4, 5, 6, d) << 128);
    }

    /// @dev Glob's move slot holding Get Slippery under the default picks.
    function _slipperySlot() internal pure returns (uint256 k) {
        uint256[] memory pool = RosterData.pool(GLOB_MON);
        for (k = 0; k < 4; k++) {
            if (FrameLib.recId(pool[k]) == KitIds.GET_SLIPPERY) {
                return k;
            }
        }
        revert("no Get Slippery in the default picks");
    }

    /// @dev The CSV roster with Glob's Get Slippery record renamed to kit 17's mechanic.
    function _upgradedRows() internal pure returns (bytes memory) {
        uint256 n = RosterData.SPECIES;
        uint256[] memory baseS = new uint256[](n);
        uint256[][] memory pools = new uint256[][](n);
        for (uint256 id; id < n; id++) {
            baseS[id] = RosterData.baseStatic(id);
            pools[id] = RosterData.pool(id);
        }
        uint256 k = _slipperySlot();
        uint256 rec = pools[GLOB_MON][k];
        pools[GLOB_MON][k] = (rec & ~(uint256(0xFFFF) << 2)) | (UpgradeIds.GET_SLIPPERY_V2 << 2);
        return RosterLib.encode(baseS, pools);
    }

    function _start(uint256 region, uint256 version) internal returns (uint256 h) {
        vm.prank(p0);
        h = cr.startPvpDesc(region, p1, version, _desc());
    }

    function _turn(uint256 h, uint256 m0, uint256 m1, uint256 r) internal {
        cr.executePvpTurn(h, _entry(m0, m1, r));
    }

    function _attackDelta(uint256 h) internal view returns (int256) {
        return cr.statDeltas(cr.pvpFrame(h))[0][0];
    }

    function test_kitUpgradeLeavesPinnedBattlesAlone() public {
        uint256 slippery = _slipperySlot();
        uint256 r = uint256(keccak256("versioning"));
        // Battle A starts under the CSV roster and sends its leads in.
        uint256 a = _start(1, V_CSV);
        _turn(a, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, r);

        // The upgrade ships: a new bundle and version. Battle B starts under it; battle C, a control,
        // starts under the old version after the upgrade.
        catalog.publishRoster(V_UPGRADED, type(UpgradedGlobBundle).runtimeCode, _upgradedRows());
        catalog.setCurrentRoster(V_UPGRADED);
        uint256 b = _start(2, V_UPGRADED);
        uint256 c = _start(3, V_CSV);
        _turn(b, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, r);
        _turn(c, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, r);

        // Glob casts Get Slippery in all three.
        uint256 r2 = uint256(keccak256("versioning 2"));
        _turn(a, slippery, NO_OP_MOVE_INDEX, r2);
        _turn(b, slippery, NO_OP_MOVE_INDEX, r2);
        _turn(c, slippery, NO_OP_MOVE_INDEX, r2);

        uint256 atk = FrameLib.baseStatOf(RosterData.baseStatic(GLOB_MON), 0);
        assertEq(_attackDelta(a), int256(atk / 2), "pinned battle: v1 x1.5");
        assertEq(_attackDelta(c), int256(atk / 2), "old version after the upgrade: v1 x1.5");
        assertEq(_attackDelta(b), int256(atk), "upgraded version: v2 x2");

        // A and C ran the same turns on the same version: identical state.
        uint256[69] memory fa = cr.pvpFrame(a);
        uint256[69] memory fc = cr.pvpFrame(c);
        for (uint256 i = FrameLib.W_CORE; i < FrameLib.FRAME_WORDS; i++) {
            if (i == FrameLib.W_P0 || i == FrameLib.W_P1 || i == FrameLib.W_REGION) {
                continue; // region generation, start time
            }
            assertEq(fa[i], fc[i], "pinned battle matches a fresh v1 battle");
        }
    }

    /// @dev The production bundle (no parity parameters) publishes and serves kit calls.
    function test_productionBundleRuns() public {
        catalog.publishRoster(4, type(KitBundle).runtimeCode, RosterData.roster());
        uint256 h = _start(4, 4);
        _turn(h, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 1);
        _turn(h, _slipperySlot(), NO_OP_MOVE_INDEX, 2);
        uint256 atk = FrameLib.baseStatOf(RosterData.baseStatic(GLOB_MON), 0);
        assertEq(_attackDelta(h), int256(atk / 2), "Get Slippery x1.5");
    }
}
