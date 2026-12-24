// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Ownable} from "../lib/Ownable.sol";
import {MonExp} from "./MonExp.sol";

/// @notice One variant per mon: an alternate palette, purely cosmetic, won by spending points on a max-level mon.
///         Never transferable.
/// @dev Needs no storage slot of its own per player: owned and equipped bits sit in each mon's `selectedMoveBitmap`
///      lane, which a battle start already loads, and the attempt in `playerData`, which paying already writes.
///
///      An attempt is paid for in one transaction and rolled from the hash of its own block in a later one, so
///      nobody can see the result before paying. An attempt whose hash is out of reach is a miss: a refund would
///      let players drop their losses.
abstract contract Variants is Ownable, MonExp {
    error NotVariantMonOwner();
    error MonNotMaxLevel();
    error VariantNotAvailable();
    error VariantAlreadyOwned();
    error VariantNotOwned();
    error VariantOnCooldown();
    error NoVariantToReveal();
    error VariantNotReady();

    event VariantAttempt(address indexed player, uint256 monId, uint256 pointsSpent);
    /// @dev `misses` is the player's count after this result: 0 exactly when the attempt won.
    event VariantResult(address indexed player, uint256 monId, uint256 misses);
    /// @dev Bitmaps over mon ids: the mons that were set, and which of them now wear their variant.
    event VariantsAssigned(address indexed player, uint256 mons, uint256 equipped);

    uint256 private constant CHANCE_DENOM = 10_000;

    /// @dev EIP-2935: the last 8191 block hashes, where `blockhash` covers 256.
    address private constant BLOCK_HASH_HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;

    struct VariantConfig {
        uint16 cost; // points per attempt
        uint16 chanceBps; // chance to win, out of 10,000
        uint8 guaranteedAt; // this many attempts in a row can't all miss
        uint32 cooldown; // seconds between a player's attempts
        uint184 mons; // bit per mon id: whether its variant can be won
    }

    /// @dev Packed into 80 bits of `playerData` in this order, low bits first.
    struct VariantAttempts {
        uint32 pendingBlock; // block of the unrevealed attempt, 0 = none
        uint32 lastAttemptAt;
        uint8 pendingMonId;
        uint8 misses; // since the player's last win, on any mon
    }

    VariantConfig public variantConfig;

    // ----- Admin -----

    function setVariantConfig(uint16 cost, uint16 chanceBps, uint8 guaranteedAt, uint32 cooldown) external onlyOwner {
        variantConfig = VariantConfig(cost, chanceBps, guaranteedAt, cooldown, variantConfig.mons);
    }

    /// @dev Zero turns attempts off; one already paid for still gets its roll.
    function setVariantMons(uint184 monBitmap) external onlyOwner {
        variantConfig.mons = monBitmap;
    }

    // ----- Winning one -----

    /// @notice Pays for a chance at `monId`'s variant. The result comes from `revealVariant`, a block later, except
    ///         that a guaranteed win is granted at once.
    function attemptVariant(uint256 monId) external {
        if (!_isFacetMonOwned(msg.sender, monId)) {
            revert NotVariantMonOwner();
        }
        if (_levelForExp(_getExp(msg.sender, monId)) < MAX_LEVEL) {
            revert MonNotMaxLevel();
        }
        VariantConfig memory config = variantConfig;
        if ((config.mons >> monId) & 1 == 0) {
            revert VariantNotAvailable();
        }
        VariantAttempts memory state = variantAttempts(msg.sender);
        if (block.timestamp < uint256(state.lastAttemptAt) + config.cooldown) {
            revert VariantOnCooldown();
        }
        if (state.pendingBlock != 0) {
            _rollVariant(msg.sender, state, config.chanceBps);
        }
        if (_kitLane(msg.sender, monId) & VARIANT_OWNED_BIT != 0) {
            revert VariantAlreadyOwned();
        }

        emit VariantAttempt(msg.sender, monId, config.cost);
        state.pendingMonId = uint8(monId);
        state.lastAttemptAt = uint32(block.timestamp);
        if (uint256(state.misses) + 1 >= config.guaranteedAt) {
            _settleVariant(msg.sender, state, true);
        } else {
            state.pendingBlock = uint32(block.number);
        }
        _storeAttempt(msg.sender, _pack(state), config.cost);
    }

    /// @notice Settles `player`'s attempt. Anyone can call it, from the block after the attempt.
    function revealVariant(address player) external returns (bool won) {
        VariantAttempts memory state = variantAttempts(player);
        if (state.pendingBlock == 0) {
            revert NoVariantToReveal();
        }
        won = _rollVariant(player, state, variantConfig.chanceBps);
        _storeAttempt(player, _pack(state), 0);
    }

    /// @dev Updates `state` in memory; the caller stores it.
    function _rollVariant(address player, VariantAttempts memory state, uint256 chanceBps) private returns (bool won) {
        if (block.number <= state.pendingBlock) {
            revert VariantNotReady();
        }
        // Not IGachaRNG: its default mixes in the latest block, so the caller could pick when to reveal.
        bytes32 hash = _blockHash(state.pendingBlock);
        won = hash != 0
            && uint256(keccak256(abi.encode(hash, player, uint256(state.pendingMonId)))) % CHANCE_DENOM < chanceBps;
        _settleVariant(player, state, won);
    }

    /// @dev Updates `state` in memory; the caller stores it.
    function _settleVariant(address player, VariantAttempts memory state, bool won) private {
        uint256 monId = state.pendingMonId;
        if (won) {
            state.misses = 0;
            selectedMoveBitmap[player][monId / MONS_PER_EXP_BUCKET] |= VARIANT_OWNED_BIT
                << ((monId % MONS_PER_EXP_BUCKET) * MOVE_SEL_BITS_PER_MON);
        } else {
            ++state.misses;
        }
        state.pendingBlock = 0;
        emit VariantResult(player, monId, state.misses);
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

    /// @notice A player's unrevealed attempt (`pendingBlock` 0 = none), cooldown anchor and miss count.
    function variantAttempts(address player) public view returns (VariantAttempts memory) {
        uint256 data = _loadAttempt(player);
        return VariantAttempts(uint32(data), uint32(data >> 32), uint8(data >> 64), uint8(data >> 72));
    }

    function _pack(VariantAttempts memory state) private pure returns (uint80) {
        return uint80(state.pendingBlock) | (uint80(state.lastAttemptAt) << 32) | (uint80(state.pendingMonId) << 64)
            | (uint80(state.misses) << 72);
    }

    // ----- Showing it off -----

    /// @notice Sets which of the caller's mons wear their variant. Free, and changes nothing but looks.
    /// @param mons Bitmap of the mon ids to set; the others keep what they have.
    /// @param equipped Bitmap of the ones that wear it.
    function assignVariants(uint256 mons, uint256 equipped) external {
        for (uint256 bucket; mons >> (bucket * MONS_PER_EXP_BUCKET) != 0; ++bucket) {
            uint256 picked = uint16(mons >> (bucket * MONS_PER_EXP_BUCKET));
            if (picked == 0) {
                continue;
            }
            uint256 worn = equipped >> (bucket * MONS_PER_EXP_BUCKET);
            uint256 word = selectedMoveBitmap[msg.sender][bucket];
            for (uint256 shift; picked != 0; shift += MOVE_SEL_BITS_PER_MON) {
                if (picked & 1 != 0) {
                    if ((word >> shift) & VARIANT_OWNED_BIT == 0) {
                        revert VariantNotOwned();
                    }
                    uint256 bit = VARIANT_EQUIPPED_BIT << shift;
                    word = worn & 1 != 0 ? word | bit : word & ~bit;
                }
                picked >>= 1;
                worn >>= 1;
            }
            selectedMoveBitmap[msg.sender][bucket] = word;
        }
        emit VariantsAssigned(msg.sender, mons, equipped & mons);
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

    // ----- Subclass hooks -----

    function _loadAttempt(address player) internal view virtual returns (uint80);

    /// @dev Also takes `cost` points from the player, reverting if they have too few.
    function _storeAttempt(address player, uint80 attempt, uint256 cost) internal virtual;
}
