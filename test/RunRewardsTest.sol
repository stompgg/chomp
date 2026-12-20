// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../src/Constants.sol";
import {IEngine} from "../src/IEngine.sol";
import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";
import {MonExp} from "../src/game-layer/MonExp.sol";
import {MonOwnership} from "../src/game-layer/MonOwnership.sol";
import {RunRewards} from "../src/game-layer/RunRewards.sol";
import {Ownable} from "../src/lib/Ownable.sol";
import {SubGameLib} from "../src/lib/SubGameLib.sol";

import {targetBits} from "./abstract/SlotWire.sol";
import {SubGameEngine, SubGameHelper} from "./abstract/SubGameHelper.sol";
import {MockGachaRNG} from "./mocks/MockGachaRNG.sol";
import {RawDamageMove} from "./mocks/RawDamageMove.sol";

contract RunRewardsTest is SubGameHelper {
    SubGameEngine engine;
    GachaTeamRegistry registry;
    uint256[2] rosters;

    uint8[8] points = [1, 2, 3, 4, 5, 6, 6, 6];
    uint16[8] exp = [2, 4, 6, 8, 10, 400, 12, 12];

    function setUp() public {
        vm.warp(10 days);
        engine = new SubGameEngine();
        registry = new GachaTeamRegistry(4, 4, engine, new MockGachaRNG(), GachaTeamRegistry(address(0)));
        registry.setRunRewards(points, exp, 2);
        uint256[] memory moves = new uint256[](1);
        moves[0] = 1 << 200;
        uint256[] memory abilities = new uint256[](1);
        abilities[0] = 1;
        for (uint256 i; i < 6; ++i) {
            registry.createMon(i, _stats(HP, 5, 10), moves, abilities, new bytes32[](0), new bytes32[](0));
        }
        vm.prank(PLAYER);
        registry.firstRoll(0); // Owns 0, 3, 4, 5
    }

    function _settle(uint256 battlesWon) internal {
        vm.prank(address(engine));
        registry.settleRun(PLAYER, battlesWon);
    }

    function _one(uint256 a) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = a;
    }

    function _two(uint256 a, uint256 b) internal pure returns (uint256[] memory out) {
        out = new uint256[](2);
        (out[0], out[1]) = (a, b);
    }

    function test_finishedRunPaysThroughTheEngine() public {
        // Win one, then lose one: paid at the one-win tier.
        uint256 ko = uint256(uint160(address(new RawDamageMove(int32(HP)))));
        _setMon(0, 0, _stats(HP, 5, 20), 0, ko, 0);
        _setMon(1, 0, _stats(HP, 5, 10), 0, ko, 0);
        _singlesTurn(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 0);
        _singlesTurn(0, targetBits(2), NO_OP_MOVE_INDEX, 0);
        vm.startPrank(PLAYER);
        engine.playSubGame(
            _header(address(registry), BATTLE_MODE_SINGLES, SubGameLib.FLAG_RESET, 1, 1), rosters, patch, stream
        );
        assertEq(registry.globalExp(PLAYER), 0);

        _clear();
        _setMon(1, 0, _stats(HP, 5, 10), 0, ko, 0);
        _singlesTurn(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 0);
        _singlesTurn(NO_OP_MOVE_INDEX, 0, 0, targetBits(0));
        vm.expectEmit(address(registry));
        emit RunRewards.RunSettled(PLAYER, 1, 2, 4);
        engine.playSubGame(_header(address(0), BATTLE_MODE_SINGLES, 0, 1, 1), rosters, patch, stream);
        assertEq(registry.pointsBalance(PLAYER), 2);
        assertEq(registry.globalExp(PLAYER), 4);
    }

    function test_onlyTheEngineSettles() public {
        vm.expectRevert(GachaTeamRegistry.NotEngine.selector);
        registry.settleRun(PLAYER, 5);
    }

    function test_tiersClampAtTheLast() public {
        _settle(0);
        assertEq(registry.pointsBalance(PLAYER), 1);
        assertEq(registry.globalExp(PLAYER), 2);
        _settle(200);
        assertEq(registry.pointsBalance(PLAYER), 7);
        assertEq(registry.globalExp(PLAYER), 14);
    }

    function test_dailyLimit() public {
        _settle(0);
        _settle(0);
        vm.expectEmit(address(registry));
        emit RunRewards.RunSettled(PLAYER, 5, 0, 0);
        _settle(5);
        assertEq(registry.pointsBalance(PLAYER), 2);
        assertEq(registry.globalExp(PLAYER), 4);
        vm.warp(11 days);
        _settle(0);
        assertEq(registry.pointsBalance(PLAYER), 3);
        assertEq(registry.globalExp(PLAYER), 6);
    }

    function test_spendGlobalExp() public {
        _settle(5); // 400
        vm.prank(PLAYER);
        registry.spendGlobalExp(_two(0, 4), _two(300, 60));
        assertEq(registry.getExp(PLAYER, 0), 300);
        assertEq(registry.getExp(PLAYER, 4), 60);
        assertEq(registry.globalExp(PLAYER), 40);
        // Levels bought this way draw facets like any other level-up.
        assertGt(registry.getLevel(PLAYER, 0), 0);
        assertNotEq(registry.facetData(PLAYER, 0) & 0xFFF, 0);
        // The daily count is untouched by spending.
        _settle(0);
        _settle(0);
        assertEq(registry.globalExp(PLAYER), 42);
    }

    function test_spendGlobalExp_reverts() public {
        _settle(5);
        vm.startPrank(PLAYER);
        vm.expectRevert(RunRewards.InsufficientGlobalExp.selector);
        registry.spendGlobalExp(_two(0, 3), _two(300, 101));
        vm.expectRevert(MonOwnership.NotOwner.selector);
        registry.spendGlobalExp(_one(1), _one(1));
        vm.expectRevert(MonExp.LengthMismatch.selector);
        registry.spendGlobalExp(_one(0), _two(1, 1));
        vm.stopPrank();

        address[] memory assigners = new address[](1);
        assigners[0] = address(this);
        registry.setAssigners(assigners, new address[](0));
        registry.assignExp(PLAYER, _one(0), _one(65535));
        vm.prank(PLAYER);
        vm.expectRevert(RunRewards.ExpCapExceeded.selector);
        registry.spendGlobalExp(_one(0), _one(1));
        assertEq(registry.globalExp(PLAYER), 400);
    }

    function test_unconfiguredPaysNothing() public {
        uint8[8] memory noPoints;
        uint16[8] memory noExp;
        registry.setRunRewards(noPoints, noExp, 0);
        _settle(5);
        assertEq(registry.pointsBalance(PLAYER), 0);
        vm.prank(PLAYER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.setRunRewards(points, exp, 255);
    }

    function test_migrationCarriesRunData() public {
        _settle(5);
        GachaTeamRegistry next = new GachaTeamRegistry(4, 4, engine, new MockGachaRNG(), registry);
        vm.prank(PLAYER);
        next.migrate();
        assertEq(next.globalExp(PLAYER), 400);
        assertEq(next.runData(PLAYER), registry.runData(PLAYER));
    }
}
