// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStats} from "../../src/Structs.sol";
import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {Cmd} from "../../src/cleanroom/Cmd.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {AuroxKit} from "../../src/cleanroom/kits/AuroxKit.sol";
import {EkinekiKit} from "../../src/cleanroom/kits/EkinekiKit.sol";
import {EmbursaKit} from "../../src/cleanroom/kits/EmbursaKit.sol";
import {GhouliathKit} from "../../src/cleanroom/kits/GhouliathKit.sol";
import {GlobKit} from "../../src/cleanroom/kits/GlobKit.sol";
import {GorillaxKit} from "../../src/cleanroom/kits/GorillaxKit.sol";
import {IblivionKit} from "../../src/cleanroom/kits/IblivionKit.sol";
import {InutiaKit} from "../../src/cleanroom/kits/InutiaKit.sol";
import {KitIds} from "../../src/cleanroom/kits/KitIds.sol";
import {MalalienKit} from "../../src/cleanroom/kits/MalalienKit.sol";
import {MulongKit} from "../../src/cleanroom/kits/MulongKit.sol";
import {NirvammaKit} from "../../src/cleanroom/kits/NirvammaKit.sol";
import {PengymKit} from "../../src/cleanroom/kits/PengymKit.sol";
import {RubikidKit} from "../../src/cleanroom/kits/RubikidKit.sol";
import {SofabbiKit} from "../../src/cleanroom/kits/SofabbiKit.sol";
import {StatusKit} from "../../src/cleanroom/kits/StatusKit.sol";
import {XmonKit} from "../../src/cleanroom/kits/XmonKit.sol";
import {VolthareKit} from "../../src/cleanroom/kits/VolthareKit.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {CleanroomHarness} from "./CleanroomHarness.sol";
import {LegacyReplayBase, ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Both engines over the 27-entry mainnet replay: the legacy stack (LegacyReplayBase) and the
///         clean-room engine with the replay's mechanics ported to records and kits.
interface IKitPublisher {
    function publishKit(uint256 kitId, bytes calldata initcode) external returns (address);
}

abstract contract CleanroomReplayBase is LegacyReplayBase {
    CleanroomCatalog catalog;
    CleanroomHarness cr;
    address cpu;

    // Types / classes (Enums.sol order)
    uint256 constant EARTH = 2;
    uint256 constant FIRE = 4;
    uint256 constant METAL = 5;
    uint256 constant ICE = 6;
    uint256 constant NATURE = 7;
    uint256 constant FAITH = 9;
    uint256 constant AIR = 10;
    uint256 constant CYBER = 12;
    uint256 constant PHYSICAL = 0;
    uint256 constant SPECIAL = 1;
    uint256 constant SELF = 2;
    uint256 constant OTHER = 3;

    function _setUpCleanroom() internal {
        {
            uint256[16] memory pools;
            uint256[16] memory abilities;
            for (uint256 id; id < 16; id++) {
                pools[id] = _poolWord(id);
                abilities[id] = _ability(id);
            }
            catalog = new CleanroomCatalog(pools, abilities);
        }
        cr = new CleanroomHarness(catalog);
        cpu = p1;
        // Kit 0: Sleep, Panic, Zap and Blessed (Burn and Frostbite are kernel built-ins).
        _publishKits(IKitPublisher(address(cr)));
        _setPools();
        catalog.setTeam(p0, 0, _members(ReplayData.p0Ids(), ReplayData.p0Stats()));
        catalog.setTeam(p1, 0, _members(ReplayData.p1Ids(), ReplayData.p1Stats()));
    }

    /// @dev Publishes every ported kit on a clean-room engine (singles or doubles).
    function _publishKits(IKitPublisher t) internal {
        // Kit 0: Sleep, Panic, Zap and Blessed (Burn and Frostbite are kernel built-ins).
        t.publishKit(0, type(StatusKit).creationCode);
        t.publishKit(
            KitIds.EMBURSA, abi.encodePacked(type(EmbursaKit).creationCode, abi.encode(ReplayData.MAINNET_TINDERCLAWS))
        );
        t.publishKit(KitIds.SOFABBI, type(SofabbiKit).creationCode);
        t.publishKit(KitIds.INUTIA, type(InutiaKit).creationCode);
        t.publishKit(KitIds.PENGYM, type(PengymKit).creationCode);
        t.publishKit(KitIds.GORILLAX, type(GorillaxKit).creationCode);
        t.publishKit(KitIds.GHOULIATH, type(GhouliathKit).creationCode);
        t.publishKit(KitIds.MALALIEN, type(MalalienKit).creationCode);
        t.publishKit(KitIds.IBLIVION, type(IblivionKit).creationCode);
        t.publishKit(KitIds.XMON, type(XmonKit).creationCode);
        t.publishKit(KitIds.GLOB, type(GlobKit).creationCode);
        t.publishKit(KitIds.MULONG, type(MulongKit).creationCode);
        t.publishKit(KitIds.RUBIKID, type(RubikidKit).creationCode);
        t.publishKit(KitIds.VOLTHARE, type(VolthareKit).creationCode);
        t.publishKit(KitIds.AUROX, type(AuroxKit).creationCode);
        t.publishKit(KitIds.EKINEKI, type(EkinekiKit).creationCode);
        t.publishKit(KitIds.NIRVAMMA, type(NirvammaKit).creationCode);
    }

    /// @dev Catalog pool word for a species: the generated records of its first four pool positions
    ///      (the legacy engine stores the first four registry moves).
    function _poolWord(uint256 monId) internal pure returns (uint256 w) {
        uint256[] memory r = RosterData.pool(monId);
        for (uint256 i; i < 4 && i < r.length; i++) {
            w |= r[i] << (i << 6);
        }
    }

    /// @dev Species pools now live in the catalog's code table (written at construction).
    function _setPools() internal {}

    /// @dev Ability record derived from the legacy registry word: an inline singleton ability (tag 1)
    ///      becomes a kind-0 self-registering effect with the legacy steps; anything else a kind-1 kit
    ///      call at switch-in.
    function _ability(uint256 monId) internal view returns (uint256) {
        (,, uint256[] memory abilities) = gachaReg.getMonData(monId);
        if (abilities.length == 0) {
            return FrameLib.packRecord(2, 0, 0, 0, 0, 0, 0, 0, 0, 0);
        }
        uint256 id = (RosterData.kitOf(monId) << 6) | (RosterData.pool(monId).length + 1);
        uint256 word = abilities[0];
        if (word >> 248 == 1) {
            uint256 steps = IEffect(address(uint160(word))).getStepsBitmap() & 0x3FF;
            return FrameLib.packRecord(0, id, 0, 0, 0, 0, 0, 0, 0, steps);
        }
        // Rubikid's Alchemize reads its benched teammates' base stamina.
        uint256 params = monId == 15 ? FrameLib.CAP_ALL_STATICS : 0;
        return FrameLib.packRecord(1, id, 0, 0, 0, 0, 0, 0, 0, params);
    }

    function _members(uint256[4] memory ids, MonStats[4] memory st) internal view returns (uint256[4] memory w) {
        for (uint256 i; i < 4; i++) {
            w[i] = _staticS(ids[i], st[i]);
        }
    }

    function _staticS(uint256 monId, MonStats memory s) internal view returns (uint256) {
        return uint256(s.hp) | (uint256(s.attack) << 14) | (uint256(s.defense) << 26) | (uint256(s.specialAttack) << 38)
            | (uint256(s.specialDefense) << 50) | (uint256(s.speed) << 64) | (uint256(s.stamina) << 76)
            | (uint256(uint8(s.type1)) << 80) | (uint256(uint8(s.type2)) << 84) | (monId << 88)
            | (_ability(monId) << 128);
    }

    /// @dev Legacy wire words -> 19-byte raw CPU entries.
    function _rawEntries(uint256[] memory e) internal pure returns (bytes memory out) {
        for (uint256 i; i < e.length; i++) {
            uint256 w = e[i];
            out = abi.encodePacked(out, uint8(w), uint16(w >> 8), uint104(w >> 24), uint8(w >> 128), uint16(w >> 136));
        }
    }

    function _frameSnapshot(uint256[69] memory fr) internal view returns (ReplaySnapshot memory s) {
        uint256 c = fr[FrameLib.W_CORE];
        int256[5][8] memory d = cr.statDeltas(fr);
        for (uint256 l; l < 8; l++) {
            uint256 ln = FrameLib.laneOf(c, l);
            s.hpDelta[l] = FrameLib.hpDeltaOf(ln);
            s.stamina[l] = int256(FrameLib.staminaOf(ln));
            s.ko[l] = FrameLib.isKo(ln);
            s.status[l] = FrameLib.statusOf(ln);
            s.skip[l] = ln & FrameLib.SKIP_BIT != 0;
            s.statDelta[l] = d[l];
        }
        s.actives[0] = FrameLib.activeOf(fr[FrameLib.W_P1], 0);
        s.actives[1] = FrameLib.activeOf(fr[FrameLib.W_P1], 1);
        uint256 w = FrameLib.winnerOf(c);
        s.winner = w == 0 ? 2 : w - 1;
        s.flag = FrameLib.flagOf(c);
        s.turnId = FrameLib.turnIdOf(c);
    }

    function _assertSame(ReplaySnapshot memory a, ReplaySnapshot memory b, uint256 entry, string memory tag)
        internal
        pure
    {
        string memory at = string.concat(tag, " entry ", vm.toString(entry));
        for (uint256 l; l < 8; l++) {
            string memory ln = string.concat(at, " lane ", vm.toString(l));
            // The clean-room lane saturates at 15 signed bits (only overkill on a KO'd mon reaches it).
            int256 hp = a.hpDelta[l] < FrameLib.HP_MIN
                ? FrameLib.HP_MIN
                : (a.hpDelta[l] > FrameLib.HP_MAX ? FrameLib.HP_MAX : a.hpDelta[l]);
            assertEq(b.hpDelta[l], hp, string.concat(ln, " hp"));
            assertEq(b.stamina[l], a.stamina[l], string.concat(ln, " stamina"));
            assertEq(b.ko[l], a.ko[l], string.concat(ln, " ko"));
            assertEq(b.status[l], a.status[l], string.concat(ln, " status"));
            assertEq(b.skip[l], a.skip[l], string.concat(ln, " skip"));
            for (uint256 k; k < 5; k++) {
                assertEq(b.statDelta[l][k], a.statDelta[l][k], string.concat(ln, " stat ", vm.toString(k)));
            }
        }
        assertEq(b.actives[0], a.actives[0], string.concat(at, " active0"));
        assertEq(b.actives[1], a.actives[1], string.concat(at, " active1"));
        assertEq(b.winner, a.winner, string.concat(at, " winner"));
        assertEq(b.flag, a.flag, string.concat(at, " flag"));
        assertEq(b.turnId, a.turnId, string.concat(at, " turnId"));
    }
}
