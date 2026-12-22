// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice Marker interface for matchmakers. The Engine starts a battle only when its matchmaker is
///         the caller and every seat has approved it (`isMatchmakerFor`). Approval trusts the
///         matchmaker to check each player's consent before calling startBattle.
interface IMatchmaker {}
