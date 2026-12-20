// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

contract ForceSwitchMove is MockMove {
    struct Args {
        Type TYPE;
        uint32 STAMINA_COST;
        uint32 PRIORITY;
    }

    constructor(Args memory args)
        MockMove(args.TYPE, MoveClass.Physical, args.STAMINA_COST, args.PRIORITY)
    {}

    function move(
        IEngine engine,
        bytes32,
        uint256,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        // Pack: bit 0 = playerIndex (0 or 1), bits 1..15 = monToSwitchIndex
        uint256 playerIndex = uint256(extraData) & 0x1;
        uint256 monToSwitchIndex = uint256(extraData) >> 1;

        // Use the new switchActiveMon function
        engine.switchActiveMon(playerIndex, monToSwitchIndex);
    }
}
