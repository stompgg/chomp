// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";

/// @dev A deployed contract; processing/deploy.py reads these from the broadcast file.
struct DeployData {
    string name;
    address contractAddress;
}

/// @dev The contracts mon recipes build on.
struct SharedContracts {
    GachaTeamRegistry registry;
    address typeCalculator;
    address overclock;
    address storm;
    address sleepStatus;
    address panicStatus;
    address frostbiteStatus;
    address burnStatus;
    address zapStatus;
    address blessedStatus;
}
