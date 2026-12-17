// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {TeamDescLib} from "./TeamDescLib.sol";

/// @title CleanroomCatalog
/// @notice Stand-in for the packed registry catalog (ARCHITECTURE.md 7.2 / 13.2). A team is one
///         storage slot: four 32-bit mon descriptors (species, facet, move picks; TeamDescLib). Species
///         data (base stats, pool and ability records) is static and lives in code
///         (RosterData.species), so a battle start reads two team slots and no table contract.
contract CleanroomCatalog {
    uint256 internal constant TEAM_MASK = (uint256(1) << 128) - 1;

    address public immutable owner;

    mapping(address => mapping(uint256 => uint256)) internal teams;

    error NotOwner();
    error NoTeam();
    error BadDescriptor();

    constructor() {
        owner = msg.sender;
    }

    /// @param team Four mon descriptors, mon i at bits 32i (TeamDescLib); each must be valid.
    function setTeam(address player, uint256 teamIndex, uint256 team) external {
        if (msg.sender != owner && msg.sender != player) {
            revert NotOwner();
        }
        if (team >> 128 != 0) {
            revert BadDescriptor();
        }
        for (uint256 i; i < 4; ++i) {
            if (!TeamDescLib.isValidMon(TeamDescLib.monAt(team, i))) {
                revert BadDescriptor();
            }
        }
        teams[player][teamIndex] = team;
    }

    /// @notice A battle's match descriptor: p0's team in the low 128 bits, p1's in the high.
    function getMatchDesc(address p0, uint256 p0Team, address p1, uint256 p1Team) public view returns (uint256) {
        uint256 a = teams[p0][p0Team];
        uint256 b = teams[p1][p1Team];
        if (a == 0 || b == 0) {
            revert NoTeam();
        }
        return a | (b << 128);
    }

    /// @notice Both sides' STATIC words for a stateless start: [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4],
    ///         decoded from the match descriptor.
    function getMatchWords(address p0, uint256 p0Team, address p1, uint256 p1Team)
        external
        view
        returns (uint256[16] memory)
    {
        return TeamDescLib.decodeMatch(getMatchDesc(p0, p0Team, p1, p1Team));
    }
}
