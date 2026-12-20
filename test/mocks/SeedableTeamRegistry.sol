// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngine} from "../../src/IEngine.sol";
import {GachaTeamRegistry} from "../../src/game-layer/GachaTeamRegistry.sol";
import {IGachaRNG} from "../../src/rng/IGachaRNG.sol";

/// @dev The real registry plus a way to hand a player a team and facets they never earned.
contract SeedableTeamRegistry is GachaTeamRegistry {
    constructor(uint256 monsPerTeam, uint256 movesPerMon, IEngine engine, IGachaRNG rng)
        GachaTeamRegistry(monsPerTeam, movesPerMon, engine, rng, GachaTeamRegistry(address(0)))
    {}

    function seedTeam(address user, uint256[] memory monIds_, uint8[] memory facetIds) external {
        _createTeamForUser(user, monIds_);
        for (uint256 i; i < monIds_.length; ++i) {
            uint256 bucket = monIds_[i] / MONS_PER_FACET_BUCKET;
            facetData[user][bucket] =
                _writeFacetSlotForMon(facetData[user][bucket], monIds_[i] % MONS_PER_FACET_BUCKET, 0xFFF, facetIds[i]);
        }
    }
}
