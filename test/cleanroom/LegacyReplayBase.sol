// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";
import {Test} from "forge-std/Test.sol";

import {AuroxDeploy} from "../../script/mons/SetupAurox.s.sol";
import {EkinekiDeploy} from "../../script/mons/SetupEkineki.s.sol";
import {EmbursaDeploy} from "../../script/mons/SetupEmbursa.s.sol";
import {GhouliathDeploy} from "../../script/mons/SetupGhouliath.s.sol";
import {GlobDeploy} from "../../script/mons/SetupGlob.s.sol";
import {GorillaxDeploy} from "../../script/mons/SetupGorillax.s.sol";
import {IblivionDeploy} from "../../script/mons/SetupIblivion.s.sol";
import {InutiaDeploy} from "../../script/mons/SetupInutia.s.sol";
import {MalalienDeploy} from "../../script/mons/SetupMalalien.s.sol";
import {MulongDeploy} from "../../script/mons/SetupMulong.s.sol";
import {NirvammaDeploy} from "../../script/mons/SetupNirvamma.s.sol";
import {PengymDeploy} from "../../script/mons/SetupPengym.s.sol";
import {RubikidDeploy} from "../../script/mons/SetupRubikid.s.sol";
import {SofabbiDeploy} from "../../script/mons/SetupSofabbi.s.sol";
import {VolthareDeploy} from "../../script/mons/SetupVolthare.s.sol";
import {XmonDeploy} from "../../script/mons/SetupXmon.s.sol";
import {Engine} from "../../src/Engine.sol";
import {IEngine} from "../../src/IEngine.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {SignedCommitManager} from "../../src/commit-manager/SignedCommitManager.sol";
import {Overclock} from "../../src/effects/battlefield/Overclock.sol";
import {Storm} from "../../src/effects/battlefield/Storm.sol";
import {BlessedStatus} from "../../src/effects/status/BlessedStatus.sol";
import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {PanicStatus} from "../../src/effects/status/PanicStatus.sol";
import {SleepStatus} from "../../src/effects/status/SleepStatus.sol";
import {ZapStatus} from "../../src/effects/status/ZapStatus.sol";
import {GachaTeamRegistry} from "../../src/game-layer/GachaTeamRegistry.sol";
import {SignedMatchmaker} from "../../src/matchmaker/SignedMatchmaker.sol";
import {IGachaRNG} from "../../src/rng/IGachaRNG.sol";
import {TypeCalculator} from "../../src/types/TypeCalculator.sol";
import {defaultBattle, signOffer} from "../abstract/SlotWire.sol";
import {TestTeamRegistry} from "../mocks/TestTeamRegistry.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Battle state the milestone-1 equivalence criterion compares after every entry.
struct ReplaySnapshot {
    int256[8] hpDelta; // lane = side * 4 + mon; 0 when untouched
    int256[8] stamina; // current stamina (base + delta)
    bool[8] ko;
    uint256[8] status; // exclusive status class nibble
    bool[8] skip;
    int256[5][8] statDelta; // atk, def, spAtk, spDef, speed (diagnostic, not a criterion)
    uint256[2] actives;
    uint256 flag;
    uint256 winner; // 0/1, 2 = none
    uint256 turnId;
}

/// @notice Deploys the production legacy stack exactly as MainnetReplayGasTest does and exposes the
///         replay one entry at a time, so the clean-room kernel can be compared after every entry.
abstract contract LegacyReplayBase is
    Test,
    GhouliathDeploy,
    InutiaDeploy,
    MalalienDeploy,
    IblivionDeploy,
    GorillaxDeploy,
    SofabbiDeploy,
    PengymDeploy,
    EmbursaDeploy,
    VolthareDeploy,
    AuroxDeploy,
    XmonDeploy,
    EkinekiDeploy,
    NirvammaDeploy,
    GlobDeploy,
    MulongDeploy,
    RubikidDeploy
{
    uint256 constant P0_PK = 0xA11CE;
    uint256 constant P1_PK = 0xB0B;
    address p0;
    address p1;

    Engine legacy;
    SignedCommitManager legacyMgr;
    SignedMatchmaker legacyMaker;
    GachaTeamRegistry gachaReg;
    TestTeamRegistry legacyRegistry;

    function _setUpLegacy() internal {
        p0 = vm.addr(P0_PK);
        p1 = vm.addr(P1_PK);
        legacy = new Engine(4, 4);
        TypeCalculator tc = new TypeCalculator();
        gachaReg =
            new GachaTeamRegistry(4, 4, IEngine(address(legacy)), IGachaRNG(address(0)), GachaTeamRegistry(address(0)));
        vm.setEnv("TYPE_CALCULATOR", vm.toString(address(tc)));
        vm.setEnv("OVERCLOCK", vm.toString(address(new Overclock())));
        vm.setEnv("STORM", vm.toString(address(new Storm())));
        vm.setEnv("SLEEP_STATUS", vm.toString(address(new SleepStatus())));
        vm.setEnv("PANIC_STATUS", vm.toString(address(new PanicStatus())));
        vm.setEnv("FROSTBITE_STATUS", vm.toString(address(new FrostbiteStatus())));
        vm.setEnv("BURN_STATUS", vm.toString(address(new BurnStatus())));
        vm.setEnv("ZAP_STATUS", vm.toString(address(new ZapStatus())));
        vm.setEnv("BLESSED_STATUS", vm.toString(address(new BlessedStatus())));
        vm.setEnv("GACHA_TEAM_REGISTRY", vm.toString(address(gachaReg)));
        deployGhouliath(gachaReg);
        deployInutia(gachaReg);
        deployMalalien(gachaReg);
        deployIblivion(gachaReg);
        deployGorillax(gachaReg);
        deploySofabbi(gachaReg);
        deployPengym(gachaReg);
        deployEmbursa(gachaReg);
        deployVolthare(gachaReg);
        deployAurox(gachaReg);
        deployXmon(gachaReg);
        deployEkineki(gachaReg);
        deployNirvamma(gachaReg);
        deployGlob(gachaReg);
        deployMulong(gachaReg);
        deployRubikid(gachaReg);
        (,, uint256[] memory embursaAbilities) = gachaReg.getMonData(ReplayData.EMBURSA_ID);
        vm.etch(ReplayData.MAINNET_TINDERCLAWS, address(uint160(embursaAbilities[0])).code);
        legacyMgr = new SignedCommitManager(IEngine(address(legacy)));
        legacyMaker = new SignedMatchmaker(legacy);
        legacyRegistry = new TestTeamRegistry();
        legacyRegistry.setTeam(p0, _legacyTeam(ReplayData.p0Ids(), ReplayData.p0Stats()));
        legacyRegistry.setTeam(p1, _legacyTeam(ReplayData.p1Ids(), ReplayData.p1Stats()));
    }

    function _legacyTeam(uint256[4] memory ids, MonStats[4] memory stats) internal view returns (Mon[] memory team) {
        team = new Mon[](4);
        for (uint256 i; i < 4; i++) {
            (, uint256[] memory moves, uint256[] memory abilities) = gachaReg.getMonData(ids[i]);
            team[i] = Mon({stats: stats[i], ability: _replayAbility(ids[i], abilities), moves: moves});
        }
    }

    /// @dev A species' legacy ability word (0 if none). Embursa's points at the replay's Tinderclaws
    ///      address (the same code is etched there in setup): the Embursa kit's rng domain.
    function _replayAbility(uint256 monId, uint256[] memory abilities) internal pure returns (uint256 ability) {
        ability = abilities.length > 0 ? abilities[0] : 0;
        if (monId == ReplayData.EMBURSA_ID) {
            ability = ((ability >> 160) << 160) | uint256(uint160(ReplayData.MAINNET_TINDERCLAWS));
        }
    }

    /// @dev Both players approve `maker` as a matchmaker on the legacy Engine.
    function _approveMatchmaker(address maker) internal {
        address[] memory makers = new address[](1);
        makers[0] = maker;
        vm.prank(p0);
        legacy.updateMatchmakers(makers, new address[](0));
        vm.prank(p1);
        legacy.updateMatchmakers(makers, new address[](0));
    }

    /// @dev Calldata of a p0-signed SignedMatchmaker.startGame for p0 vs p1 on the legacy Engine (team 0
    ///      each, inline stamina regen), submitted by p1.
    function _legacyStartCd(address moveManager, IEngineHook[] memory hooks, uint8 mode)
        internal
        view
        returns (bytes memory)
    {
        (, bytes32 pairHash) = legacy.computeBattleKey(p0, p1);
        Battle memory battle = defaultBattle(p0, p1, legacyRegistry, moveManager, legacyMaker);
        battle.ruleset = IRuleset(INLINE_STAMINA_REGEN_RULESET);
        battle.engineHooks = hooks;
        BattleOffer memory offer =
            BattleOffer({battle: battle, pairHashNonce: legacy.pairHashNonces(pairHash), battleMode: mode});
        bytes[4] memory seatSigs;
        seatSigs[0] = signOffer(legacyMaker, P0_PK, offer, 0);
        return abi.encodeCall(legacyMaker.startGame, (offer, 0, seatSigs));
    }

    /// @dev Starts the replay's singles battle (legacy SignedCommitManager as move manager).
    function _legacyStart() internal returns (bytes32 key) {
        _approveMatchmaker(address(legacyMaker));
        (key,) = legacy.computeBattleKey(p0, p1);
        bytes memory cd = _legacyStartCd(address(legacyMgr), new IEngineHook[](0), BATTLE_MODE_SINGLES);
        vm.prank(p1);
        _callOrBubble(address(legacyMaker), cd);
    }

    /// @dev A call that re-raises the callee's revert data.
    function _callOrBubble(address to, bytes memory cd) internal returns (bytes memory ret) {
        bool ok;
        (ok, ret) = to.call(cd);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function _legacyStep(bytes32 key, uint256 entry) internal {
        uint256[] memory one = new uint256[](1);
        one[0] = entry;
        vm.prank(address(legacyMgr));
        legacy.executeBatchedTurns(key, one);
        legacy.resetCallContext();
    }

    function _legacySnapshot(bytes32 key) internal view returns (ReplaySnapshot memory s) {
        MonStats[4][2] memory stats = [ReplayData.p0Stats(), ReplayData.p1Stats()];
        for (uint256 side; side < 2; side++) {
            MonState[] memory states = legacy.getMonStatesForSide(key, side);
            for (uint256 m; m < 4; m++) {
                uint256 lane = side * 4 + m;
                MonState memory st = states[m];
                s.hpDelta[lane] = _d(st.hpDelta);
                s.stamina[lane] = int256(uint256(stats[side][m].stamina)) + _d(st.staminaDelta);
                s.ko[lane] = st.isKnockedOut;
                s.skip[lane] = st.shouldSkipTurn;
                s.status[lane] = legacy.getMonStatusClass(key, side, m);
                s.statDelta[lane][0] = _d(st.attackDelta);
                s.statDelta[lane][1] = _d(st.defenceDelta);
                s.statDelta[lane][2] = _d(st.specialAttackDelta);
                s.statDelta[lane][3] = _d(st.specialDefenceDelta);
                s.statDelta[lane][4] = _d(st.speedDelta);
            }
        }
        BattleContext memory ctx = legacy.getBattleContext(key);
        s.actives[0] = ctx.p0ActiveMonIndex;
        s.actives[1] = ctx.p1ActiveMonIndex;
        s.flag = ctx.playerSwitchForTurnFlag;
        s.winner = ctx.winnerIndex;
        s.turnId = ctx.turnId;
    }

    /// @dev The part of `_legacySnapshot` the random-game generators read (KO, actives, flag, winner, turn
    ///      id) in three views instead of eleven.
    function _legacyPickState(bytes32 key) internal view returns (ReplaySnapshot memory s) {
        for (uint256 side; side < 2; side++) {
            uint256 ko = legacy.getKOBitmap(key, side);
            for (uint256 m; m < 4; m++) {
                s.ko[side * 4 + m] = (ko >> m) & 1 != 0;
            }
        }
        BattleContext memory ctx = legacy.getBattleContext(key);
        s.actives[0] = ctx.p0ActiveMonIndex;
        s.actives[1] = ctx.p1ActiveMonIndex;
        s.flag = ctx.playerSwitchForTurnFlag;
        s.winner = ctx.winnerIndex;
        s.turnId = ctx.turnId;
    }

    function _d(int32 v) private pure returns (int256) {
        return v == CLEARED_MON_STATE_SENTINEL ? int256(0) : int256(v);
    }
}
