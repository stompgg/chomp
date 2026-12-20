// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IRunRewards} from "./IRunRewards.sol";
import {MonOwnership} from "./MonOwnership.sol";
import {PlayerProfile} from "./PlayerProfile.sol";
import {Quests} from "./Quests.sol";

/// @notice Pays finished runs (Engine.playSubGame) in points and global exp, and lets players spend
///         global exp on mons they own.
/// @dev A player picks both sides of a run, so the daily limit is what bounds the payout.
abstract contract RunRewards is IRunRewards, MonOwnership, PlayerProfile, Quests {
    error InsufficientGlobalExp();
    error ExpCapExceeded();

    event RunSettled(address indexed player, uint256 battlesWon, uint256 points, uint256 globalExp);
    event GlobalExpSpent(address indexed player, uint256[] monIds, uint256[] amounts);

    uint256 internal constant RUN_TIERS = 8;
    uint256 private constant TIER_BITS = 24; // [points 8 | globalExp 16]
    uint256 private constant RUNS_PER_DAY_SHIFT = RUN_TIERS * TIER_BITS;

    uint256 private constant PAID_DAY_SHIFT = 128;
    uint256 private constant PAID_TODAY_SHIFT = 160;

    /// @notice Reward tiers by battles won (the last tier covers the rest), then paid runs per day.
    uint256 public runRewardConfig;

    /// @notice Per player: [globalExp 128 | last paid day 32 | runs paid that day 32].
    mapping(address player => uint256) public runData;

    /// @dev Reverts unless the caller is the Engine.
    function _assertEngine() internal view virtual;

    /// @dev Adds exp to mons up to their cap and returns the total added.
    function _creditExp(address player, uint256[] calldata monIds_, uint256[] calldata amounts)
        internal
        virtual
        returns (uint256 credited);

    function setRunRewards(uint8[RUN_TIERS] calldata points, uint16[RUN_TIERS] calldata exp, uint8 paidRunsPerDay)
        external
        onlyOwner
    {
        uint256 config = uint256(paidRunsPerDay) << RUNS_PER_DAY_SHIFT;
        for (uint256 i; i < RUN_TIERS; ++i) {
            config |= (uint256(points[i]) | (uint256(exp[i]) << 8)) << (i * TIER_BITS);
        }
        runRewardConfig = config;
    }

    function globalExp(address player) external view returns (uint256) {
        return uint128(runData[player]);
    }

    function settleRun(address player, uint256 battlesWon) external override {
        _assertEngine();
        uint256 config = runRewardConfig;
        uint256 data = runData[player];
        uint256 today = _currentDay();
        uint256 paidToday = uint32(data >> PAID_DAY_SHIFT) == today ? uint32(data >> PAID_TODAY_SHIFT) : 0;

        uint256 points;
        uint256 exp;
        if (paidToday < uint8(config >> RUNS_PER_DAY_SHIFT)) {
            uint256 tier = config >> ((battlesWon < RUN_TIERS ? battlesWon : RUN_TIERS - 1) * TIER_BITS);
            points = uint8(tier);
            exp = uint16(tier >> 8);
            runData[player] =
                (uint256(uint128(data)) + exp) | (today << PAID_DAY_SHIFT) | ((paidToday + 1) << PAID_TODAY_SHIFT);
            _addPoints(player, points);
        }
        emit RunSettled(player, battlesWon, points, exp);
    }

    /// @notice Moves global exp onto mons the caller owns. Reverts rather than lose exp to a mon's cap.
    function spendGlobalExp(uint256[] calldata monIds_, uint256[] calldata amounts) external {
        _validateOwnership(monIds_);
        uint256 total;
        for (uint256 i; i < amounts.length; ++i) {
            total += amounts[i];
        }
        uint256 data = runData[msg.sender];
        if (total > uint128(data)) {
            revert InsufficientGlobalExp();
        }
        runData[msg.sender] = data - total;
        if (_creditExp(msg.sender, monIds_, amounts) != total) {
            revert ExpCapExceeded();
        }
        emit GlobalExpSpent(msg.sender, monIds_, amounts);
    }
}
