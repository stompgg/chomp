//! The named CPUs: one table from name to policy. A policy is a decision algorithm with its
//! shipped tuning; every name here ships to munch, or will (`random` is the trivial baseline).
//! Resolving happens once per run ([`parse`] -> [`Pilot`]); games never look names up.

use crate::bot::{BattleMode, Bot};
use crate::bots::*;
use crate::doubles::Difficulty;
use crate::evaluator::DEFAULT_WEIGHTS;
use crate::persona::Style;
use crate::search::MUNCH_SINGLES_DEPTH;

/// A decision algorithm with its shipped tuning. Each builds a [`Bot`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Policy {
    /// Uniform over the legal actions.
    Random,
    /// One-ply best response over the default evaluator (munch `greedy`).
    Greedy,
    /// The on-chain heuristic ladder (munch `hard`).
    Heuristic,
    /// The peeking Hell search in munch's shipped shape (munch `maximin`), optionally played in a
    /// persona's style (`persona.rs`).
    Search(Option<Style>),
    /// Epsilon-greedy per slot at a tier (munch `slot-easy` / `-medium` / `-hard`).
    DoublesGreedy(Difficulty),
    /// Joint maximin over both slots, depth 1 (munch `slot-search`).
    DoublesSearch,
    /// The sparse depth-2 beam munch ships for doubles Hell (munch `slot-sparse`), optionally played
    /// in a persona's style (per slot; `archetypes::DoublesArchBot`).
    DoublesSparse(Option<Style>),
    /// A doubles-native persona over the sparse search (`duo.rs`).
    DoublesDuo(crate::duo::Duo),
    /// A singles-native persona over the shipped Hell search (`solo.rs`).
    Solo(crate::solo::Solo),
    /// A value persona: the shipped search of its mode under its own value system (`values.rs`).
    Value(crate::values::Values),
}

/// Every named CPU, ladder order (weakest first) within each mode.
pub const CONFIGS: &[(&str, Policy)] = {
    use crate::archetypes::Arch::*;
    use crate::plans::Persona::*;
    use Policy::*;
    &[
        ("random", Random),
        ("greedy", Greedy),
        ("heuristic", Heuristic),
        ("search-shipped", Search(None)),
        // Personas: role orderings (`archetypes.rs`), then multi-turn plans (`plans.rs`).
        ("brawler", Search(Some(Style::Arch(Brawler)))),
        ("sweeper", Search(Some(Style::Arch(Sweeper)))),
        ("trickster", Search(Some(Style::Plan(Trickster)))),
        ("stormcaller", Search(Some(Style::Plan(Stormcaller)))),
        ("clockwork", Search(Some(Style::Plan(Clockwork)))),
        ("ramp", Search(Some(Style::Plan(Ramp)))),
        ("hexer", Search(Some(Style::Arch(Hexer)))),
        ("fortress", Search(Some(Style::Arch(Fortress)))),
        ("countdown", Search(Some(Style::Arch(Countdown)))),
        ("fieldlord", Search(Some(Style::Arch(FieldLord)))),
        // Singles-native personas: rules over the shipped search's root (`solo.rs`).
        ("pivot", Solo(crate::solo::Solo::Pivot)),
        ("pacer", Solo(crate::solo::Solo::Pacer)),
        ("anchor", Solo(crate::solo::Solo::Anchor)),
        ("converter", Solo(crate::solo::Solo::Converter)),
        ("wildcard", Solo(crate::solo::Solo::Wildcard)),
        // Value personas: the shipped search under its own value system (`values.rs`).
        ("maverick", Value(crate::values::Values::Maverick)),
        ("explorer", Value(crate::values::Values::Explorer)),
        ("remixer", Value(crate::values::Values::Remixer)),
        ("doubles-easy", DoublesGreedy(Difficulty::Easy)),
        ("doubles-medium", DoublesGreedy(Difficulty::Medium)),
        ("doubles-hard", DoublesGreedy(Difficulty::Hard)),
        ("doubles-search-d1", DoublesSearch),
        ("doubles-sparse-shipped", DoublesSparse(None)),
        // Doubles personas: the singles personas' rules over the doubles Hell, per slot.
        ("brawler-doubles", DoublesSparse(Some(Style::Arch(Brawler)))),
        ("sweeper-doubles", DoublesSparse(Some(Style::Arch(Sweeper)))),
        ("hexer-doubles", DoublesSparse(Some(Style::Arch(Hexer)))),
        ("fortress-doubles", DoublesSparse(Some(Style::Arch(Fortress)))),
        ("countdown-doubles", DoublesSparse(Some(Style::Arch(Countdown)))),
        ("fieldlord-doubles", DoublesSparse(Some(Style::Arch(FieldLord)))),
        // Doubles-native personas: joint rules over the doubles Hell (`duo.rs`).
        ("splitter", DoublesDuo(crate::duo::Duo::Splitter)),
        ("bodyguard", DoublesDuo(crate::duo::Duo::Bodyguard)),
        ("rotation", DoublesDuo(crate::duo::Duo::Rotation)),
        ("tempo", DoublesDuo(crate::duo::Duo::Tempo)),
        ("opener", DoublesDuo(crate::duo::Duo::Opener)),
        ("stacker", DoublesDuo(crate::duo::Duo::Stacker)),
        ("latebloomer", DoublesDuo(crate::duo::Duo::LateBloomer)),
        // Value personas, doubles: the sparse search under its own value system (`values.rs`).
        ("maverick-doubles", Value(crate::values::Values::MaverickDoubles)),
        ("explorer-doubles", Value(crate::values::Values::ExplorerDoubles)),
        ("remixer-doubles", Value(crate::values::Values::RemixerDoubles)),
    ]
};

impl Policy {
    pub fn mode(self) -> BattleMode {
        match self {
            Policy::Random | Policy::Greedy | Policy::Heuristic | Policy::Search(_) | Policy::Solo(_) => BattleMode::Singles,
            Policy::Value(v) => v.mode(),
            Policy::DoublesGreedy(_) | Policy::DoublesSearch | Policy::DoublesSparse(_) | Policy::DoublesDuo(_) => BattleMode::Doubles,
        }
    }

    /// The catalog lanes this policy equips on a drafted mon (None = the drafted loadout). Only a
    /// value persona with its own loadouts pins any (`values.rs`).
    pub fn loadout(self, m: &crate::roster::RosterMon) -> Option<Vec<usize>> {
        match self {
            Policy::Value(v) => v.loadout(m),
            _ => None,
        }
    }

    /// A fresh bot for one game.
    pub fn build(self) -> Box<dyn Bot> {
        match self {
            Policy::Random => Box::new(RandomBot),
            Policy::Greedy => Box::new(GreedyBot { weights: DEFAULT_WEIGHTS }),
            Policy::Heuristic => Box::new(HeuristicBot { weights: DEFAULT_WEIGHTS, state: Default::default() }),
            Policy::Search(style) => {
                let inner = SearchBot::new(MUNCH_SINGLES_DEPTH);
                match style {
                    Some(style) => style.build(inner),
                    None => Box::new(inner),
                }
            }
            Policy::DoublesGreedy(difficulty) => Box::new(DoublesGreedyBot { difficulty }),
            Policy::DoublesSearch => Box::new(DoublesSearchBot { sparse: false, move_used_bitmap: 0 }),
            Policy::DoublesSparse(None) => Box::new(DoublesSearchBot { sparse: true, move_used_bitmap: 0 }),
            Policy::DoublesSparse(Some(style)) => style.build_doubles().unwrap_or_else(|| panic!("{style:?} has no doubles version")),
            Policy::DoublesDuo(duo) => Box::new(crate::duo::DuoBot::new(duo)),
            Policy::Solo(solo) => Box::new(crate::solo::SoloBot::new(SearchBot::new(MUNCH_SINGLES_DEPTH), solo)),
            Policy::Value(values) => values.build(),
        }
    }
}

/// A seat's pilot: a label and its policy, resolved once and copied into every game.
#[derive(Clone, Copy, Debug)]
pub struct Pilot {
    pub name: &'static str,
    pub policy: Policy,
}

impl Pilot {
    /// A named CPU (panics on an unknown name; names come from code or validated flags).
    pub fn named(name: &str) -> Pilot {
        parse(name).unwrap_or_else(|e| panic!("{e}"))
    }

    pub fn build(&self) -> Box<dyn Bot> {
        self.policy.build()
    }

    pub fn mode(&self) -> BattleMode {
        self.policy.mode()
    }
}

/// Every name for `mode`, ladder order.
pub fn names(mode: BattleMode) -> Vec<&'static str> {
    CONFIGS.iter().filter(|(_, p)| p.mode() == mode).map(|(n, _)| *n).collect()
}

/// The pilot named `name`.
pub fn parse(name: &str) -> Result<Pilot, String> {
    let name = name.trim();
    CONFIGS
        .iter()
        .find(|(n, _)| *n == name)
        .map(|&(name, policy)| Pilot { name, policy })
        .ok_or_else(|| format!("unknown CPU {name:?}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every named CPU can pilot a full game in its mode: the smoke test an entrant runs first.
    #[test]
    fn every_config_plays() {
        use crate::draft::{team, Draft};
        use crate::game::{play, Match};
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let book = crate::roster::address_book();
        let ids: Vec<u32> = roster.mons.iter().take(4).map(|m| m.id).collect();
        let draft = Draft { ids: [ids.clone(), ids.clone()], teams: [team(&roster, &ids), team(&roster, &ids)] };
        for (name, _) in CONFIGS {
            let p = Pilot::named(name);
            let (seed, opp) = if p.mode() == BattleMode::Singles { (7, "greedy") } else { (11, "doubles-hard") };
            let mut m = Match::new(seed, p.mode(), draft.clone(), [p, Pilot::named(opp)]);
            m.max_turns = 60;
            assert!(play(&m, &book, &mut ()).turns > 0, "{name} produced no turns");
        }
    }
}
