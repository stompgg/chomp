// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngine} from "../IEngine.sol";
import {IEngineHook} from "../IEngineHook.sol";
import {IRuleset} from "../IRuleset.sol";

import {IPhantomTeamRegistry} from "../game-layer/IPhantomTeamRegistry.sol";
import {ITeamRegistry} from "../game-layer/ITeamRegistry.sol";
import {IMatchmaker} from "../matchmaker/IMatchmaker.sol";
import {IRandomnessOracle} from "../rng/IRandomnessOracle.sol";
import {CPUMoveManager} from "./CPUMoveManager.sol";

import {BATTLE_MODE_DOUBLES, BATTLE_MODE_MULTI, GAME_MONS_PER_TEAM} from "../Constants.sol";
import {Battle, CustomMultiBattleProposal, SeatPhantomConfig} from "../Structs.sol";

/// @notice On-chain CPU host: self-registers as an approved matchmaker, hosts PvE battles, and
///         relays client-computed CPU moves through the engine (see CPUMoveManager).
contract CPU is CPUMoveManager, IMatchmaker {
    error InvalidSetup();
    error SeatNotCpu();

    // Teams and rewards for singles and doubles: it is also their only engine hook.
    ITeamRegistry private immutable TEAM_REGISTRY;

    constructor(IEngine engine, ITeamRegistry registry, address[] memory matchmakers)
        CPUMoveManager(engine, matchmakers)
    {
        TEAM_REGISTRY = registry;
    }

    /// @notice Starts the caller's singles or doubles battle against this CPU, replacing their last one if it is
    ///         unfinished.
    /// @param setup Low bits first: 4 x [monId 8 | facetId 8 | move selection 8] for the CPU's team, then
    ///              [caller's team index 16 | battle mode 8].
    function startBattle(uint256 setup, IRuleset ruleset) external returns (bytes32 battleKey) {
        uint256 battleMode = setup >> 112;
        if (battleMode > BATTLE_MODE_DOUBLES) {
            revert InvalidSetup();
        }
        uint256[] memory monIds = new uint256[](GAME_MONS_PER_TEAM);
        uint8[] memory facetIds = new uint8[](GAME_MONS_PER_TEAM);
        uint8[] memory moveSelections = new uint8[](GAME_MONS_PER_TEAM);
        for (uint256 i; i < GAME_MONS_PER_TEAM; ++i) {
            uint256 lane = setup >> (24 * i);
            monIds[i] = uint8(lane);
            facetIds[i] = uint8(lane >> 8);
            moveSelections[i] = uint8(lane >> 16);
        }
        IPhantomTeamRegistry(address(TEAM_REGISTRY)).setOpponentTeamFor(msg.sender, monIds, facetIds, moveSelections);

        (battleKey,) = ENGINE.computeBattleKey(msg.sender, address(this));
        IEngineHook[] memory hooks = new IEngineHook[](1);
        hooks[0] = IEngineHook(address(TEAM_REGISTRY));
        ENGINE.startBattleWithMode(
            Battle({
                p0: msg.sender,
                p0TeamIndex: uint16(setup >> 96),
                p1: address(this),
                p1TeamIndex: uint16(uint160(msg.sender)), // the caller's phantom slot
                p2: address(0),
                p2TeamIndex: 0,
                p3: address(0),
                p3TeamIndex: 0,
                teamRegistry: TEAM_REGISTRY,
                rngOracle: IRandomnessOracle(address(0)),
                ruleset: ruleset,
                engineHooks: hooks,
                moveManager: address(this),
                matchmaker: this
            }),
            uint8(battleMode)
        );
    }

    /// @notice 4-seat start: writes each CPU seat's phantom config for
    /// p0 (own seat via the relay entry, other whitelisted seats via the peer entry) and
    /// starts the Multi battle, all in one tx. Caller-bound: msg.sender must be p0 and every
    /// other seat must be a CPU — non-consenting humans can't be seated here; mixed-human
    /// parties go through the SignedMatchmaker's signed Multi offers.
    function startCustomMultiBattle(CustomMultiBattleProposal calldata p) external returns (bytes32 battleKey) {
        if (msg.sender != p.p0) {
            revert NotP0();
        }
        _assertCpuSeat(p.teamRegistry, p.p1);
        _assertCpuSeat(p.teamRegistry, p.p2);
        _assertCpuSeat(p.teamRegistry, p.p3);

        uint96 phantomKey = uint96(uint16(uint160(p.p0)));
        uint96 p1TeamIndex = _configureSeat(p.teamRegistry, p.p0, p.p1, p.seatConfigs[0], p.p1TeamIndex, phantomKey);
        uint96 p2TeamIndex = _configureSeat(p.teamRegistry, p.p0, p.p2, p.seatConfigs[1], p.p2TeamIndex, phantomKey);
        uint96 p3TeamIndex = _configureSeat(p.teamRegistry, p.p0, p.p3, p.seatConfigs[2], p.p3TeamIndex, phantomKey);

        (battleKey,) = ENGINE.computePartyKey(p.p0, p.p1, p.p2, p.p3);
        ENGINE.startBattleWithMode(
            Battle({
                p0: p.p0,
                p0TeamIndex: p.p0TeamIndex,
                p1: p.p1,
                p1TeamIndex: p1TeamIndex,
                p2: p.p2,
                p2TeamIndex: p2TeamIndex,
                p3: p.p3,
                p3TeamIndex: p3TeamIndex,
                teamRegistry: p.teamRegistry,
                rngOracle: p.rngOracle,
                ruleset: p.ruleset,
                engineHooks: p.engineHooks,
                moveManager: p.moveManager,
                matchmaker: p.matchmaker
            }),
            BATTLE_MODE_MULTI
        );
    }

    /// @dev Only this host or a registry-whitelisted CPU may fill a non-caller seat.
    function _assertCpuSeat(ITeamRegistry registry, address seat) private view {
        if (seat != address(this) && !registry.isWhitelistedOpponent(seat)) {
            revert SeatNotCpu();
        }
    }

    /// @dev Human seats pass through untouched. CPU (whitelisted) seats get their phantom
    ///      config written for `user` — skipped when monIndices is empty — and their team
    ///      index forced to the user's phantom key (so callers can't point a CPU seat at
    ///      another user's slot).
    function _configureSeat(
        ITeamRegistry registry,
        address user,
        address seat,
        SeatPhantomConfig calldata cfg,
        uint96 suppliedTeamIndex,
        uint96 phantomKey
    ) private returns (uint96) {
        if (!registry.isWhitelistedOpponent(seat)) {
            return suppliedTeamIndex;
        }
        if (cfg.monIndices.length != 0) {
            if (seat == address(this)) {
                IPhantomTeamRegistry(address(registry))
                    .setOpponentTeamFor(user, cfg.monIndices, cfg.facetIds, cfg.moveSelections);
            } else {
                IPhantomTeamRegistry(address(registry))
                    .setOpponentTeamForPeer(user, seat, cfg.monIndices, cfg.facetIds, cfg.moveSelections);
            }
        }
        return phantomKey;
    }
}
