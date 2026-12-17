// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStats} from "../../src/Structs.sol";
import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {Cmd} from "../../src/cleanroom/Cmd.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {EmbursaKit} from "../../src/cleanroom/kits/EmbursaKit.sol";
import {GorillaxKit} from "../../src/cleanroom/kits/GorillaxKit.sol";
import {InutiaKit} from "../../src/cleanroom/kits/InutiaKit.sol";
import {KitIds} from "../../src/cleanroom/kits/KitIds.sol";
import {PengymKit} from "../../src/cleanroom/kits/PengymKit.sol";
import {SofabbiKit} from "../../src/cleanroom/kits/SofabbiKit.sol";
import {CleanroomHarness} from "./CleanroomHarness.sol";
import {LegacyReplayBase, ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Both engines over the 27-entry mainnet replay: the legacy stack (LegacyReplayBase) and the
///         clean-room engine with the replay's mechanics ported to records and kits.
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
        catalog = new CleanroomCatalog();
        cr = new CleanroomHarness(catalog);
        cpu = p1;
        cr.publishKit(
            KitIds.EMBURSA, abi.encodePacked(type(EmbursaKit).creationCode, abi.encode(ReplayData.MAINNET_TINDERCLAWS))
        );
        cr.publishKit(KitIds.SOFABBI, type(SofabbiKit).creationCode);
        cr.publishKit(KitIds.INUTIA, type(InutiaKit).creationCode);
        cr.publishKit(KitIds.PENGYM, type(PengymKit).creationCode);
        cr.publishKit(KitIds.GORILLAX, type(GorillaxKit).creationCode);
        _setPools();
        catalog.setTeam(p0, 0, _members(ReplayData.p0Ids(), ReplayData.p0Stats()));
        catalog.setTeam(p1, 0, _members(ReplayData.p1Ids(), ReplayData.p1Stats()));
    }

    function _mv(
        uint256 kind,
        uint256 id,
        uint256 power,
        uint256 stamina,
        uint256 t,
        uint256 cls,
        uint256 pri,
        uint256 eff
    ) internal pure returns (uint256) {
        return FrameLib.packRecord(kind, id, power, stamina, t, cls, pri, 100, eff, 0);
    }

    /// @dev The generator's output for the five species in the replay (moves.csv / the deployed
    ///      words): kind 0 in-lane attacks, kind 1 kit mechanics, priority 7 = dynamic.
    function _setPools() internal {
        // Inutia (1)
        catalog.setPool(
            1,
            _pack4(
                _mv(1, KitIds.CHAIN_EXPANSION, 0, 1, FAITH, OTHER, 3, 0),
                _mv(1, KitIds.INITIALIZE, 0, 2, FAITH, SELF, 3, 0),
                _mv(0, 0, 80, 2, FAITH, PHYSICAL, 3, 0),
                _mv(1, KitIds.HIT_AND_DIP, 60, 2, FAITH, SPECIAL, 3, 100)
            )
        );
        // Sofabbi (5); Guest Feature reads party STATIC words (capability bit).
        catalog.setPool(
            5,
            _pack4(
                _mv(1, KitIds.GACHACHACHA, 0, 3, CYBER, PHYSICAL, 3, 0),
                FrameLib.packRecord(
                    1, KitIds.GUEST_FEATURE, 75, 3, CYBER, PHYSICAL, 3, 100, 0, FrameLib.CAP_ALL_STATICS
                ),
                _mv(0, 0, 120, 4, NATURE, PHYSICAL, 3, 0),
                _mv(1, KitIds.SNACK_BREAK, 0, 1, NATURE, SELF, 3, 0)
            )
        );
        // Embursa (7)
        catalog.setPool(
            7,
            _pack4(
                _mv(1, KitIds.HONEY_BRIBE, 0, 2, NATURE, SELF, 7, 0),
                _mv(1, KitIds.SET_ABLAZE, 90, 3, FIRE, SPECIAL, 7, 30),
                _mv(1, KitIds.HEAT_BEACON, 0, 0, FIRE, SELF, 7, 0),
                _mv(1, KitIds.Q5, 150, 2, FIRE, SPECIAL, 7, 0)
            )
        );
        // Pengym (6): Chill Out is an in-lane status move carrying the Frostbite built-in.
        catalog.setPool(
            6,
            _pack4(
                _mv(0, Cmd.FROSTBITE, 0, 0, ICE, OTHER, 3, 100),
                _mv(1, KitIds.DEADLIFT, 0, 2, METAL, SELF, 3, 0),
                _mv(1, KitIds.DEEP_FREEZE, 90, 3, ICE, PHYSICAL, 3, 0),
                _mv(1, KitIds.PISTOL_SQUAT, 80, 2, METAL, PHYSICAL, 2, 0)
            )
        );
        // Gorillax (4)
        catalog.setPool(
            4,
            _pack4(
                _mv(1, KitIds.ROCK_PULL, 0, 3, EARTH, PHYSICAL, 7, 0),
                _mv(0, 0, 95, 3, EARTH, PHYSICAL, 3, 0),
                _mv(0, 0, 70, 2, AIR, PHYSICAL, 3, 0),
                _mv(0, 0, 40, 1, EARTH, PHYSICAL, 3, 0)
            )
        );
    }

    function _pack4(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (uint256) {
        return a | (b << 64) | (c << 128) | (d << 192);
    }

    function _ability(uint256 monId) internal pure returns (uint256) {
        if (monId == 1) {
            return _mv(1, KitIds.INTERWEAVING, 0, 0, 0, 0, 0, 0);
        }
        uint256 id;
        uint256 steps;
        if (monId == 5) {
            (id, steps) = (KitIds.CARROT_HARVEST, 1 << Cmd.STEP_ROUND_END);
        } else if (monId == 7) {
            (id, steps) = (KitIds.TINDERCLAWS, (1 << Cmd.STEP_AFTER_MOVE) | (1 << Cmd.STEP_ROUND_END));
        } else if (monId == 6) {
            (id, steps) = (KitIds.POST_WORKOUT, 1 << Cmd.STEP_SWITCH_OUT);
        } else if (monId == 4) {
            (id, steps) = (KitIds.ANGERY, (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_AFTER_DAMAGE));
        }
        // Kind 0 ability: self-registering mon-local effect, steps in params.
        return FrameLib.packRecord(0, id, 0, 0, 0, 0, 0, 0, 0, steps);
    }

    function _members(uint256[4] memory ids, MonStats[4] memory st) internal pure returns (uint256[4] memory w) {
        for (uint256 i; i < 4; i++) {
            MonStats memory s = st[i];
            w[i] = uint256(s.hp) | (uint256(s.attack) << 14) | (uint256(s.defense) << 26)
                | (uint256(s.specialAttack) << 38) | (uint256(s.specialDefense) << 50) | (uint256(s.speed) << 64)
                | (uint256(s.stamina) << 76) | (uint256(uint8(s.type1)) << 80) | (uint256(uint8(s.type2)) << 84)
                | (ids[i] << 88) | (_ability(ids[i]) << 128);
        }
    }

    /// @dev Legacy wire words -> 19-byte raw CPU entries.
    function _rawEntries(uint256[] memory e) internal pure returns (bytes memory out) {
        for (uint256 i; i < e.length; i++) {
            uint256 w = e[i];
            out = abi.encodePacked(out, uint8(w), uint16(w >> 8), uint104(w >> 24), uint8(w >> 128), uint16(w >> 136));
        }
    }

    function _frameSnapshot(uint256[50] memory fr) internal view returns (ReplaySnapshot memory s) {
        uint256 c = fr[FrameLib.W_CORE];
        int256[5][8] memory d = cr.statDeltas(fr);
        for (uint256 l; l < 8; l++) {
            uint256 ln = FrameLib.laneOf(c, l);
            s.hpDelta[l] = -int256(FrameLib.hpLost(ln));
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
            assertEq(b.hpDelta[l], a.hpDelta[l], string.concat(ln, " hp"));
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
