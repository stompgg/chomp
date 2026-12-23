// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonExp} from "./MonExp.sol";

/// @notice One variant per mon: an alternate palette, purely cosmetic, won by spending points on a max-level mon. Never transferable.
/// @dev Ownership sits in the spare half of each mon's `selectedMoveBitmap` lane, which a battle start already
///      loads: [selected moves 8 | owned 1 | equipped 1 | spare 6].
///
///      An attempt is paid for in one transaction and rolled from the hash of its own block in a later one, so
///      nobody can see the result before paying. An attempt whose hash is out of reach is a miss: a refund would
///      let players drop their losses.
abstract contract Variants is MonExp {
    error NotVariantMonOwner();
    error MonNotMaxLevel();
    error VariantNotAvailable();
    error VariantAlreadyOwned();
    error VariantNotOwned();
    error VariantOnCooldown();
    error NoVariantToReveal();
    error VariantNotReady();

    event VariantAttempt(address indexed player, uint256 monId, uint256 pointsSpent);
    /// @dev `misses` is the player's count after this result.
    event VariantResult(address indexed player, uint256 monId, bool won, uint256 misses);
    event VariantsAssigned(address indexed player, uint256[] monIds, bool[] equipped);

    uint256 internal constant VARIANT_OWNED_BIT = 1 << 8;
    uint256 internal constant VARIANT_EQUIPPED_BIT = 1 << 9;

    uint256 private constant CHANCE_DENOM = 10_000;

    /// @dev EIP-2935: the last 8191 block hashes, where `blockhash` covers 256.
    address private constant BLOCK_HASH_HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;

    struct VariantConfig {
        uint16 cost; // points per attempt
        uint16 chanceBps; // chance to win, out of 10,000
        uint8 guaranteedAt; // this many attempts in a row can't all miss
        uint32 cooldown; // seconds between a player's attempts
    }

    struct VariantAttempts {
        uint64 pendingBlock; // block of the unrevealed attempt, 0 = none
        uint64 lastAttemptAt;
        uint8 pendingMonId;
        uint8 misses; // since the player's last win, on any mon
    }

    VariantConfig public variantConfig;

    /// @notice Bit per mon id: whether its variant can be won.
    uint256 public variantMons;

    mapping(address player => VariantAttempts) public variantAttempts;

    // ----- Admin -----

    /// @dev A zero `guaranteedAt` turns attempts off; one already paid for still gets its roll.
    function setVariantConfig(uint16 cost, uint16 chanceBps, uint8 guaranteedAt, uint32 cooldown) external {
        _assertVariantAdmin();
        variantConfig = VariantConfig(cost, chanceBps, guaranteedAt, cooldown);
    }

    function setVariantMons(uint256 monBitmap) external {
        _assertVariantAdmin();
        variantMons = monBitmap;
    }

    // ----- Winning one -----

    /// @notice Pays for a chance at `monId`'s variant. The result comes from `revealVariant`, a block later.
    function attemptVariant(uint256 monId) external {
        if (!_isFacetMonOwned(msg.sender, monId)) {
            revert NotVariantMonOwner();
        }
        if (_levelForExp(_getExp(msg.sender, monId)) < MAX_LEVEL) {
            revert MonNotMaxLevel();
        }
        VariantConfig memory config = variantConfig;
        if (config.guaranteedAt == 0 || (variantMons >> monId) & 1 == 0) {
            revert VariantNotAvailable();
        }
        VariantAttempts memory state = variantAttempts[msg.sender];
        if (block.timestamp < uint256(state.lastAttemptAt) + config.cooldown) {
            revert VariantOnCooldown();
        }
        if (state.pendingBlock != 0) {
            _settleVariant(msg.sender, state);
        }
        if (_kitLane(msg.sender, monId) & VARIANT_OWNED_BIT != 0) {
            revert VariantAlreadyOwned();
        }

        state.pendingBlock = uint64(block.number);
        state.lastAttemptAt = uint64(block.timestamp);
        state.pendingMonId = uint8(monId);
        variantAttempts[msg.sender] = state;
        _chargePoints(msg.sender, config.cost);
        emit VariantAttempt(msg.sender, monId, config.cost);
    }

    /// @notice Settles `player`'s attempt. Anyone can call it, from the block after the attempt.
    function revealVariant(address player) external returns (bool won) {
        VariantAttempts memory state = variantAttempts[player];
        if (state.pendingBlock == 0) {
            revert NoVariantToReveal();
        }
        won = _settleVariant(player, state);
        variantAttempts[player] = state;
    }

    /// @dev Updates `state` in memory; the caller stores it.
    function _settleVariant(address player, VariantAttempts memory state) private returns (bool won) {
        if (block.number <= state.pendingBlock) {
            revert VariantNotReady();
        }
        VariantConfig memory config = variantConfig;
        uint256 monId = state.pendingMonId;
        won = config.guaranteedAt != 0 && uint256(state.misses) + 1 >= config.guaranteedAt;
        if (!won) {
            // Not IGachaRNG: its default mixes in the latest block, so the caller could pick when to reveal.
            bytes32 hash = _blockHash(state.pendingBlock);
            won = hash != 0 && uint256(keccak256(abi.encode(hash, player, monId))) % CHANCE_DENOM < config.chanceBps;
        }
        if (won) {
            state.misses = 0;
            selectedMoveBitmap[player][monId / MONS_PER_EXP_BUCKET] |= VARIANT_OWNED_BIT << _kitShift(monId);
        } else {
            ++state.misses;
        }
        state.pendingBlock = 0;
        emit VariantResult(player, monId, won, state.misses);
    }

    /// @dev Zero when the block is out of reach.
    function _blockHash(uint256 number) private view returns (bytes32 hash) {
        hash = blockhash(number);
        if (hash == 0) {
            (bool ok, bytes memory data) = BLOCK_HASH_HISTORY.staticcall(abi.encode(number));
            if (ok && data.length == 32) {
                hash = abi.decode(data, (bytes32));
            }
        }
    }

    // ----- Showing it off -----

    /// @notice Picks which of the caller's mons wear their variant. Free, and changes nothing but looks.
    function assignVariants(uint256[] calldata monIds_, bool[] calldata equipped) external {
        if (monIds_.length != equipped.length) {
            revert LengthMismatch();
        }
        for (uint256 i; i < monIds_.length; ++i) {
            uint256 monId = monIds_[i];
            uint256 shift = _kitShift(monId);
            uint256 word = selectedMoveBitmap[msg.sender][monId / MONS_PER_EXP_BUCKET];
            if ((word >> shift) & VARIANT_OWNED_BIT == 0) {
                revert VariantNotOwned();
            }
            uint256 bit = VARIANT_EQUIPPED_BIT << shift;
            selectedMoveBitmap[msg.sender][monId / MONS_PER_EXP_BUCKET] = equipped[i] ? word | bit : word & ~bit;
        }
        emit VariantsAssigned(msg.sender, monIds_, equipped);
    }

    /// @notice A player's variants as bitmaps over mon ids.
    function getVariants(address player) external view returns (uint256 owned, uint256 equipped) {
        uint256 numMons = _monRegistrySize();
        for (uint256 monId; monId < numMons; ++monId) {
            uint256 lane = _kitLane(player, monId);
            if (lane & VARIANT_OWNED_BIT != 0) {
                owned |= 1 << monId;
            }
            if (lane & VARIANT_EQUIPPED_BIT != 0) {
                equipped |= 1 << monId;
            }
        }
    }

    // ----- Internals -----

    function _kitShift(uint256 monId) private pure returns (uint256) {
        return (monId % MONS_PER_EXP_BUCKET) * MOVE_SEL_BITS_PER_MON;
    }

    /// @dev A mon's `selectedMoveBitmap` lane, with whatever lies above it left in.
    function _kitLane(address player, uint256 monId) private view returns (uint256) {
        return selectedMoveBitmap[player][monId / MONS_PER_EXP_BUCKET] >> _kitShift(monId);
    }

    // ----- Subclass hooks -----

    /// @dev Reverts unless the caller is the registry's owner.
    function _assertVariantAdmin() internal view virtual;

    /// @dev Takes points from the player, reverting if they have too few.
    function _chargePoints(address player, uint256 amount) internal virtual;
}
