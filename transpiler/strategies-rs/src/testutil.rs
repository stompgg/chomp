//! Test fixtures: the roster and address book loaded once, and the standard random field.

use std::collections::HashMap;
use std::sync::OnceLock;

use chomp_rt::Address;

use crate::bot::BattleMode;
use crate::config::Pilot;
use crate::game::Match;
use crate::roster::Roster;

pub fn roster() -> &'static Roster {
    static R: OnceLock<Roster> = OnceLock::new();
    R.get_or_init(|| crate::roster::load_roster(&crate::cli::chomp_root()))
}

pub fn book() -> &'static HashMap<String, Address> {
    static B: OnceLock<HashMap<String, Address>> = OnceLock::new();
    B.get_or_init(crate::roster::address_book)
}

/// `n` random drafts at the training seed (match `i` at game seed 10,000 + `i`), rotated through
/// the physical [p0, p1] `pairs`; `rotate` equips random loadouts.
pub fn basket(mode: BattleMode, n: usize, pairs: &[[Pilot; 2]], rotate: bool) -> Vec<Match> {
    crate::draft::rotation(crate::draft::field(roster(), n, 0xbeefcafe, rotate), 10_000, mode, pairs)
}
