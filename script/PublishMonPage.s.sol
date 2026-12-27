// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DeployedContracts} from "./DeployedContracts.sol";

/// @notice Republishes the live mon catalog after an edit. A full deploy (Deploy.s.sol) publishes its own.
contract PublishMonPage is DeployedContracts {
    function run() external {
        vm.startBroadcast();
        recordedContracts().registry.publishMonPage();
        vm.stopBroadcast();
    }
}
