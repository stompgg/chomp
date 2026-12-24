// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice Per-player mon ownership.
abstract contract MonOwnership {
    error NotOwner();

    /// @dev Bit per mon id. Team lanes hold 8-bit ids, so one word covers every mon.
    mapping(address player => uint256 monBitmap) internal monsOwned;

    function isOwner(address player, uint256 monId) external view returns (bool) {
        return (monsOwned[player] >> monId) & 1 != 0;
    }

    function isOwnerBatch(address player, uint256[] calldata ids) external view returns (bool) {
        return _isOwnerBatch(player, ids);
    }

    function balanceOf(address player) external view returns (uint256) {
        return getOwned(player).length;
    }

    /// @notice The player's mon ids, ascending.
    function getOwned(address player) public view returns (uint256[] memory ids) {
        uint256 owned = monsOwned[player];
        uint256 count;
        for (uint256 rest = owned; rest != 0; rest &= rest - 1) {
            ++count;
        }
        ids = new uint256[](count);
        uint256 i;
        for (uint256 monId; i < count; ++monId) {
            if ((owned >> monId) & 1 != 0) {
                ids[i++] = monId;
            }
        }
    }

    function _isOwnerBatch(address player, uint256[] memory ids) internal view returns (bool) {
        uint256 owned = monsOwned[player];
        uint256 len = ids.length;
        for (uint256 i; i < len;) {
            if ((owned >> ids[i]) & 1 == 0) {
                return false;
            }
            unchecked {
                ++i;
            }
        }
        return true;
    }

    function _validateOwnership(uint256[] memory monIndices) internal view {
        if (!_isOwnerBatch(msg.sender, monIndices)) {
            revert NotOwner();
        }
    }
}
