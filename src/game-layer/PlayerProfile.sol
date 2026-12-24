// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Ownable} from "../lib/Ownable.sol";
import {IGachaPointsAssigner} from "./IGachaPointsAssigner.sol";

/// @notice Single-slot packed per-player profile + owner-managed assigner allowlist.
///
/// `playerData[address]` bit layout:
///   bit 255         : bonusAwarded (first-game-ever bonus has been awarded)
///   bit 254         : isWhitelistedAsOpponent (CPU flag)
///   bit 253         : (reserved; formerly isHardCpu)
///   bits 250-252    : streakDay (1..STREAK_FLAT_BONUS_MAX; 0 = no streak yet)
///   bits 224-249    : (reserved)
///   bits 192-223    : lastQuestCompletedDay (uint32 calendar day)
///   bits 160-191    : lastSeenTimestamp (uint32 seconds — last battle of ANY kind;
///                     drives the streak grace/reset so sub-24h plays still count as activity)
///   bits 128-159    : lastFirstGameTimestamp (uint32 seconds — last streak-bonus game;
///                     gates the rolling 24h cooldown)
///   bits 48-127     : variant attempt (see Variants)
///   bits 0-47       : pointsBalance (uint48)
abstract contract PlayerProfile is IGachaPointsAssigner, Ownable {
    error NotAssigner();
    error PointsOverflow();
    error InsufficientPoints();

    uint256 internal constant BONUS_AWARDED_BIT = 1 << 255;
    uint256 internal constant IS_CPU_BIT = 1 << 254;
    // bit 253 reserved (formerly IS_HARD_CPU_BIT)
    uint256 internal constant STREAK_DAY_SHIFT = 250;
    uint256 internal constant STREAK_DAY_MASK = 0x7;
    uint256 internal constant LAST_FIRST_GAME_TS_SHIFT = 128;
    uint256 internal constant LAST_SEEN_TS_SHIFT = 160;
    uint256 internal constant LAST_QUEST_DAY_SHIFT = 192;
    uint256 internal constant FIRST_GAME_OF_DAY_COOLDOWN = 1 days;
    uint256 internal constant POINTS_MASK = (1 << 48) - 1;
    uint256 internal constant VARIANT_ATTEMPT_SHIFT = 48;
    uint256 internal constant VARIANT_ATTEMPT_MASK = ((1 << 80) - 1) << VARIANT_ATTEMPT_SHIFT;

    mapping(address => uint256) public playerData;

    /// @notice One bool grants both IGachaPointsAssigner and IExpAssigner authority.
    mapping(address => bool) public isAssigner;

    /// @notice Non-CPU relayers (e.g. the signed matchmaker) allowed to write a host's phantom
    /// CPU-seat team config via setOpponentTeamForPeer, so a start entrypoint can bundle it.
    mapping(address => bool) public isPhantomRelayer;

    // ----- Owner-managed flags / allowlist -----

    function setWhitelistedOpponents(address[] memory toAllow, address[] memory toDisallow) external onlyOwner {
        _flipPlayerDataBitBulk(toAllow, toDisallow, IS_CPU_BIT);
    }

    function setAssigners(address[] memory toAdd, address[] memory toRemove) external onlyOwner {
        for (uint256 i; i < toAdd.length;) {
            isAssigner[toAdd[i]] = true;
            unchecked {
                ++i;
            }
        }
        for (uint256 i; i < toRemove.length;) {
            isAssigner[toRemove[i]] = false;
            unchecked {
                ++i;
            }
        }
    }

    function setPhantomRelayers(address[] memory relayers, bool flag) external onlyOwner {
        for (uint256 i; i < relayers.length;) {
            isPhantomRelayer[relayers[i]] = flag;
            unchecked {
                ++i;
            }
        }
    }

    function _flipPlayerDataBitBulk(address[] memory on, address[] memory off, uint256 bit) internal {
        for (uint256 i; i < on.length;) {
            playerData[on[i]] |= bit;
            unchecked {
                ++i;
            }
        }
        for (uint256 i; i < off.length;) {
            playerData[off[i]] &= ~bit;
            unchecked {
                ++i;
            }
        }
    }

    // ----- View accessors -----

    function pointsBalance(address player) public view returns (uint256) {
        return playerData[player] & POINTS_MASK;
    }

    function isWhitelistedOpponent(address addr) public view virtual returns (bool) {
        return playerData[addr] & IS_CPU_BIT != 0;
    }

    // ----- IGachaPointsAssigner -----

    function assignPoints(address player, uint256 amount) external override {
        if (!isAssigner[msg.sender]) {
            revert NotAssigner();
        }
        _addPoints(player, amount);
    }

    function _addPoints(address player, uint256 amount) internal {
        uint256 data = playerData[player];
        uint256 newPoints = (data & POINTS_MASK) + amount;
        if (newPoints > POINTS_MASK) {
            revert PointsOverflow();
        }
        playerData[player] = (data & ~POINTS_MASK) | newPoints;
    }

    function _spendPoints(address player, uint256 amount) internal {
        playerData[player] = _debit(playerData[player], amount);
    }

    /// @dev Takes points out of a loaded `playerData` word.
    function _debit(uint256 data, uint256 amount) private pure returns (uint256) {
        if (data & POINTS_MASK < amount) {
            revert InsufficientPoints();
        }
        return data - amount;
    }

    /// @dev Writes the variant attempt field and takes `cost` points in one store.
    function _writeVariantAttempt(address player, uint80 attempt, uint256 cost) internal {
        uint256 data = _debit(playerData[player], cost);
        playerData[player] = (data & ~VARIANT_ATTEMPT_MASK) | (uint256(attempt) << VARIANT_ATTEMPT_SHIFT);
    }
}
