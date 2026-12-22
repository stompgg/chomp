// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IRunRewards} from "./IRunRewards.sol";
import {MonOwnership} from "./MonOwnership.sol";
import {PlayerProfile} from "./PlayerProfile.sol";

/// @notice Pays finished runs (Engine.playSubGame) in points and global exp, and lets players spend
///         global exp on mons they own.
/// @dev A player picks both sides of a run and payouts have no limit, so rewards are farmable by design.
abstract contract RunRewards is IRunRewards, MonOwnership, PlayerProfile {
    error InsufficientGlobalExp();
    error ExpCapExceeded();

    event RunSettled(address indexed player, uint256 battlesWon, uint256 points, uint256 globalExp);
    event GlobalExpSpent(address indexed player, uint256[] monIds, uint256[] amounts);

    uint256 internal constant RUN_TIERS = 8;
    uint256 private constant TIER_BITS = 24; // [points 8 | globalExp 16]

    /// @notice Reward tiers by battles won (the last tier covers the rest).
    uint256 public runRewardConfig;

    /// @notice Unspent exp, for any mon the player owns.
    mapping(address player => uint256) public globalExp;

    /// @dev Reverts unless the caller is the Engine.
    function _assertEngine() internal view virtual;

    /// @dev Adds exp to mons up to their cap and returns the total added.
    function _creditExp(address player, uint256[] calldata monIds_, uint256[] calldata amounts)
        internal
        virtual
        returns (uint256 credited);

    function setRunRewards(uint8[RUN_TIERS] calldata points, uint16[RUN_TIERS] calldata exp) external onlyOwner {
        uint256 config;
        for (uint256 i; i < RUN_TIERS; ++i) {
            config |= (uint256(points[i]) | (uint256(exp[i]) << 8)) << (i * TIER_BITS);
        }
        runRewardConfig = config;
    }

    function settleRun(address player, uint256 battlesWon) external override {
        _assertEngine();
        uint256 tier = runRewardConfig >> ((battlesWon < RUN_TIERS ? battlesWon : RUN_TIERS - 1) * TIER_BITS);
        uint256 points = uint8(tier);
        uint256 exp = uint16(tier >> 8);
        globalExp[player] += exp;
        _addPoints(player, points);
        emit RunSettled(player, battlesWon, points, exp);
    }

    /// @notice Moves global exp onto mons the caller owns. Reverts rather than lose exp to a mon's cap.
    function spendGlobalExp(uint256[] calldata monIds_, uint256[] calldata amounts) external {
        _validateOwnership(monIds_);
        uint256 total;
        for (uint256 i; i < amounts.length; ++i) {
            total += amounts[i];
        }
        uint256 balance = globalExp[msg.sender];
        if (total > balance) {
            revert InsufficientGlobalExp();
        }
        globalExp[msg.sender] = balance - total;
        if (_creditExp(msg.sender, monIds_, amounts) != total) {
            revert ExpCapExceeded();
        }
        emit GlobalExpSpent(msg.sender, monIds_, amounts);
    }
}
