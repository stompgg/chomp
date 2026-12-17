// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Type} from "../../src/Enums.sol";
import {MonStats} from "../../src/Structs.sol";

/// @notice The 27-entry mainnet singles replay (MegaETH tx 0x5c5daa0e...): rosters, facet-adjusted
///         stats and the verbatim wire entries. Same data as MainnetReplayGasTest, shared by the
///         clean-room milestone-1 harness, with one change: p0's Inutia has HP 351 (today's species
///         base; mainnet's roster had 371), so every mon is its species plus a facet and the clean
///         room's compact team descriptors express the team (CleanroomReplayBase._replayTeam). Both
///         engines get the same stats; the replay still ends on entry 27 with p1 winning.
library ReplayData {
    uint256 internal constant EMBURSA_ID = 7;
    address internal constant MAINNET_TINDERCLAWS = 0x5856b784dF1C4B70f03260aa405D856761d2feD3;

    function p0Ids() internal pure returns (uint256[4] memory) {
        return [uint256(1), 5, 7, 6]; // Inutia, Sofabbi, Embursa, Pengym
    }

    function p1Ids() internal pure returns (uint256[4] memory) {
        return [uint256(5), 7, 4, 7]; // Sofabbi, Embursa, Gorillax, Embursa
    }

    function _mk(uint32 hp, uint32 stam, uint32 spe, uint32 atk, uint32 def, uint32 spa, uint32 spd, Type t1, Type t2)
        private
        pure
        returns (MonStats memory)
    {
        return MonStats({
            hp: hp,
            stamina: stam,
            speed: spe,
            attack: atk,
            defense: def,
            specialAttack: spa,
            specialDefense: spd,
            type1: t1,
            type2: t2
        });
    }

    function p0Stats() internal pure returns (MonStats[4] memory s) {
        s[0] = _mk(351, 5, 218, 179, 189, 183, 192, Type(9), Type(14));
        s[1] = _mk(333, 5, 167, 180, 211, 120, 282, Type(7), Type(14));
        s[2] = _mk(420, 5, 106, 141, 231, 190, 169, Type(4), Type(14));
        s[3] = _mk(371, 5, 156, 191, 191, 210, 172, Type(6), Type(14));
    }

    function p1Stats() internal pure returns (MonStats[4] memory s) {
        s[0] = _mk(333, 5, 167, 189, 201, 126, 269, Type(7), Type(14));
        s[1] = _mk(420, 5, 106, 148, 220, 199, 161, Type(4), Type(14));
        s[2] = _mk(407, 5, 123, 317, 175, 117, 176, Type(2), Type(14));
        s[3] = _mk(420, 5, 106, 148, 220, 199, 161, Type(4), Type(14));
    }

    /// @dev Wire words: p0Move 8 | p0Extra 16 | p0Salt 104 | p1Move 8 | p1Extra 16 | p1Salt 104.
    function entries() internal pure returns (uint256[] memory e) {
        e = new uint256[](27);
        e[0] = 0x17def5ffbebed718e42ad8d5437b700007d;
        e[1] = 0x17cc1b6f203a7394f49cc2cbe26000002;
        e[2] = 0x1491cabc6f3f9f098a351da75a6000303;
        e[3] = 0x2d351b8789b948ba4d526e455d0000001;
        e[4] = 0x28ea2c7b0d748d1437c53a9d7cb00007e;
        e[5] = 0x17e454fd4f7ab2d549f0ee2ab9000027d;
        e[6] = 0x27dd5e77a28073a9e5ee44929aab3000001;
        e[7] = 0x173a3d8262dc65be7dbf730c590000001;
        e[8] = 0x1643e54852af9503f2e8077ebf700007e;
        e[9] = 0x7ef094b6975e53293948e1203cc700037d;
        e[10] = 0x31feeeddb68b4b17088085a1080000002;
        e[11] = 0x339b37ca50816ee03f076911342000001;
        e[12] = 0x3e201cd1cb941d52bc67fec615d00007e;
        e[13] = 0x17d2888d001183e07bcc3f0a8e8e800017d;
        e[14] = 0x37d0000000000000000000000000000007e;
        e[15] = 0x1977f57d82dc43af2a2448c2f91000002;
        e[16] = 0x1a18f414979e79dece646b3ed36000101;
        e[17] = 0x2c444b8009fc7e49a768d6a26eb000003;
        e[18] = 0x2ff3f0d7e0548d4c90746470428000003;
        e[19] = 0x1a90ef652a7be14013561d2f88f00007e;
        e[20] = 0x7e1c013c0ff1e95c94cef042b98a00007d;
        e[21] = 0x22d9ec4faf7e71b4cbe49adbe55000002;
        e[22] = 0x2a2c344c9bc853f445b3c8df0cc00007e;
        e[23] = 0x7d0000000000000000000000000000007e;
        e[24] = 0xe0eb713b94ee96ba68b8c238c3000001;
        e[25] = 0x7e474f7f0d702737a8ad3337d43000037d;
        e[26] = 0x53d475e14cb30342bbd9209f1f000002;
    }
}
