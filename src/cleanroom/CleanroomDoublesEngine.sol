// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomCatalog} from "./CleanroomCatalog.sol";
import {FrameLib} from "./FrameLib.sol";
import {SinglesKernel} from "./SinglesKernel.sol";
import {TwoSlotKernel} from "./TwoSlotKernel.sol";

/// @title CleanroomDoublesEngine
/// @notice Clean-room doubles behind a stateless shell: start, every turn and settlement in one
///         transaction on a memory frame (the PvE doubles shape: legacy CPU start plus
///         executeBatchedSlotTurns). A separate contract from the singles engine so each stays under
///         the size limit; kits are published here too (CREATE3 from this address).
contract CleanroomDoublesEngine {
    using FrameLib for uint256;

    uint256 internal constant SALT_MASK = (uint256(1) << 80) - 1;
    uint256 internal constant MODE_DOUBLES = 1;

    address public immutable owner;
    CleanroomCatalog public immutable catalog;

    event DoublesBattle(address indexed player, uint256 packed);

    error NotOwner();
    error KitDeployFailed();
    error OddEntries();

    constructor(CleanroomCatalog _catalog) {
        owner = msg.sender;
        catalog = _catalog;
    }

    /// @notice CREATE3-style kit deployment (the same scheme as CleanroomEngine.publishKit).
    function publishKit(uint256 kitId, bytes calldata initcode) external returns (address kit) {
        if (msg.sender != owner) {
            revert NotOwner();
        }
        bytes memory code = initcode;
        assembly ("memory-safe") {
            mstore(0x00, 0x67363d3d37363d34f03d5260086018f3)
            let proxy := create2(0, 0x10, 0x10, kitId)
            if iszero(proxy) {
                mstore(0x00, 0x7f9b0d7f) // KitDeployFailed()
                revert(0x1c, 0x04)
            }
            mstore(0x14, proxy)
            mstore(0x00, 0xd694)
            mstore8(0x34, 0x01)
            kit := and(keccak256(0x1e, 0x17), 0xffffffffffffffffffffffffffffffffffffffff)
            if iszero(call(gas(), proxy, 0, add(code, 0x20), mload(code), 0x00, 0x00)) {
                mstore(0x00, 0x7f9b0d7f)
                revert(0x1c, 0x04)
            }
        }
        if (kit.code.length == 0) {
            revert KitDeployFailed();
        }
    }

    function kitAddress(uint256 kitId) external view returns (address) {
        return SinglesKernel.kitAddress(kitId);
    }

    /// @notice A doubles game against `cpu` over catalog teams, from legacy wire-word pairs
    ///         (executeBatchedSlotTurns layout: [m0 8 | e0 16 | m1 8 | e1 16 | salt 80] per side), run
    ///         until game over or the entries run out.
    function playDoublesRaw(address cpu, uint256 teamIndices, uint256[] calldata entries)
        external
        returns (uint256 winnerPlusOne)
    {
        uint256 f = _frame(msg.sender, cpu, catalog.getMatchWords(msg.sender, teamIndices & 0xFFFF, cpu, teamIndices >> 16));
        uint256 n;
        (winnerPlusOne, n) = _run(f, entries, entries.length);
        uint256 c = f.core();
        uint256 ko;
        for (uint256 l; l < 8; ++l) {
            if (FrameLib.isKo(FrameLib.laneOf(c, l))) {
                ko |= 1 << l;
            }
        }
        emit DoublesBattle(
            msg.sender, winnerPlusOne | (n << 2) | ((teamIndices & 0xFFFFFFFF) << 18) | (ko << 50)
                | (FrameLib.turnIdOf(c) << 58)
        );
    }

    /// @dev Runs entry pairs until game over; returns the winner and the number of turns run.
    function _run(uint256 f, uint256[] calldata entries, uint256 len) internal returns (uint256 winnerPlusOne, uint256 t) {
        if (len & 1 != 0) {
            revert OddEntries();
        }
        for (uint256 i; i < len; i += 2) {
            uint256 a = entries[i];
            uint256 b = entries[i + 1];
            uint256 moves = (a & 0xFFFFFF) | (((a >> 24) & 0xFFFFFF) << 64) | ((b & 0xFFFFFF) << 128)
                | (((b >> 24) & 0xFFFFFF) << 192);
            uint256 rng;
            if (f.storedFlag() == 2) {
                rng = uint256(keccak256(abi.encode((a >> 48) & SALT_MASK, (b >> 48) & SALT_MASK)));
            }
            ++t;
            winnerPlusOne = TwoSlotKernel.turn(f, moves, rng);
            if (winnerPlusOne != 0) {
                break;
            }
        }
    }

    /// @dev A doubles frame: every STATIC word loaded, slot 0 of each side holding mon 0.
    function _frame(address p0, address p1, uint256[16] memory w) internal pure returns (uint256 f) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            f := add(p, 0x20)
            mstore(0x40, add(f, 2528)) // frame 2208 + extra word + kit cache 256 + turn-rng stash
            codecopy(p, codesize(), 2560)
        }
        uint256 core = uint256(2) << FrameLib.FLAG_SHIFT;
        for (uint256 i; i < 4; ++i) {
            f.setWordRaw(FrameLib.W_STATIC_S + i, w[i]);
            f.setWordRaw(FrameLib.W_STATIC_M + i, w[4 + i]);
            f.setWordRaw(FrameLib.W_STATIC_S + 4 + i, w[8 + i]);
            f.setWordRaw(FrameLib.W_STATIC_M + 4 + i, w[12 + i]);
            core |= FrameLib.baseStaminaOf(w[i]) << (FrameLib.laneShift(i) + FrameLib.STAMINA_SHIFT);
            core |= FrameLib.baseStaminaOf(w[8 + i]) << (FrameLib.laneShift(4 + i) + FrameLib.STAMINA_SHIFT);
        }
        f.setWordRaw(FrameLib.W_CORE, core);
        f.setWordRaw(FrameLib.W_P0, uint256(uint160(p0)) | (MODE_DOUBLES << FrameLib.MODE_SHIFT));
        // Legacy doubles start: each side's slot 0 holds mon 0, slot 1 is empty until the send-in.
        f.setWordRaw(FrameLib.W_P1, uint256(uint160(p1)) | (uint256(0xF0F0) << FrameLib.ACTIVES_SHIFT));
        f.setWordRaw(
            FrameLib.W_DIRTY, (uint256(0xFF) << FrameLib.LOADED_S_SHIFT) | (uint256(0x1FF) << FrameLib.LOADED_E_SHIFT)
        );
        SinglesKernel.refreshEffStatSlot(f, 0);
        SinglesKernel.refreshEffStatSlot(f, 2);
    }
}
