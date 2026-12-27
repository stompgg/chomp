//! The named CPUs: one table from name to policy. A policy is a decision algorithm with its
//! shipped tuning; every name here ships to munch, or will (except `random`, the trivial baseline, and
//! `search-scan`, for measurement).
//! Resolving happens once per run ([`parse`] -> [`Pilot`]); games never look names up.

use crate::bot::{BattleMode, Bot};
use crate::bots::*;
use crate::doubles::Difficulty;
use crate::persona::Style;
use crate::search::MUNCH_SINGLES_DEPTH;

/// A decision algorithm with its shipped tuning. Each builds a [`Bot`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Policy {
    /// Uniform over the legal actions.
    Random,
    /// A singles difficulty tier, or the mirror battle's CPU (`tiers.rs`).
    Tier(Tier),
    /// One-ply best response over the default evaluator.
    Greedy,
    /// The on-chain heuristic ladder.
    Heuristic,
    /// The peeking Hell search in munch's shipped shape, optionally played in a
    /// persona's style (`persona.rs`).
    Search(Option<Style>),
    /// The shipped search at depth 2: about six times the games per second, for wide scans
    /// (`scripts/mon_value.py`). Never ships.
    Scan,
    /// Epsilon-greedy per slot at a tier (`doubles::Difficulty`).
    DoublesGreedy(Difficulty),
    /// The best pair of attacks this percent of the time, else a random pair: the game's low doubles tiers.
    JointAttack(u8),
    /// Joint maximin over both slots, depth 1.
    DoublesSearch,
    /// The sparse depth-2 beam munch ships for doubles Hell, optionally played
    /// in a persona's style (per slot; `archetypes::DoublesArchBot`).
    DoublesSparse(Option<crate::archetypes::Arch>),
    /// The Late Bloomer, a doubles-native persona over the sparse search (`late_bloomer.rs`).
    LateBloomer,
    /// A value persona: the shipped search of its mode under its own value system (`values.rs`).
    Value(crate::values::Values),
}

/// The singles CPUs of `tiers.rs`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tier {
    Easy,
    Medium,
}

/// Every named CPU, ladder order (weakest first) within each mode.
pub const CONFIGS: &[(&str, Policy)] = {
    use crate::archetypes::Arch::*;
    use Policy::*;
    &[
        ("random", Random),
        ("easy", Tier(self::Tier::Easy)),
        ("medium", Tier(self::Tier::Medium)),
        ("greedy", Greedy),
        ("heuristic", Heuristic),
        ("search-scan", Scan),
        ("search-shipped", Search(None)),
        // Personas: role orderings (`archetypes.rs`) and the Ramp's multi-turn plans (`plans.rs`).
        ("brawler", Search(Some(Style::Arch(Brawler)))),
        ("ramp", Search(Some(Style::Ramp))),
        ("countdown", Search(Some(Style::Arch(Countdown)))),
        // Value personas: the shipped search under its own value system (`values.rs`).
        ("explorer", Value(crate::values::Values::Explorer)),
        ("remixer", Value(crate::values::Values::Remixer)),
        ("doubles-easy", DoublesGreedy(Difficulty::Easy)),
        ("doubles-medium", DoublesGreedy(Difficulty::Medium)),
        ("joint-easy", JointAttack(15)),
        ("joint-medium", JointAttack(55)),
        ("doubles-hard", DoublesGreedy(Difficulty::Hard)),
        ("doubles-search-d1", DoublesSearch),
        ("doubles-sparse-shipped", DoublesSparse(None)),
        // Doubles personas: the singles personas' rules over the doubles Hell, per slot.
        ("hexer-doubles", DoublesSparse(Some(Hexer))),
        ("countdown-doubles", DoublesSparse(Some(Countdown))),
        // A doubles-native persona: a joint rule over the doubles Hell (`late_bloomer.rs`).
        ("latebloomer", LateBloomer),
        // Value personas, doubles: the sparse search under its own value system (`values.rs`).
        ("maverick-doubles", Value(crate::values::Values::MaverickDoubles)),
        ("remixer-doubles", Value(crate::values::Values::RemixerDoubles)),
    ]
};

/// The promoted personas, per mode, ladder order (weakest first against the shipped search): the
/// most competitive, novel and mutually distinct personas, each with its loadout pool baked into
/// its policy ([`Policy::pool`]). The one other persona in [`CONFIGS`], `hexer-doubles`, is the
/// documented doubles alternate. notes/PERSONAS.md has the measurements.
pub const PROMOTED: &[(BattleMode, &[&str])] = &[
    (BattleMode::Singles, &["explorer", "brawler", "remixer", "ramp", "countdown"]),
    (BattleMode::Doubles, &["latebloomer", "remixer-doubles", "countdown-doubles", "maverick-doubles"]),
];

/// The promoted personas of `mode`, ladder order.
pub fn promoted(mode: BattleMode) -> &'static [&'static str] {
    PROMOTED.iter().find(|(m, _)| *m == mode).map_or(&[], |(_, names)| names)
}

/// Countdown's pool (singles and doubles): the delayed payoffs in front of the rotation, the slot
/// beside them free.
const COUNTDOWN_POOL: &str = "\
Xmon: Somniphobia + Old Vengeance
Nirvamma: Hard Reset
";

/// The Brawler's pool: Sofabbi commits with All In.
const ALL_IN_POOL: &str = "\
Sofabbi: All In
";

/// The doubles Maverick's pool over its pinned loadouts: its style moves (the rare lines it plays
/// more than the shipped search) beside each mon's core moves.
const MAVERICK_DOUBLES_POOL: &str = "\
Inutia: Sanctify
Volthare: Round Trip + Quickstorm
Aurox: Bull Rush + Big Bellow
Xmon: Contagious Slumber + Somniphobia
Nirvamma: Hard Reset + Equilibrium
";

/// The doubles Remixer's pool: the style moves it pairs more than the shipped search, beside each
/// mon's core moves.
const REMIXER_DOUBLES_POOL: &str = "\
Inutia: Sanctify
Aurox: Bull Rush + Big Bellow
Xmon: Contagious Slumber + Somniphobia
Nirvamma: Hard Reset + Equilibrium
";

impl Policy {
    pub fn mode(self) -> BattleMode {
        match self {
            Policy::Random | Policy::Tier(_) | Policy::Greedy | Policy::Heuristic | Policy::Scan | Policy::Search(_) => BattleMode::Singles,
            Policy::Value(v) => v.mode(),
            Policy::DoublesGreedy(_) | Policy::JointAttack(_) | Policy::DoublesSearch | Policy::DoublesSparse(_) | Policy::LateBloomer => BattleMode::Doubles,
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

    /// The loadout pool a promoted persona draws its drafted mons' loadouts from, per draft
    /// (`draft::Pool` text; None = drafted or pinned loadouts). See [`PROMOTED`].
    pub fn pool(self) -> Option<&'static str> {
        use crate::archetypes::Arch::*;
        use crate::values::Values;
        match self {
            Policy::Search(Some(Style::Arch(Countdown))) | Policy::DoublesSparse(Some(Countdown)) => Some(COUNTDOWN_POOL),
            Policy::Search(Some(Style::Arch(Brawler))) => Some(ALL_IN_POOL),
            Policy::Value(Values::MaverickDoubles) => Some(MAVERICK_DOUBLES_POOL),
            Policy::Value(Values::RemixerDoubles) => Some(REMIXER_DOUBLES_POOL),
            _ => None,
        }
    }

    /// A fresh bot for one game.
    pub fn build(self) -> Box<dyn Bot> {
        match self {
            Policy::Random => Box::new(RandomBot),
            Policy::Tier(tier) => Box::new(TierBot(tier)),
            Policy::Greedy => Box::new(GreedyBot),
            Policy::Heuristic => Box::<HeuristicBot>::default(),
            Policy::Scan => Box::new(SearchBot::new(2)),
            Policy::Search(style) => {
                let inner = SearchBot::new(MUNCH_SINGLES_DEPTH);
                match style {
                    Some(style) => style.build(inner),
                    None => Box::new(inner),
                }
            }
            Policy::JointAttack(commit) => Box::new(JointAttackBot(f64::from(commit) / 100.0)),
            Policy::DoublesGreedy(difficulty) => Box::new(DoublesGreedyBot { difficulty }),
            Policy::DoublesSearch => Box::new(DoublesSearchBot { sparse: false, move_used_bitmap: 0 }),
            Policy::DoublesSparse(None) => Box::new(DoublesSearchBot { sparse: true, move_used_bitmap: 0 }),
            Policy::DoublesSparse(Some(arch)) => Box::new(crate::archetypes::DoublesArchBot::new(arch)),
            Policy::LateBloomer => Box::<crate::late_bloomer::LateBloomerBot>::default(),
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

    /// Every promoted name is a CPU of its mode, listed once; every pool parses, and only promoted
    /// personas carry one.
    #[test]
    fn promoted_personas_are_configs_with_valid_pools() {
        let roster = crate::testutil::roster();
        let mut seen = std::collections::HashSet::new();
        for (mode, names) in PROMOTED {
            assert!(!names.is_empty());
            for name in *names {
                assert_eq!(Pilot::named(name).mode(), *mode, "{name}");
                assert!(seen.insert(*name), "{name} promoted twice");
            }
        }
        for (name, policy) in CONFIGS {
            if let Some(spec) = policy.pool() {
                assert!(seen.contains(name), "{name} carries a pool but is not promoted");
                crate::draft::Pool::parse(roster, spec).unwrap_or_else(|e| panic!("{name}: {e}"));
            }
        }
    }

    /// A promoted persona equips its own pool exactly as the shipped search does on `bench --pool`
    /// with the same pool: draft by draft, on the candidate's seat, the opponent untouched.
    #[test]
    fn a_promoted_pool_equips_like_bench_pool() {
        use crate::study::Study;
        let moves = |m: &crate::game::Match, s: usize| m.teams[s].iter().map(|t| t.moves.clone()).collect::<Vec<_>>();
        for (mode, names) in PROMOTED {
            let (flag, ship, opp) = match mode {
                BattleMode::Singles => ("singles", "search-shipped", "greedy"),
                BattleMode::Doubles => ("doubles", "doubles-sparse-shipped", "doubles-hard"),
            };
            let args: Vec<String> = ["bench", "--mode", flag, "--games", "60"].iter().map(|a| a.to_string()).collect();
            let mut st = Study::from_args(&args, 60);
            for name in *names {
                let p = Pilot::named(name);
                let Some(spec) = p.policy.pool() else { continue };
                if st.roster.mons.iter().any(|m| p.policy.loadout(m).is_some()) {
                    continue; // pins under the pool: the shipped search has none
                }
                st.pool = None;
                let own = st.bench_matches(p, Pilot::named(opp));
                let drafted = st.bench_matches(Pilot::named(ship), Pilot::named(opp));
                st.pool = Some(crate::draft::Pool::parse(&st.roster, spec).unwrap());
                let pooled = st.bench_matches(Pilot::named(ship), Pilot::named(opp));
                let mut changed = 0;
                for (i, ((a, b), c)) in own.iter().zip(&pooled).zip(&drafted).enumerate() {
                    let cand = if i % 2 == 0 { 1 } else { 0 };
                    assert_eq!(moves(a, cand), moves(b, cand), "{name} draft {i}");
                    assert_eq!(moves(a, 1 - cand), moves(c, 1 - cand), "{name} draft {i}: the opponent's loadouts changed");
                    changed += usize::from(moves(a, cand) != moves(c, cand));
                }
                assert!(changed > 0, "{name}: the pool never changed a loadout");
            }
        }
    }

    /// Every named CPU can pilot a full game in its mode: the smoke test an entrant runs first.
    #[test]
    fn every_config_plays() {
        use crate::draft::{team, Draft};
        use crate::game::{play, Match};
        let roster = crate::testutil::roster();
        let book = crate::testutil::book();
        let ids: Vec<u32> = roster.mons.iter().take(4).map(|m| m.id).collect();
        let draft = Draft { ids: [ids.clone(), ids.clone()], teams: [team(roster, &ids), team(roster, &ids)] };
        for (name, _) in CONFIGS {
            let p = Pilot::named(name);
            let (seed, opp) = if p.mode() == BattleMode::Singles { (7, "greedy") } else { (11, "doubles-hard") };
            let mut m = Match::new(seed, p.mode(), draft.clone(), [p, Pilot::named(opp)]);
            m.max_turns = 60;
            assert!(play(&m, book, &mut ()).turns > 0, "{name} produced no turns");
        }
    }
}
