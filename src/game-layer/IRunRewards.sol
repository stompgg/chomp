// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice Pays a finished run. Called once per run by the Engine, won or lost.
interface IRunRewards {
    function settleRun(address player, uint256 battlesWon) external;
}
