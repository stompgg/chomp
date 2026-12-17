// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";

import {SignedCommitLib} from "../../src/commit-manager/SignedCommitLib.sol";
import {SignedCommitHelper} from "./SignedCommitHelper.sol";

/// @notice Test helpers for the batched per-turn-submission flow (SINGLE-SIG model).
/// @dev The committer is `msg.sender` (no committer signature), so callers must `vm.prank` the
///      committer before `submitTurnMoves`. `_committerFor` gives the committer for a turnId.
abstract contract BatchHelper is SignedCommitHelper {
    /// @notice The committer for a turn (parity: even → p0, odd → p1).
    function _committerFor(uint64 turnId, address p0, address p1) internal pure returns (address) {
        return turnId % 2 == 0 ? p0 : p1;
    }

    /// @notice Build a single-sig `TurnSubmission` (committer preimage + revealer sig) for the external
    ///         SignedCommitManager domain.
    function _buildTurnSubmission(
        address signedCommitManagerAddr,
        bytes32 battleKey,
        uint64 turnId,
        uint8 p0MoveIndex,
        uint16 p0ExtraData,
        uint104 p0Salt,
        uint8 p1MoveIndex,
        uint16 p1ExtraData,
        uint104 p1Salt,
        uint256 p0Pk,
        uint256 p1Pk
    ) internal view returns (uint256 packedMoves, bytes32 r, bytes32 vs) {
        return _buildTurnSubmissionImpl(
            signedCommitManagerAddr,
            false,
            battleKey,
            turnId,
            p0MoveIndex,
            p0ExtraData,
            p0Salt,
            p1MoveIndex,
            p1ExtraData,
            p1Salt,
            p0Pk,
            p1Pk
        );
    }

    /// @notice Build a dual-signed SLOT turn submission for the Engine's built-in domain:
    ///         committer/revealer picked from the side wire words by turnId parity, signed
    ///         with the revealer's key.
    function _buildSlotTurnSubmissionForEngine(
        address engineAddr,
        bytes32 battleKey,
        uint64 turnId,
        uint256 side0Word,
        uint256 side1Word,
        uint256 p0Pk,
        uint256 p1Pk
    ) internal view returns (uint256 committerPacked, uint256 revealerPacked, bytes32 r, bytes32 vs) {
        uint256 rPk;
        if (turnId % 2 == 0) {
            committerPacked = side0Word;
            revealerPacked = side1Word;
            rPk = p1Pk;
        } else {
            committerPacked = side1Word;
            revealerPacked = side0Word;
            rPk = p0Pk;
        }
        bytes memory sig = _signDualSlotRevealForEngine(
            engineAddr, rPk, battleKey, turnId, keccak256(abi.encodePacked(committerPacked)), revealerPacked
        );
        (r, vs) = _compactSig(sig);
    }

    function _buildTurnSubmissionForEngine(
        address engineAddr,
        bytes32 battleKey,
        uint64 turnId,
        uint8 p0MoveIndex,
        uint16 p0ExtraData,
        uint104 p0Salt,
        uint8 p1MoveIndex,
        uint16 p1ExtraData,
        uint104 p1Salt,
        uint256 p0Pk,
        uint256 p1Pk
    ) internal view returns (uint256 packedMoves, bytes32 r, bytes32 vs) {
        return _buildTurnSubmissionImpl(
            engineAddr,
            true,
            battleKey,
            turnId,
            p0MoveIndex,
            p0ExtraData,
            p0Salt,
            p1MoveIndex,
            p1ExtraData,
            p1Salt,
            p0Pk,
            p1Pk
        );
    }

    function _buildTurnSubmissionImpl(
        address verifyingContract,
        bool useEngineDomain,
        bytes32 battleKey,
        uint64 turnId,
        uint8 p0MoveIndex,
        uint16 p0ExtraData,
        uint104 p0Salt,
        uint8 p1MoveIndex,
        uint16 p1ExtraData,
        uint104 p1Salt,
        uint256 p0Pk,
        uint256 p1Pk
    ) private view returns (uint256 packedMoves, bytes32 r, bytes32 vs) {
        uint8 cM;
        uint16 cE;
        uint104 cS;
        uint8 rM;
        uint16 rE;
        uint104 rS;
        uint256 rPk;
        if (turnId % 2 == 0) {
            cM = p0MoveIndex;
            cE = p0ExtraData;
            cS = p0Salt;
            rM = p1MoveIndex;
            rE = p1ExtraData;
            rS = p1Salt;
            rPk = p1Pk;
        } else {
            cM = p1MoveIndex;
            cE = p1ExtraData;
            cS = p1Salt;
            rM = p0MoveIndex;
            rE = p0ExtraData;
            rS = p0Salt;
            rPk = p0Pk;
        }
        bytes32 committerMoveHash = keccak256(abi.encodePacked(cM, cS, cE));
        // turnId is signed (the revealer binds it) but NOT submitted — the Engine derives it.
        bytes memory sig = useEngineDomain
            ? _signDualRevealForEngine(verifyingContract, rPk, battleKey, turnId, committerMoveHash, rM, rS, rE)
            : _signDualReveal(verifyingContract, rPk, battleKey, turnId, committerMoveHash, rM, rS, rE);
        // Pack committer (low 128 bits) + revealer (high 128) into one word, matching the buffer layout.
        packedMoves = uint256(cM) | (uint256(cE) << 8) | (uint256(cS) << 24) | (uint256(rM) << 128)
            | (uint256(rE) << 136) | (uint256(rS) << 152);
        (r, vs) = _compactSig(sig);
    }

    /// @notice A single-sig turn submission from a (p0 | p1) wire entry (each half move 8 | extra 16 |
    ///         salt 104) under any EIP-712 domain (`_domainSeparatorFor`): the committer-first packing
    ///         (parity: even turns p0 commits) and the revealer's compact signature.
    function _buildTurnSubmissionForDomain(
        bytes32 domainSeparator,
        bytes32 battleKey,
        uint64 turnId,
        uint256 entry,
        uint256 p0Pk,
        uint256 p1Pk
    ) internal pure returns (uint256 packedMoves, bytes32 r, bytes32 vs) {
        bool even = turnId % 2 == 0;
        packedMoves = even ? entry : (entry >> 128) | (entry << 128);
        bytes32 structHash = SignedCommitLib.hashDualSignedReveal(
            SignedCommitLib.DualSignedReveal({
                battleKey: battleKey,
                turnId: turnId,
                committerMoveHash: keccak256(
                    abi.encodePacked(uint8(packedMoves), uint104(packedMoves >> 24), uint16(packedMoves >> 8))
                ),
                revealerMoveIndex: uint8(packedMoves >> 128),
                revealerSalt: uint104(packedMoves >> 152),
                revealerExtraData: uint16(packedMoves >> 136)
            })
        );
        (r, vs) = _signTypedCompact(even ? p1Pk : p0Pk, domainSeparator, structHash);
    }

    /// @notice `_buildSlotTurnSubmissionForEngine` under any EIP-712 domain (`_domainSeparatorFor`).
    function _buildSlotTurnSubmissionForDomain(
        bytes32 domainSeparator,
        bytes32 battleKey,
        uint64 turnId,
        uint256 side0Word,
        uint256 side1Word,
        uint256 p0Pk,
        uint256 p1Pk
    ) internal pure returns (uint256 committerPacked, uint256 revealerPacked, bytes32 r, bytes32 vs) {
        bool even = turnId % 2 == 0;
        (committerPacked, revealerPacked) = even ? (side0Word, side1Word) : (side1Word, side0Word);
        bytes32 structHash = SignedCommitLib.hashDualSignedSlotReveal(
            SignedCommitLib.DualSignedSlotReveal({
                battleKey: battleKey,
                turnId: turnId,
                committerMovesHash: keccak256(abi.encodePacked(committerPacked)),
                revealerSidePacked: revealerPacked
            })
        );
        (r, vs) = _signTypedCompact(even ? p1Pk : p0Pk, domainSeparator, structHash);
    }

    /// @dev Split a 65-byte (r,s,v) signature into the EIP-2098 compact (r, vs) form the Engine expects.
    function _compactSig(bytes memory sig) internal pure returns (bytes32 r, bytes32 vs) {
        bytes32 s;
        uint8 v;
        // memory-safe: only reads within sig's allocation; required so contracts combining this
        // helper with deep-stack functions (e.g. GasMeasure._tally) keep via-IR stack-to-memory spilling.
        assembly ("memory-safe") {
            r := mload(add(sig, 0x20))
            s := mload(add(sig, 0x40))
            v := byte(0, mload(add(sig, 0x60)))
        }
        vs = s | bytes32(uint256(v - 27) << 255);
    }
}
