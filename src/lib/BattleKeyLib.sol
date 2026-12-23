// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice The order-independent seat hashes the Engine keys its nonces and battle keys by.
library BattleKeyLib {
    function pairHash(address p0, address p1) internal pure returns (bytes32) {
        (address lo, address hi) = uint160(p0) > uint160(p1) ? (p1, p0) : (p0, p1);
        return keccak256(abi.encode(lo, hi));
    }

    /// @notice A 4-address preimage, so it can't collide with `pairHash`.
    /// @return hash The hash of the sorted seats.
    /// @return distinct Whether all four seats differ.
    function partyHash(address p0, address p1, address p2, address p3)
        internal
        pure
        returns (bytes32 hash, bool distinct)
    {
        address[4] memory seats = [p0, p1, p2, p3];
        for (uint256 i = 1; i < 4; ++i) {
            address key = seats[i];
            uint256 j = i;
            while (j > 0 && uint160(seats[j - 1]) > uint160(key)) {
                seats[j] = seats[j - 1];
                unchecked {
                    --j;
                }
            }
            seats[j] = key;
        }
        distinct = seats[0] != seats[1] && seats[1] != seats[2] && seats[2] != seats[3];
        hash = keccak256(abi.encode(seats[0], seats[1], seats[2], seats[3]));
    }
}
