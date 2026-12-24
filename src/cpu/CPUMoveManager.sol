// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../Constants.sol";
import "../Structs.sol";

import {IEngine} from "../IEngine.sol";
import {MoveStreamLib} from "../lib/MoveStreamLib.sol";

abstract contract CPUMoveManager {
    IEngine internal immutable ENGINE;

    error NotP0();

    /// @dev Approves itself plus the supplied matchmakers (D34) so its battles can also be
    ///      started through external flows (e.g. the SignedMatchmaker's Multi offers).
    constructor(IEngine engine, address[] memory matchmakers) {
        ENGINE = engine;

        address[] memory toApprove = new address[](matchmakers.length + 1);
        toApprove[0] = address(this);
        for (uint256 i; i < matchmakers.length; ++i) {
            toApprove[i + 1] = matchmakers[i];
        }
        engine.updateMatchmakers(toApprove, new address[](0));
    }

    /// @notice One-tx PvE flow: p0 submits the WHOLE game's moves (theirs + the CPU's, computed
    ///         off-chain) plus their own per-turn salt, and the engine executes every turn in one tx —
    ///         collapsing the N per-turn submit txs into one. The player supplies a salt each turn (the
    ///         RNG entropy on their side); the CPU's salt is always 0x0, since a CPU has no move to
    ///         hide. CPU-ONLY by construction — PvP routes through a different move manager
    ///         (commit-reveal) and never reaches here.
    /// @dev `moves` packs 19 bytes per turn: [p0Move 1 | p0Extra 2 | p0Salt 13 (104-bit) | p1Move 1 |
    ///      p1Extra 2]; the CPU's salt is omitted (0). Raw move indices (the engine applies
    ///      MOVE_INDEX_OFFSET). The CPU move is unverified: a lie only makes the CPU play worse against p0,
    ///      and a server can replay the game if rewards depend on it. Committer binding: `msg.sender == p0`.
    function executeGame(bytes32 battleKey, bytes calldata moves) external returns (address winner) {
        BattleContext memory rctx = ENGINE.getBattleContext(battleKey);
        if (msg.sender != rctx.p0) {
            revert NotP0();
        }
        if (rctx.winnerIndex != 2) {
            return address(0);
        }

        uint256 numTurns = moves.length / MoveStreamLib.SINGLES_TURN_BYTES;
        uint256[] memory entries = new uint256[](numTurns);
        for (uint256 i; i < numTurns; ++i) {
            entries[i] = MoveStreamLib.singlesEntry(moves, i);
        }
        (, winner) = ENGINE.executeBatchedTurns(battleKey, entries);
    }

    /// @notice One-tx 2-slot PvE flow: p0 submits the whole game's turns and the engine settles
    ///         them in one tx (executeBatchedSlotTurns). The CPU side's salt is always 0, as on
    ///         the singles batched path.
    /// @dev `moves` packs 25 bytes per turn: [side0 19B = m0 1 | e0 2 | m1 1 | e1 2 | salt 13
    ///      | side1 6B = m0 1 | e0 2 | m1 1 | e1 2] — each slice is the big-endian tail of the
    ///      wire side word, so the stream bytes match the BattleCompleteWithBatchSlotTurns
    ///      replay payload byte-for-byte (minus the winner prefix).
    function executeSlotGame(bytes32 battleKey, bytes calldata moves) external returns (address winner) {
        BattleContext memory rctx = ENGINE.getBattleContext(battleKey);
        if (msg.sender != rctx.p0) {
            revert NotP0();
        }
        if (rctx.winnerIndex != 2) {
            return address(0);
        }

        uint256 numTurns = moves.length / MoveStreamLib.SLOT_TURN_BYTES;
        uint256[] memory entries = new uint256[](numTurns * 2);
        for (uint256 i; i < numTurns; ++i) {
            (entries[i * 2], entries[i * 2 + 1]) = MoveStreamLib.slotEntry(moves, i);
        }
        (, winner) = ENGINE.executeBatchedSlotTurns(battleKey, entries);
    }
}
