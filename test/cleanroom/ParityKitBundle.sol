// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {KitBundle} from "../../src/cleanroom/kits/KitBundle.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice The current kit bundle with the parity anchor's bundle parameters (ARCHITECTURE.md 15.1):
///         Tinderclaws hashes the legacy contract's address, as in every test that compares the two
///         engines. Test rosters publish this bundle's runtime code.
contract ParityKitBundle is KitBundle {
    function _tinderclawsRngDomain() internal pure override returns (uint256) {
        return uint256(uint160(ReplayData.MAINNET_TINDERCLAWS));
    }
}
