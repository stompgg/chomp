// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice Mechanic ids for the clean-room kits: kit id 10 bits | local id 6 bits. Kit 0 is the
///         kernel's built-in set (statuses, whose id equals their status class).
/// @dev Kit id = mon id + 1 (RosterData.kitOf). Moves take local ids 1..n in moves.csv order and the
///      ability n + 1; these equal the generated RosterData.<MON>_<MOVE> / <MON>_ABILITY ids (in-lane
///      moves have no kit code, so they get no constant here). Private effects and markers take
///      n + 2 onward. Sections follow kit id order.
library KitIds {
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
    uint256 internal constant XMON = 11;
    uint256 internal constant EKINEKI = 12;
    uint256 internal constant NIRVAMMA = 13;
    uint256 internal constant GLOB = 14;
    uint256 internal constant MULONG = 15;
    uint256 internal constant RUBIKID = 16;

    // Ghouliath (Osteoporosis is in-lane)
    uint256 internal constant ETERNAL_GRUDGE = (GHOULIATH << 6) | 1;
    uint256 internal constant INFERNAL_FLAME = (GHOULIATH << 6) | 2;
    uint256 internal constant WITHER_AWAY = (GHOULIATH << 6) | 3;
    uint256 internal constant GRAVE_AFFLICTION = (GHOULIATH << 6) | 5;
    uint256 internal constant RISE_FROM_THE_GRAVE = (GHOULIATH << 6) | 6;
    /// @dev Lane marker: Rise From The Grave has armed once (legacy globalKV key).
    uint256 internal constant RISE_FROM_THE_GRAVE_USED = (GHOULIATH << 6) | 7;
    /// @dev Global revival countdown: data = max HP << 5 | turns left << 3 | lane.
    uint256 internal constant RISE_FROM_THE_GRAVE_REVIVE = (GHOULIATH << 6) | 8;

    // Inutia (Big Bite is in-lane)
    uint256 internal constant CHAIN_EXPANSION = (INUTIA << 6) | 1;
    uint256 internal constant INITIALIZE = (INUTIA << 6) | 2;
    uint256 internal constant HIT_AND_DIP = (INUTIA << 6) | 4;
    uint256 internal constant SANCTIFY = (INUTIA << 6) | 5;
    uint256 internal constant INTERWEAVING = (INUTIA << 6) | 6;
    // local id 7 is unused
    /// @dev Lane marker: this mon has cast Initialize since it last switched in.
    uint256 internal constant INITIALIZE_LOCK = (INUTIA << 6) | 8;

    // Malalien (Federal Investigation, Negative Thoughts and Infinite Love are in-lane)
    uint256 internal constant TRIPLE_THINK = (MALALIEN << 6) | 1;
    uint256 internal constant FOUL_LANGUAGE = (MALALIEN << 6) | 5;
    uint256 internal constant ACTUS_REUS = (MALALIEN << 6) | 6;

    // Iblivion (Loop's marker shares Loop's id, Baselight's effect the ability's, as in legacy)
    uint256 internal constant UNBOUNDED_STRIKE = (IBLIVION << 6) | 1;
    uint256 internal constant LOOP = (IBLIVION << 6) | 2;
    uint256 internal constant BRIGHTBACK = (IBLIVION << 6) | 3;
    uint256 internal constant RENORMALIZE = (IBLIVION << 6) | 4;
    uint256 internal constant BASELIGHT = (IBLIVION << 6) | 5;

    // Gorillax (Pound Ground, Blow and Throw Pebble are in-lane)
    uint256 internal constant ROCK_PULL = (GORILLAX << 6) | 1;
    uint256 internal constant ANGERY = (GORILLAX << 6) | 5;

    // Sofabbi (Unexpected Carrot is in-lane)
    uint256 internal constant GACHACHACHA = (SOFABBI << 6) | 1;
    uint256 internal constant GUEST_FEATURE = (SOFABBI << 6) | 2;
    uint256 internal constant SNACK_BREAK = (SOFABBI << 6) | 4;
    uint256 internal constant ALL_IN = (SOFABBI << 6) | 5;
    uint256 internal constant CARROT_HARVEST = (SOFABBI << 6) | 6;
    /// @dev Lane marker: Snack Break casts so far (capped at 3); each halves the next heal.
    uint256 internal constant SNACK_LEVEL = (SOFABBI << 6) | 7;

    // Pengym (Chill Out is in-lane)
    uint256 internal constant DEADLIFT = (PENGYM << 6) | 2;
    uint256 internal constant DEEP_FREEZE = (PENGYM << 6) | 3;
    uint256 internal constant PISTOL_SQUAT = (PENGYM << 6) | 4;
    uint256 internal constant POST_WORKOUT = (PENGYM << 6) | 5;

    // Embursa
    uint256 internal constant HONEY_BRIBE = (EMBURSA << 6) | 1;
    uint256 internal constant SET_ABLAZE = (EMBURSA << 6) | 2;
    uint256 internal constant HEAT_BEACON = (EMBURSA << 6) | 3;
    uint256 internal constant Q5 = (EMBURSA << 6) | 4;
    uint256 internal constant TINDERCLAWS = (EMBURSA << 6) | 5;
    /// @dev Side marker: the side's Heat Beacon is lit (Embursa's four moves gain one priority).
    uint256 internal constant HEAT_BEACON_MARKER = (EMBURSA << 6) | 6;
    /// @dev Lane marker: Honey Bribe casts so far (capped at 3); each halves the next heals.
    uint256 internal constant BRIBE_LEVEL = (EMBURSA << 6) | 7;

    // Volthare (Electrocute is in-lane)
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

    // Xmon
    uint256 internal constant CONTAGIOUS_SLUMBER = (XMON << 6) | 1;
    uint256 internal constant VITAL_SIPHON = (XMON << 6) | 2;
    uint256 internal constant SOMNIPHOBIA = (XMON << 6) | 3;
    uint256 internal constant OLD_VENGEANCE = (XMON << 6) | 4;
    uint256 internal constant INVOKE_TABOO = (XMON << 6) | 5;
    uint256 internal constant DREAMCATCHER = (XMON << 6) | 6;

    // Ekineki
    uint256 internal constant BUBBLE_BOP = (EKINEKI << 6) | 1;
    uint256 internal constant SNEAK_ATTACK = (EKINEKI << 6) | 2;
    uint256 internal constant NINE_NINE_NINE = (EKINEKI << 6) | 3;
    uint256 internal constant OVERFLOW = (EKINEKI << 6) | 4;
    uint256 internal constant SAVIOR_COMPLEX = (EKINEKI << 6) | 5;
    /// @dev One side marker for both per-side KVs: Nine Nine Nine's turn + 1 (bits 0-15) and Savior
    ///      Complex's triggered flag (bit 16), so Ekineki costs one global-bucket slot per side.
    uint256 internal constant EKINEKI_SIDE_MARKER = (EKINEKI << 6) | 6;

    // Nirvamma (Scary Numbers is in-lane)
    uint256 internal constant HARD_RESET = (NIRVAMMA << 6) | 1;
    uint256 internal constant CHRONOFFENSE = (NIRVAMMA << 6) | 3;
    uint256 internal constant MODAL_BOLT = (NIRVAMMA << 6) | 4;
    uint256 internal constant EQUILIBRIUM = (NIRVAMMA << 6) | 5;
    uint256 internal constant ADAPTOR = (NIRVAMMA << 6) | 6;
    /// @dev Lane marker: Chronoffense's charge turn + 1 (legacy per-mon KV).
    uint256 internal constant CHRONOFFENSE_MARKER = (NIRVAMMA << 6) | 7;
    /// @dev Lane marker: the Modal Bolt modes already used, one bit each (legacy per-mon KV).
    uint256 internal constant MODAL_BOLT_MARKER = (NIRVAMMA << 6) | 8;

    // Glob (Water Claw and Holy Water Claw are in-lane)
    uint256 internal constant HOLY_MOLT = (GLOB << 6) | 1;
    uint256 internal constant GET_SLIPPERY = (GLOB << 6) | 4;
    uint256 internal constant CHOSEN_ONE = (GLOB << 6) | 5;
    /// @dev Lane marker: Holy Molt casts so far (legacy per-mon KV, capped at 3), its stamina cost.
    uint256 internal constant MOLT_COUNT = (GLOB << 6) | 6;
    /// @dev Lane marker: Chosen One has blessed this mon once (legacy per-mon KV).
    uint256 internal constant CHOSEN_ONE_MARKER = (GLOB << 6) | 7;

    // Mulong (Thunderclap is in-lane)
    uint256 internal constant SUMMON_STORM = (MULONG << 6) | 1;
    uint256 internal constant GRAND_RESPITE = (MULONG << 6) | 2;
    uint256 internal constant CLOUD_STRIKE = (MULONG << 6) | 4;
    uint256 internal constant KINGS_LEISURE = (MULONG << 6) | 5;
    /// @dev The Storm battlefield effect (legacy src/effects/battlefield/Storm.sol), global instance:
    ///      data = duration 3 | caster lane 3.
    uint256 internal constant STORM = (MULONG << 6) | 6;
    /// @dev Lane marker: King's Leisure has armed once (legacy per-mon KV).
    uint256 internal constant KINGS_LEISURE_ARMED = (MULONG << 6) | 7;

    // Rubikid (Brain Scramble is in-lane)
    uint256 internal constant COLOR_LAUNCH = (RUBIKID << 6) | 2;
    uint256 internal constant TIME_FLIP = (RUBIKID << 6) | 3;
    uint256 internal constant PREORDAIN = (RUBIKID << 6) | 4;
    uint256 internal constant ALCHEMIZE = (RUBIKID << 6) | 5;
    /// @dev Lane marker: base stamina of each of the owner side's four mons (4 bits each), snapshotted
    ///      at Alchemize's switch-in (the ability carries CAP_ALL_STATICS).
    uint256 internal constant ALCHEMIZE_BASES = (RUBIKID << 6) | 6;
}
