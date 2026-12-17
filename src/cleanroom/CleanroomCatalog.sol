// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @title CleanroomCatalog
/// @notice Milestone-1 stand-in for the packed registry catalog (ARCHITECTURE.md 7.2 / 13.2): one
///         packed STATIC_S word per team member (stats after facets, types, ability record, mon id)
///         and one pool word per species holding the four selected move records. A battle start
///         reads a team header, four member words per side and one pool word per distinct species.
contract CleanroomCatalog {
    address public immutable owner;

    struct Team {
        uint256 header; // member count 4 | move-selection bitmaps (unused by the prototype)
        uint256[4] members; // STATIC_S words
    }

    mapping(address => mapping(uint256 => Team)) internal teams;
    mapping(uint256 => uint256) public pool; // mon id => STATIC_M (four 64-bit move records)

    error NotOwner();

    constructor() {
        owner = msg.sender;
    }

    function setPool(uint256 monId, uint256 movesWord) external {
        if (msg.sender != owner) {
            revert NotOwner();
        }
        pool[monId] = movesWord;
    }

    function setTeam(address player, uint256 teamIndex, uint256[4] calldata members) external {
        if (msg.sender != owner && msg.sender != player) {
            revert NotOwner();
        }
        Team storage t = teams[player][teamIndex];
        t.header = 4;
        for (uint256 i; i < 4; ++i) {
            t.members[i] = members[i];
        }
    }

    /// @notice Both sides' STATIC words for a battle start: [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4].
    function getMatchWords(address p0, uint256 p0Team, address p1, uint256 p1Team)
        external
        view
        returns (uint256[16] memory w)
    {
        _fill(w, 0, teams[p0][p0Team]);
        _fill(w, 8, teams[p1][p1Team]);
    }

    function _fill(uint256[16] memory w, uint256 base, Team storage t) private view {
        if (t.header == 0) {
            revert NotOwner();
        }
        for (uint256 i; i < 4; ++i) {
            uint256 s = t.members[i];
            w[base + i] = s;
            w[base + 4 + i] = pool[(s >> 88) & 0xFF];
        }
    }
}
