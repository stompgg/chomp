// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Script} from "forge-std/Script.sol";

import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";
import {SharedContracts} from "./DeployData.sol";

/// @notice Addresses from deployments.json for the connected chain.
abstract contract DeployedContracts is Script {
    /// @dev Zero on a chain deployments.json doesn't cover, such as a local one.
    function recordedRegistry() internal view returns (GachaTeamRegistry) {
        if (bytes(_network()).length == 0) return GachaTeamRegistry(address(0));
        return GachaTeamRegistry(_recorded("GACHA_TEAM_REGISTRY"));
    }

    function recordedContracts() internal view returns (SharedContracts memory shared) {
        shared.registry = GachaTeamRegistry(_recorded("GACHA_TEAM_REGISTRY"));
        shared.typeCalculator = _recorded("TYPE_CALCULATOR");
        shared.overclock = _recorded("OVERCLOCK");
        shared.storm = _recorded("STORM");
        shared.sleepStatus = _recorded("SLEEP_STATUS");
        shared.panicStatus = _recorded("PANIC_STATUS");
        shared.frostbiteStatus = _recorded("FROSTBITE_STATUS");
        shared.burnStatus = _recorded("BURN_STATUS");
        shared.zapStatus = _recorded("ZAP_STATUS");
        shared.blessedStatus = _recorded("BLESSED_STATUS");
    }

    function _recorded(string memory key) private view returns (address) {
        string memory network = _network();
        require(bytes(network).length != 0, "no deployments.json record for this chain");
        return vm.parseJsonAddress(vm.readFile("deployments.json"), string.concat(".", network, ".", key));
    }

    function _network() private view returns (string memory) {
        if (block.chainid == 4326) return "MAINNET";
        if (block.chainid == 6343) return "TESTNET";
        return "";
    }
}
