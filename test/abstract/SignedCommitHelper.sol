// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {SignedCommitLib} from "../../src/lib/SignedCommitLib.sol";

import {Test} from "forge-std/Test.sol";

/// @notice EIP-712 signing helpers for the Engine's built-in turn buffer.
/// @dev Replicates `EIP712._DOMAIN_TYPEHASH` rather than inheriting the production base.
abstract contract SignedCommitHelper is Test {
    /// `keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)")`
    bytes32 internal constant _SIGNED_COMMIT_DOMAIN_TYPEHASH =
        0x8b73c3c69bb8fe3d512ecc4cf759cc79239f7b179b0ffacaa9a75d522b39400f;

    /// @notice EIP-712 domain separator for the Engine's built-in dual-signed flow (name "ChompEngine").
    /// @dev Mirrors Engine._domainNameAndVersion(). Used when a battle's moveManager is the
    ///      BUILTIN_DUAL_SIGNED_MANAGER sentinel, so the revealer signature must target the Engine.
    function _engineDomainSeparator(address engineAddr) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                _SIGNED_COMMIT_DOMAIN_TYPEHASH, keccak256("ChompEngine"), keccak256("1"), block.chainid, engineAddr
            )
        );
    }

    /// @notice Sign a DualSignedSlotReveal against the Engine's built-in-flow domain.
    function _signDualSlotRevealForEngine(
        address engineAddr,
        uint256 privateKey,
        bytes32 battleKey,
        uint64 turnId,
        bytes32 committerMovesHash,
        uint256 revealerSidePacked
    ) internal view returns (bytes memory) {
        bytes32 structHash = SignedCommitLib.hashDualSignedSlotReveal(
            SignedCommitLib.DualSignedSlotReveal({
                battleKey: battleKey,
                turnId: turnId,
                committerMovesHash: committerMovesHash,
                revealerSidePacked: revealerSidePacked
            })
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _engineDomainSeparator(engineAddr), structHash));
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s_, v);
    }

    function _signDualRevealForEngine(
        address engineAddr,
        uint256 privateKey,
        bytes32 battleKey,
        uint64 turnId,
        bytes32 committerMoveHash,
        uint8 revealerMoveIndex,
        uint104 revealerSalt,
        uint16 revealerExtraData
    ) internal view returns (bytes memory) {
        bytes32 structHash = SignedCommitLib.hashDualSignedReveal(
            SignedCommitLib.DualSignedReveal({
                battleKey: battleKey,
                turnId: turnId,
                committerMoveHash: committerMoveHash,
                revealerMoveIndex: revealerMoveIndex,
                revealerSalt: revealerSalt,
                revealerExtraData: revealerExtraData
            })
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _engineDomainSeparator(engineAddr), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }
}
