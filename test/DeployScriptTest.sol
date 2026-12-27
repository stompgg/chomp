// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {DeployData} from "../script/DeployData.sol";
import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";
import {StandardAttack} from "../src/moves/StandardAttack.sol";

contract DeployScriptTest is Test {
    /// @dev One run deploys everything, registers every mon and publishes the page.
    function test_deploysTheWholeGame() public {
        DeployData[] memory deployed = new Deploy().run();

        GachaTeamRegistry registry = GachaTeamRegistry(_find(deployed, "GACHA TEAM REGISTRY"));
        uint256 rows = vm.split(vm.trim(vm.readFile("drool/mons.csv")), "\n").length;
        assertEq(registry.getMonCount(), rows - 1, "every row of mons.csv");
        assertNotEq(registry.monPage(), address(0), "page published");

        // The broadcaster can still tune a move after a deploy.
        StandardAttack move = StandardAttack(_find(deployed, "Bull Rush"));
        vm.prank(registry.owner());
        move.changeVar(0, 7);
        assertEq(move.basePower(0), 7);
    }

    function _find(DeployData[] memory deployed, string memory name) internal pure returns (address found) {
        for (uint256 i; i < deployed.length; i++) {
            if (keccak256(bytes(deployed[i].name)) == keccak256(bytes(name))) return deployed[i].contractAddress;
        }
        revert(string.concat(name, " not deployed"));
    }
}
