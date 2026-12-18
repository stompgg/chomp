// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {RosterLib} from "./RosterLib.sol";
import {TeamDescLib} from "./TeamDescLib.sol";

/// @title CleanroomCatalog
/// @notice Stand-in for the packed registry catalog (ARCHITECTURE.md 7.2 / 13.2), and the roster
///         publisher. A roster version is one contract holding the kit code of every kit its records
///         name (a KitBundle) and its rows (TeamDescLib layout), at a CREATE3 address derived from
///         (this catalog, version): the engines derive it with no storage read, and a battle pins the
///         version it started under, so one cold account serves every kit call and every STATIC
///         decode of a turn. A team is one storage slot: four 32-bit mon descriptors (row, facet, move
///         picks) and the roster version they name rows of.
/// @dev TEST STAND-IN for teams, PRODUCTION roster publisher. Production battles take their teams from
///      GachaTeamRegistry (getPvpMatchDesc / getCpuMatchDesc), which has the version policy this catalog
///      does not: one current roster version for every new battle, teams stored as version-free mon ids
///      (plus the player's facet and move-selection state) and resolved against that version at start,
///      with no ownership checks needed here because the registry validates them when a team is written.
///      This catalog instead pins a roster version per team (and refuses mismatched pairs), which the
///      test suites use to run replay-roster and CSV-roster teams side by side, and it has no ownership
///      checks, so a production engine must not offer catalog starts to untrusted callers (a catalog
///      battle never gets the registry's reward context: CleanroomShellBase.REGISTRY_FLAG).
/// @dev Publishing never replaces a version (the CREATE2 salt is the version), so a battle in flight,
///      or a replay of an old one, always runs the kit code and decodes the rows it started with. A
///      rebalance is a new version with new rows; a kit upgrade is a new version whose bundle holds the
///      new kit code under a new kit id and whose records name that id.
contract CleanroomCatalog {
    uint256 internal constant TEAM_MASK = (uint256(1) << 128) - 1;
    uint256 internal constant VERSION_SHIFT = 128;

    address public immutable owner;
    /// @notice The roster version new teams are written against (players may use only this one).
    uint256 public currentRoster;

    /// @dev Team word: four mon descriptors (mon i at 32i) | roster version 16 @128.
    mapping(address => mapping(uint256 => uint256)) internal teams;

    error NotOwner();
    error NoTeam();
    error BadDescriptor();
    error UnknownRoster();
    error RosterMismatch();
    error RosterDeployFailed();

    constructor() {
        owner = msg.sender;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) {
            revert NotOwner();
        }
        _;
    }

    /// @notice Deploys roster `version` at rosterAddress(version): `kitCode` (the runtime code of the
    ///         version's KitBundle, or empty for a data-only roster) followed by `rows`
    ///         (RosterLib.encode). A version is published once.
    function publishRoster(uint256 version, bytes calldata kitCode, bytes calldata rows)
        external
        onlyOwner
        returns (address roster)
    {
        if (version > TeamDescLib.MAX_VERSION) {
            revert UnknownRoster();
        }
        bytes memory code = RosterLib.initcode(RosterLib.code(kitCode, rows));
        bool ok;
        assembly ("memory-safe") {
            mstore(0x00, 0x67363d3d37363d34f03d5260086018f3)
            let proxy := create2(0, 0x10, 0x10, version)
            ok := and(iszero(iszero(proxy)), call(gas(), proxy, 0, add(code, 0x20), mload(code), 0x00, 0x00))
        }
        roster = rosterAddress(version);
        if (!ok || roster.code.length == 0) {
            revert RosterDeployFailed();
        }
    }

    function setCurrentRoster(uint256 version) external onlyOwner {
        if (rosterAddress(version).code.length == 0) {
            revert UnknownRoster();
        }
        currentRoster = version;
    }

    function rosterAddress(uint256 version) public view returns (address) {
        return TeamDescLib.rosterAddress(address(this), version);
    }

    /// @param version The roster the descriptors name rows of: the current one, or any published one
    ///        when the owner writes.
    /// @param team Four mon descriptors, mon i at bits 32i (TeamDescLib); each must be valid in `version`.
    function setTeam(address player, uint256 teamIndex, uint256 version, uint256 team) external {
        if (msg.sender != owner && (msg.sender != player || version != currentRoster)) {
            revert NotOwner();
        }
        uint256 roster = TeamDescLib.open(rosterAddress(version));
        if (roster == 0) {
            revert UnknownRoster();
        }
        if (team >> 128 != 0) {
            revert BadDescriptor();
        }
        for (uint256 i; i < 4; ++i) {
            if (!TeamDescLib.isValidMon(roster, TeamDescLib.monAt(team, i))) {
                revert BadDescriptor();
            }
        }
        teams[player][teamIndex] = team | (version << VERSION_SHIFT);
    }

    /// @notice A battle's roster version and match descriptor (p0's team low, p1's high). Both teams
    ///         must name the same roster.
    function getMatchDesc(address p0, uint256 p0Team, address p1, uint256 p1Team)
        public
        view
        returns (uint256 version, uint256 desc)
    {
        uint256 a = teams[p0][p0Team];
        uint256 b = teams[p1][p1Team];
        if (a == 0 || b == 0) {
            revert NoTeam();
        }
        version = a >> VERSION_SHIFT;
        if (b >> VERSION_SHIFT != version) {
            revert RosterMismatch();
        }
        desc = (a & TEAM_MASK) | (b << 128);
    }

    /// @notice Both sides' STATIC words for a stateless start: [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4],
    ///         decoded from the match descriptor and its roster.
    function getMatchWords(address p0, uint256 p0Team, address p1, uint256 p1Team)
        external
        view
        returns (uint256[16] memory)
    {
        (uint256 version, uint256 desc) = getMatchDesc(p0, p0Team, p1, p1Team);
        return TeamDescLib.decodeMatch(TeamDescLib.open(rosterAddress(version)), desc);
    }
}
