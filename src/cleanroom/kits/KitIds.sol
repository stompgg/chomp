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
    uint256 internal constant VOLTHARE = 9;
    uint256 internal constant AUROX = 10;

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
    // Volthare
    uint256 internal constant ROUND_TRIP = (VOLTHARE << 6) | 2;
    uint256 internal constant MEGA_STAR_BLAST = (VOLTHARE << 6) | 3;
    uint256 internal constant DUAL_SHOCK = (VOLTHARE << 6) | 4;
    uint256 internal constant QUICKSTORM = (VOLTHARE << 6) | 5;
    uint256 internal constant PREEMPTIVE_SHOCK = (VOLTHARE << 6) | 6;
    /// @dev The shared Overclock battlefield effect (src/effects/battlefield/Overclock.sol); Volthare is
    ///      its only user, so it lives in the Volthare kit. Its boosts are keyed by this id.
    uint256 internal constant OVERCLOCK = (VOLTHARE << 6) | 7;
    /// @dev Lane marker: Quickstorm's window (legacy QuickstormLib KV key), data = first acting turn + 1.
    uint256 internal constant QUICKSTORM_WINDOW = (VOLTHARE << 6) | 8;
    // Aurox
    uint256 internal constant VOLATILE_PUNCH = (AUROX << 6) | 1;
    uint256 internal constant GILDED_RECOVERY = (AUROX << 6) | 2;
    uint256 internal constant IRON_WALL = (AUROX << 6) | 3;
    uint256 internal constant BULL_RUSH = (AUROX << 6) | 4;
    uint256 internal constant BIG_BELLOW = (AUROX << 6) | 5;
    uint256 internal constant UP_ONLY = (AUROX << 6) | 6;
}
