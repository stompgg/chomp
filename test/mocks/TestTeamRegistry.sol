// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Structs.sol";

import {ITeamRegistry} from "../../src/game-layer/ITeamRegistry.sol";
import {MonPageLib} from "../../src/lib/MonPageLib.sol";

contract TestTeamRegistry is ITeamRegistry {
    // Legacy: single team per player (for backwards compatibility)
    mapping(address => Mon[]) public teams;
    mapping(address => uint256) internal rosters;
    // New: multiple teams per player indexed by teamIndex
    mapping(address => mapping(uint256 => Mon[])) public indexedTeams;
    mapping(address => mapping(uint256 => bool)) public hasIndexedTeam;
    uint256[] indices;

    mapping(address => bool) public isWhitelistedOpponent;

    function setWhitelistedOpponent(address addr, bool flag) public {
        isWhitelistedOpponent[addr] = flag;
    }

    // IPhantomTeamRegistry stubs recording (user, opponent) so bundled-start tests can assert
    // which phantom slots the CPU host wrote.
    struct PhantomWrite {
        address user;
        address opponent;
        uint256[] monIndices;
    }

    PhantomWrite[] public phantomWrites;

    function phantomWriteCount() external view returns (uint256) {
        return phantomWrites.length;
    }

    function phantomWriteAt(uint256 i)
        external
        view
        returns (address user, address opponent, uint256[] memory monIndices)
    {
        PhantomWrite storage w = phantomWrites[i];
        return (w.user, w.opponent, w.monIndices);
    }

    function setOpponentTeamFor(address user, uint256[] memory monIndices, uint8[] memory, uint8[] memory) external {
        phantomWrites.push(PhantomWrite({user: user, opponent: msg.sender, monIndices: monIndices}));
    }

    function setOpponentTeamForPeer(
        address user,
        address opponent,
        uint256[] memory monIndices,
        uint8[] memory,
        uint8[] memory
    ) external {
        phantomWrites.push(PhantomWrite({user: user, opponent: opponent, monIndices: monIndices}));
    }

    function setTeam(address player, Mon[] memory team) public {
        teams[player] = team;
    }

    function setTeamAt(address player, uint256 teamIndex, Mon[] memory team) public {
        delete indexedTeams[player][teamIndex];
        for (uint256 i = 0; i < team.length; i++) {
            indexedTeams[player][teamIndex].push(team[i]);
        }
        hasIndexedTeam[player][teamIndex] = true;
    }

    function getTeam(address player, uint256 teamIndex) external view returns (Mon[] memory) {
        if (hasIndexedTeam[player][teamIndex]) {
            return indexedTeams[player][teamIndex];
        }
        return teams[player];
    }

    address internal page;

    /// @dev Serves both players' current teams from a mon page, as production battles are.
    function publishPage(address p0, address p1) external {
        Mon[][2] memory both = [teams[p0], teams[p1]];
        uint256[] memory rows = new uint256[]((both[0].length + both[1].length) * MonPageLib.ROW_WORDS);
        uint256 id;
        for (uint256 side; side < 2; ++side) {
            uint256 roster;
            for (uint256 i; i < both[side].length; ++i) {
                uint256 lanes = 0xFFFF;
                rows[id * MonPageLib.ROW_WORDS + MonPageLib.ABILITY] = both[side][i].ability;
                for (uint256 j; j < both[side][i].moves.length && j < 4; ++j) {
                    rows[id * MonPageLib.ROW_WORDS + MonPageLib.FIRST_LANE + j] = both[side][i].moves[j];
                    lanes ^= (0xF ^ j) << (4 * j);
                }
                roster |= (id++ | (lanes << 12)) << (32 * i);
            }
            rosters[side == 0 ? p0 : p1] = roster;
        }
        page = MonPageLib.deploy(rows);
    }

    /// @dev Sets the roster word getTeams reports for a player.
    function setRoster(address player, uint256 roster) external {
        rosters[player] = roster;
    }

    function getTeams(address p0, uint256 p0TeamIndex, address p1, uint256 p1TeamIndex)
        external
        view
        returns (Mon[] memory, Mon[] memory, uint256, uint256, address)
    {
        Mon[] memory team0 = hasIndexedTeam[p0][p0TeamIndex] ? indexedTeams[p0][p0TeamIndex] : teams[p0];
        Mon[] memory team1 = hasIndexedTeam[p1][p1TeamIndex] ? indexedTeams[p1][p1TeamIndex] : teams[p1];
        return (team0, team1, rosters[p0], rosters[p1], page);
    }

    function getTeamCount(address player) external view returns (uint256) {
        return teams[player].length;
    }

    function setIndices(uint256[] memory _indices) public {
        indices = _indices;
    }

    function getMonRegistryIndicesForTeam(address, uint256) external view returns (uint256[] memory) {
        return indices;
    }

    // ---- Mutation stubs (mock is set up directly via setTeamAt/setIndices in tests) ----

    function createTeam(uint256[] memory) external pure returns (uint256) {
        return 0;
    }

    function deleteTeam(uint256) external pure {}

    function updateTeam(uint256, uint256[] memory, uint256[] memory) external pure {}

    function getOrderedLiveTeams(address) external pure returns (uint256[] memory) {
        return new uint256[](0);
    }

    function getPlayerTeams(address) external pure returns (uint256[] memory slots, uint256[][] memory teamMonIds) {
        slots = new uint256[](0);
        teamMonIds = new uint256[][](0);
    }

    // Tests skip mon validation by having validateMonBatch always return true.
    function validateMonBatch(Mon[] calldata, uint256[] calldata) external pure returns (bool) {
        return true;
    }

    function validateMon(Mon memory, uint256) external pure returns (bool) {
        return true;
    }

    function getMonData(uint256) external pure returns (MonStats memory, uint256[] memory, uint256[] memory) {
        return (
            MonStats({
                hp: 0,
                stamina: 0,
                speed: 0,
                attack: 0,
                defense: 0,
                specialAttack: 0,
                specialDefense: 0,
                type1: Type.None,
                type2: Type.None,
                critBonus: 0
            }),
            new uint256[](0),
            new uint256[](0)
        );
    }

    function getMonDataBatch(uint256[] calldata)
        external
        pure
        returns (MonStats[] memory, uint256[][] memory, uint256[][] memory)
    {
        return (new MonStats[](0), new uint256[][](0), new uint256[][](0));
    }

    function getMonStats(uint256) external pure returns (MonStats memory) {
        return MonStats({
            hp: 0,
            stamina: 0,
            speed: 0,
            attack: 0,
            defense: 0,
            specialAttack: 0,
            specialDefense: 0,
            type1: Type.None,
            type2: Type.None,
            critBonus: 0
        });
    }

    function getMonMetadata(uint256, bytes32) external pure returns (bytes32) {
        return bytes32(0);
    }

    function getMonCount() external pure returns (uint256) {
        return 0;
    }

    function getMonIds(uint256, uint256) external pure returns (uint256[] memory) {
        return new uint256[](0);
    }

    function isValidMove(uint256, uint256) external pure returns (bool) {
        return true;
    }

    function isValidAbility(uint256, uint256) external pure returns (bool) {
        return true;
    }

    // ---- exp / level stubs (zero-state, lets non-registry-aware tests run) ----

    function getExp(address, uint256) external pure returns (uint256) {
        return 0;
    }

    function getLevel(address, uint256) external pure returns (uint256) {
        return 0;
    }

    function levelForExp(uint256) external pure returns (uint256) {
        return 0;
    }

    function getExpAndLevelsForMons(address, uint256[] calldata ids)
        external
        pure
        returns (uint256[] memory exp, uint256[] memory levels)
    {
        exp = new uint256[](ids.length);
        levels = new uint256[](ids.length);
    }

    function getExpAndLevelsForTeam(address, uint256)
        external
        view
        returns (uint256[] memory ids, uint256[] memory exp, uint256[] memory levels)
    {
        ids = indices;
        exp = new uint256[](indices.length);
        levels = new uint256[](indices.length);
    }

    function getExpAndLevelsForTeams(address, uint256, address, uint256)
        external
        view
        returns (
            uint256[] memory p0MonIds,
            uint256[] memory p0Exp,
            uint256[] memory p0Levels,
            uint256[] memory p1MonIds,
            uint256[] memory p1Exp,
            uint256[] memory p1Levels
        )
    {
        p0MonIds = indices;
        p1MonIds = indices;
        p0Exp = new uint256[](indices.length);
        p0Levels = new uint256[](indices.length);
        p1Exp = new uint256[](indices.length);
        p1Levels = new uint256[](indices.length);
    }

    /// @dev CPU hosts register their registry as an engine hook.
    function getStepsBitmap() external pure returns (uint16) {
        return 0;
    }

    // ---- facet stubs ----

    function assignFacets(uint256[] calldata, uint8[] calldata) external pure {}

    function getFacetData(address, uint256) external pure returns (uint16, uint8) {
        return (0, 0);
    }

    function getFacetDeltaForMon(address, uint256) external pure returns (StatDelta memory) {
        return StatDelta({hp: 0, atk: 0, spAtk: 0, def: 0, spDef: 0, speed: 0});
    }

    // ---- move-loadout stubs ----

    function assignMoves(uint256[] calldata, uint8[] calldata) external pure {}

    function getMoveSelection(address, uint256) external pure returns (uint8) {
        return 0;
    }

    function getUnlockedMoves(address, uint256) external pure returns (uint8) {
        return 0;
    }

    function getMovePool(uint256) external pure returns (uint256[] memory moves, uint8[] memory unlockLevels) {
        moves = new uint256[](0);
        unlockLevels = new uint8[](0);
    }
}
