//! Action pairs: the field's frozen table of familiar combinations, for the pair-rarity band
//! (`values.rs`, notes/PERSONAS.md "Pair rarity"). Actions are scored by category, a move's class
//! (Physical, Special, Self, Other) or a rest or a switch:
//!
//! - a **line**: one mon's action at the previous own free decision and at this one (while it stayed
//!   in front);
//! - a **joint** (doubles): the two slots' actions on the same turn, as an unordered pair.
//!
//! A combination counts only if each of its two categories is familiar to the field (at least 0.1%
//! of its combinations, in that position), and then scores −ln p(pair) + ln p(first) + ln p(second)
//! (nats; p floored at 1e-5): familiar actions put together in a way the field does not put them
//! together score high.
//!
//! The field is every shipped CPU and persona of the mode on the round-robin drafts, one equal share
//! per pilot and one per game (`scripts/state_novelty.py --pair-tables`).

use crate::bot::BattleMode;

/// Categories: the four move classes, then rest and switch.
const CATEGORIES: usize = 6;
/// A category's marginal in the position it never holds often enough (unfamiliar there).
const UNFAMILIAR: i16 = i16::MIN;

/// Log marginals of each category as the pair's first and second part, and −ln p of every pair
/// (centinats).
pub(crate) struct Table {
    m1: [i16; CATEGORIES],
    m2: [i16; CATEGORIES],
    pairs: [[i16; CATEGORIES]; CATEGORIES],
}

/// An action's category (None for a move outside the roster).
fn category(action: &str) -> Option<usize> {
    match action {
        "rest" => Some(4),
        "switch" => Some(5),
        name => crate::roster::move_class_of(name).map(usize::from),
    }
}

fn score(t: &Table, a: usize, b: usize) -> Option<f64> {
    let (first, second) = (t.m1[a], t.m2[b]);
    if first == UNFAMILIAR || second == UNFAMILIAR {
        return None;
    }
    Some((t.pairs[a][b] as i32 + first as i32 + second as i32) as f64 / 100.0)
}

/// A familiar line's pairing score (nats), None when either part is unfamiliar.
pub fn line(mode: BattleMode, a: &str, b: &str) -> Option<f64> {
    let t = if mode == BattleMode::Singles { &LINES } else { &D_LINES };
    score(t, category(a)?, category(b)?)
}

/// A familiar doubles joint's pairing score (nats), None when either part is unfamiliar.
pub fn joint(a: &str, b: &str) -> Option<f64> {
    let (x, y) = (category(a)?, category(b)?);
    score(&D_JOINTS, x.min(y), x.max(y))
}

// The field's tables, from `scripts/state_novelty.py s|d --field=... --pair-tables`.
// state_novelty.py s --pair-tables: 20 field pilots
pub(crate) const LINES: Table = Table {
    m1: [-115, -146, -162, -258, -182, -424],
    m2: [-141, -174, -206, -289, -175, -149],
    pairs: [
        [205, 572, 359, 424, 288, 245],
        [688, 236, 466, 478, 301, 265],
        [301, 376, 276, 502, 346, 370],
        [425, 433, 546, 387, 482, 420],
        [306, 325, 386, 533, 368, 366],
        [566, 581, 632, 733, 570, 617],
    ],
};
// state_novelty.py d --pair-tables: 20 field pilots
pub(crate) const D_LINES: Table = Table {
    m1: [-92, -128, -229, -297, -185, -417],
    m2: [-105, -144, -271, -318, -169, -213],
    pairs: [
        [152, 475, 343, 470, 259, 291],
        [536, 190, 522, 444, 272, 324],
        [297, 490, 392, 665, 455, 456],
        [486, 427, 696, 412, 530, 493],
        [279, 290, 503, 593, 363, 518],
        [511, 584, 654, 716, 592, 643],
    ],
};
pub(crate) const D_JOINTS: Table = Table {
    m1: [-52, -136, -277, -370, -291, -485],
    m2: [-208, -135, -227, -275, -141, -160],
    pairs: [
        [208, 162, 294, 335, 230, 249],
        [1151, 277, 316, 433, 251, 288],
        [1151, 1151, 481, 426, 392, 389],
        [1151, 1151, 1151, 618, 447, 449],
        [1151, 1151, 1151, 1151, 349, 374],
        [1151, 1151, 1151, 1151, 1151, 485],
    ],
};

#[cfg(test)]
mod tests {
    use super::*;

    /// An action scores by its category (a move by its class), and a joint reads the same from
    /// either slot.
    #[test]
    fn pairs_score_by_category() {
        crate::roster::load_roster(&crate::cli::chomp_root());
        // Bull Rush (Physical) then Iron Wall (Self).
        let want = (LINES.pairs[0][2] as i32 + LINES.m1[0] as i32 + LINES.m2[2] as i32) as f64 / 100.0;
        assert_eq!(line(BattleMode::Singles, "Bull Rush", "Iron Wall"), Some(want));
        assert_eq!(line(BattleMode::Singles, "Bull Rush", "Not A Move"), None);
        assert_eq!(joint("rest", "Bull Rush"), joint("Bull Rush", "rest"));
        assert!(joint("rest", "Bull Rush").is_some());
    }
}
