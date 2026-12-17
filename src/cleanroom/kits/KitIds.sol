// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice Mechanic ids for the milestone-1 kits: kit id 10 bits | local id 6 bits. Kit 0 is the
///         kernel's built-in set (statuses, whose id equals their status class).
library KitIds {
    // Kit id = mon id + 1 (RosterData.kitOf); local ids follow moves.csv order, the ability next.
    uint256 internal constant GHOULIATH = 1;
    uint256 internal constant INUTIA = 2;
    uint256 internal constant MALALIEN = 3;
    uint256 internal constant IBLIVION = 4;
    uint256 internal constant GORILLAX = 5;
    uint256 internal constant SOFABBI = 6;
    uint256 internal constant PENGYM = 7;
    uint256 internal constant EMBURSA = 8;
    uint256 internal constant EKINEKI = 12;
    uint256 internal constant NIRVAMMA = 13;

    // Ghouliath
    uint256 internal constant ETERNAL_GRUDGE = (GHOULIATH << 6) | 1;
    uint256 internal constant INFERNAL_FLAME = (GHOULIATH << 6) | 2;
    uint256 internal constant WITHER_AWAY = (GHOULIATH << 6) | 3;
    uint256 internal constant GRAVE_AFFLICTION = (GHOULIATH << 6) | 5;
    uint256 internal constant RISE_FROM_THE_GRAVE = (GHOULIATH << 6) | 6;
    uint256 internal constant RISE_FROM_THE_GRAVE_USED = (GHOULIATH << 6) | 7;
    uint256 internal constant RISE_FROM_THE_GRAVE_REVIVE = (GHOULIATH << 6) | 8;
    // Embursa
    uint256 internal constant HONEY_BRIBE = (EMBURSA << 6) | 1;
    uint256 internal constant SET_ABLAZE = (EMBURSA << 6) | 2;
    uint256 internal constant HEAT_BEACON = (EMBURSA << 6) | 3;
    uint256 internal constant Q5 = (EMBURSA << 6) | 4;
    uint256 internal constant TINDERCLAWS = (EMBURSA << 6) | 5;
    uint256 internal constant HEAT_BEACON_MARKER = (EMBURSA << 6) | 6;
    // Sofabbi
    uint256 internal constant GACHACHACHA = (SOFABBI << 6) | 1;
    uint256 internal constant GUEST_FEATURE = (SOFABBI << 6) | 2;
    uint256 internal constant SNACK_BREAK = (SOFABBI << 6) | 4;
    uint256 internal constant ALL_IN = (SOFABBI << 6) | 5;
    uint256 internal constant CARROT_HARVEST = (SOFABBI << 6) | 6;
    uint256 internal constant SNACK_LEVEL = (SOFABBI << 6) | 7;
    // Inutia
    uint256 internal constant CHAIN_EXPANSION = (INUTIA << 6) | 1;
    uint256 internal constant INITIALIZE = (INUTIA << 6) | 2;
    uint256 internal constant HIT_AND_DIP = (INUTIA << 6) | 4;
    uint256 internal constant SANCTIFY = (INUTIA << 6) | 5;
    uint256 internal constant INTERWEAVING = (INUTIA << 6) | 6;
    uint256 internal constant INITIALIZE_LOCK = (INUTIA << 6) | 8;
    // Pengym
    uint256 internal constant DEADLIFT = (PENGYM << 6) | 2;
    uint256 internal constant DEEP_FREEZE = (PENGYM << 6) | 3;
    uint256 internal constant PISTOL_SQUAT = (PENGYM << 6) | 4;
    uint256 internal constant POST_WORKOUT = (PENGYM << 6) | 5;
    // Malalien
    uint256 internal constant TRIPLE_THINK = (MALALIEN << 6) | 1;
    uint256 internal constant FOUL_LANGUAGE = (MALALIEN << 6) | 5;
    uint256 internal constant ACTUS_REUS = (MALALIEN << 6) | 6;
    // Iblivion (Loop's marker shares Loop's id, Baselight's effect the ability's, as in legacy)
    uint256 internal constant UNBOUNDED_STRIKE = (IBLIVION << 6) | 1;
    uint256 internal constant LOOP = (IBLIVION << 6) | 2;
    uint256 internal constant BRIGHTBACK = (IBLIVION << 6) | 3;
    uint256 internal constant RENORMALIZE = (IBLIVION << 6) | 4;
    uint256 internal constant BASELIGHT = (IBLIVION << 6) | 5;
    // Gorillax
    uint256 internal constant ROCK_PULL = (GORILLAX << 6) | 1;
    uint256 internal constant ANGERY = (GORILLAX << 6) | 5;
    // Ekineki
    uint256 internal constant BUBBLE_BOP = (EKINEKI << 6) | 1;
    uint256 internal constant SNEAK_ATTACK = (EKINEKI << 6) | 2;
    uint256 internal constant NINE_NINE_NINE = (EKINEKI << 6) | 3;
    uint256 internal constant OVERFLOW = (EKINEKI << 6) | 4;
    uint256 internal constant SAVIOR_COMPLEX = (EKINEKI << 6) | 5;
    /// @dev One side marker for both per-side KVs: Nine Nine Nine's turn + 1 (bits 0-15) and Savior
    ///      Complex's triggered flag (bit 16), so Ekineki costs one global-bucket slot per side.
    uint256 internal constant EKINEKI_SIDE_MARKER = (EKINEKI << 6) | 6;
    // Nirvamma
    uint256 internal constant HARD_RESET = (NIRVAMMA << 6) | 1;
    uint256 internal constant CHRONOFFENSE = (NIRVAMMA << 6) | 3;
    uint256 internal constant MODAL_BOLT = (NIRVAMMA << 6) | 4;
    uint256 internal constant EQUILIBRIUM = (NIRVAMMA << 6) | 5;
    uint256 internal constant ADAPTOR = (NIRVAMMA << 6) | 6;
    uint256 internal constant CHRONOFFENSE_MARKER = (NIRVAMMA << 6) | 7;
    uint256 internal constant MODAL_BOLT_MARKER = (NIRVAMMA << 6) | 8;
}
