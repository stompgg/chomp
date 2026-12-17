// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @title CleanroomCatalog
/// @notice Stand-in for the packed registry catalog (ARCHITECTURE.md 7.2 / 13.2). Species data (the
///         pool word of four move records and the ability record) is static, so it lives in code: a
///         data contract written once at construction and read with EXTCODECOPY. A team is two storage
///         slots: four 128-bit member words (stats after facets, types, mon id), two per slot. A battle
///         start reads four team slots and one code table instead of sixteen storage words.
contract CleanroomCatalog {
    address public immutable owner;
    /// @notice Data contract: 0x00 then, per species id 0..15, [pool word | ability record word].
    address public immutable species;

    mapping(address => mapping(uint256 => uint256[2])) internal teams;

    error NotOwner();
    error NoTeam();
    error TableDeployFailed();

    /// @param pools Per species id, the pool word (four 64-bit move records).
    /// @param abilities Per species id, the 64-bit ability record.
    constructor(uint256[16] memory pools, uint256[16] memory abilities) {
        owner = msg.sender;
        bytes memory table = new bytes(1024);
        for (uint256 i; i < 16; ++i) {
            uint256 p = pools[i];
            uint256 a = abilities[i];
            assembly ("memory-safe") {
                mstore(add(table, add(0x20, shl(6, i))), p)
                mstore(add(table, add(0x40, shl(6, i))), a)
            }
        }
        // Init code returning [0x00 | table] as runtime code (the leading STOP makes it uncallable).
        bytes memory init = abi.encodePacked(
            hex"61", uint16(table.length + 1), hex"80600c6000396000f3", hex"00", table
        );
        address t;
        assembly ("memory-safe") {
            t := create(0, add(init, 0x20), mload(init))
        }
        if (t == address(0)) {
            revert TableDeployFailed();
        }
        species = t;
    }

    /// @param members Four STATIC_S words; only their low 128 bits are kept (the ability record comes
    ///        from the species table).
    function setTeam(address player, uint256 teamIndex, uint256[4] calldata members) external {
        if (msg.sender != owner && msg.sender != player) {
            revert NotOwner();
        }
        uint256 lo = (1 << 128) - 1;
        teams[player][teamIndex] =
            [(members[0] & lo) | (members[1] << 128), (members[2] & lo) | (members[3] << 128)];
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

    function _fill(uint256[16] memory w, uint256 base, uint256[2] storage t) private view {
        uint256 a = t[0];
        uint256 b = t[1];
        if (a == 0) {
            revert NoTeam();
        }
        address table = species;
        uint256[4] memory s = [a & ((1 << 128) - 1), a >> 128, b & ((1 << 128) - 1), b >> 128];
        for (uint256 i; i < 4; ++i) {
            uint256 m = s[i];
            uint256 id = (m >> 88) & 0xF;
            uint256 poolWord;
            uint256 ability;
            assembly ("memory-safe") {
                extcodecopy(table, 0x00, add(1, shl(6, id)), 0x40)
                poolWord := mload(0x00)
                ability := mload(0x20)
            }
            w[base + i] = m | (ability << 128);
            w[base + 4 + i] = poolWord;
        }
    }
}
