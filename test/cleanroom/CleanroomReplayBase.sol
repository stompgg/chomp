// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {INLINE_STAMINA_REGEN_RULESET, NO_OP_MOVE_INDEX, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {Battle, MonStats} from "../../src/Structs.sol";
import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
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
import {VolthareKit} from "../../src/cleanroom/kits/VolthareKit.sol";
import {XmonKit} from "../../src/cleanroom/kits/XmonKit.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {defaultBattle} from "../abstract/SlotWire.sol";
import {CleanroomHarness} from "./CleanroomHarness.sol";
import {LegacyReplayBase, ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

interface IKitPublisher {
    function publishKit(uint256 kitId, bytes calldata initcode) external returns (address);
}

/// @notice Both engines over the 27-entry mainnet replay: the legacy stack (LegacyReplayBase) and the
///         clean-room engine with the replay's mechanics ported to records and kits.
abstract contract CleanroomReplayBase is LegacyReplayBase {
    CleanroomCatalog catalog;
    CleanroomHarness cr;
    address cpu;

    function _setUpCleanroom() internal {
        catalog = new CleanroomCatalog();
        cr = new CleanroomHarness(catalog);
        cpu = p1;
        _publishKits(IKitPublisher(address(cr)));
        catalog.setTeam(p0, 0, _replayTeam(ReplayData.p0Ids(), ReplayData.p0Stats()));
        catalog.setTeam(p1, 0, _replayTeam(ReplayData.p1Ids(), ReplayData.p1Stats()));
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

    /// @dev The replay's team as descriptors: each mon is its species with the facet that reproduces its
    ///      (facet-adjusted) replay stats from the species table, and the default loadout (the first four
    ///      pool moves, as the legacy team stores them). Reverts if no facet does, so the legacy side's
    ///      ReplayData stats are exactly what the clean room decodes.
    function _replayTeam(uint256[4] memory ids, MonStats[4] memory st) internal pure returns (uint256 team) {
        for (uint256 i; i < 4; i++) {
            uint256 want = _staticS(ids[i], st[i]);
            uint256 facet = 13;
            for (uint256 f; f <= 12; f++) {
                if (TeamDescLib.decodeS(TeamDescLib.packMon(ids[i], f, 0)) == want) {
                    facet = f;
                    break;
                }
            }
            require(facet != 13, "replay mon not expressible as species + facet");
            team |= TeamDescLib.packMon(ids[i], facet, TeamDescLib.DEFAULT_PICKS) << (i << 5);
        }
    }

    /// @dev A mon's STATIC_S word: base stats, stamina, types, mon id and ability record.
    function _staticS(uint256 monId, MonStats memory s) internal pure returns (uint256) {
        return uint256(s.hp) | (uint256(s.attack) << 14) | (uint256(s.defense) << 26) | (uint256(s.specialAttack) << 38)
            | (uint256(s.specialDefense) << 50) | (uint256(s.speed) << 64) | (uint256(s.stamina) << 76)
            | (uint256(uint8(s.type1)) << 80) | (uint256(uint8(s.type2)) << 84) | (monId << 88)
            | (RosterData.ability(monId) << 128);
    }

    function _rand(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    /// @dev A (p0 | p1) singles wire entry: each half is move 8 | extra 16 | salt 104, salts from `r`.
    function _entry(uint256 m0, uint256 m1, uint256 r) internal pure returns (uint256) {
        return m0 | (uint256(uint104(r >> 40)) << 24) | (m1 << 128) | (uint256(uint104(r >> 144)) << 152);
    }

    /// @dev One singles side's random move (move 8 | extra 8) for the coming turn, from the current
    ///      legacy state: a switch below `switchPct`% (or when forced), a rest below `restPct`%, else a
    ///      move slot with a small payload (party index or mode).
    function _pick(
        uint256 r,
        ReplaySnapshot memory st,
        uint256 side,
        bool mustSwitch,
        uint256 switchPct,
        uint256 restPct
    ) internal pure returns (uint256) {
        uint256 roll = r % 100;
        if (mustSwitch || roll < switchPct) {
            // A random live, non-active mon (an invalid target is a no-op on both engines).
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && (t != st.actives[side] || st.turnId == 0)) {
                    target = t;
                    break;
                }
            }
            return SWITCH_MOVE_INDEX | (target << 8);
        }
        if (roll < restPct) {
            return NO_OP_MOVE_INDEX;
        }
        return ((r >> 16) % 4) | (((r >> 24) % 4) << 8);
    }

    /// @dev A doubles Battle on the legacy Engine with this contract as matchmaker and move manager.
    function _doublesBattle() internal view returns (Battle memory b) {
        b = defaultBattle(p0, p1, legacyRegistry, address(this), IMatchmaker(address(this)));
        b.ruleset = IRuleset(INLINE_STAMINA_REGEN_RULESET);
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
