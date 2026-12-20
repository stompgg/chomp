// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {IEngine} from "../../IEngine.sol";

/// @notice Per-side "has fed" record shared by Feed The Machine, Thorns and Shrapnel and Foul Countenance.
library SlodditeLib {
    function fedKey(uint256 side) internal pure returns (uint64) {
        return uint64(uint256(keccak256(abi.encode("SLODDITE_FED", side))));
    }

    /// @dev Stores mon index + 1 so zero means "this side has never fed".
    function recordFed(IEngine engine, uint256 side, uint256 monIndex) internal {
        engine.setGlobalKV(fedKey(side), uint192(monIndex + 1));
    }

    function lastFed(IEngine engine, bytes32 battleKey, uint256 side)
        internal
        view
        returns (bool fed, uint256 monIndex)
    {
        uint256 v = engine.getGlobalKV(battleKey, fedKey(side));
        if (v == 0) {
            return (false, 0);
        }
        return (true, v - 1);
    }
}
