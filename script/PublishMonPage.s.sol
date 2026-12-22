// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Script} from "forge-std/Script.sol";

import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";

/// @notice Publishes the mon catalog for battles to read. Run after the last mon script, and again after any edit.
contract PublishMonPage is Script {
    function run() external {
        vm.startBroadcast();
        GachaTeamRegistry(vm.envAddress("GACHA_TEAM_REGISTRY")).publishMonPage();
        vm.stopBroadcast();
    }
}
