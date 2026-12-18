//! The turn-by-turn event log behind `bench --events`: an [`Observer`] that writes one JSON line per
//! turn. Per-mon win rates, KO attribution, switch / rest mix, stalls and persona trajectories are
//! all computed from it afterwards (BENCH.md has example one-liners).
//!
//! Schema: one JSON object per line, in game order then turn order. A turn line is written after
//! the turn executes; `side` is the physical seat (0 = p0) and `slot` the active lane (always 0 in
//! singles):
//!
//! ```json
//! {"game":0,"seed":10000,"mode":"singles","turn":2,"flag":2,"pilots":["greedy","heuristic"],
//!  "before":[{"side":0,"slot":0,"mon":0,"hp":207,"stamina":4,"status":0,"boosted":false}, ...],
//!  "actions":[{"side":0,"slot":0,"move":1,"name":"Infernal Flame"}, {"side":1,"slot":0,"switch":11},
//!             {"side":1,"slot":1,"rest":true}],
//!  "damage":[{"side":1,"mon":10,"hp":78}], "kos":[{"side":1,"mon":10}],
//!  "switches":[{"side":1,"slot":0,"from":10,"to":11}], "fields":["Overclock"]}
//! ```
//!
//! - `flag`: the Engine's switch flag at the decision (2 = a free turn for both sides; singles 0 / 1 =
//!   only that side switches; doubles `0x80 | mask` = only the masked slots switch).
//! - `before`: the actives before the turn (global mon id, HP, stamina, status class as
//!   `Engine::getMonStatusClass` reports it, and whether its stat boosts are net positive). On
//!   turn 0 (the lead pick) the actives are team slot 0.
//! - `actions`: each acting slot's choice: a move lane (and the move's name), a switch target (mon
//!   id) or a rest. A side missing here did not act (a forced-switch turn). In doubles a move whose
//!   target nibble names slots also carries `"target":[abs, ...]`, the absolute slots it names
//!   (`side * 2 + slot`), and a move taking a team-index payload carries `"names":{"side":s,"mon":id}`,
//!   the team member it names (Sanctify, Gilded Recovery, Sneak Attack).
//! - `damage`: every mon whose HP fell during the turn, and by how much (negative = healed).
//! - `kos`: the mons knocked out this turn. `switches`: the actives that changed.
//! - `fields`: the battlefield effects up before the turn, by contract name.
//! - `ffko` (doubles): the sides for which, before the turn, some standing opposing mon falls only
//!   to both actives together (each one's best quoted damage alone short of its HP, the sum not).
//!
//! Each game ends with a result line, carrying both teams (mon id and max HP per team slot):
//! `{"game":0,"seed":10000,"teams":[[{"mon":10,"max_hp":311},...],[...]],"winner":1,"turns":37}`.
//! `winner` is null on the turn cap. A game that panicked has a single line instead,
//! `{"game":0,"seed":10000,"error":"..."}`.

use std::collections::HashMap;
use std::fmt::Write;

use chomp_engine::moves::MoveSlotLib;
use chomp_engine::Engine;
use chomp_rt::{Address, U256};

use crate::bot::{Action, BattleMode};
use crate::doubles::{active_slots, side_ko_bitmap, EMPTY_LANE};
use crate::game::{play, run_batch, Match, Observer, Outcome, Turn};
use crate::roster::{input_type_of, InputType};
use crate::sim::Sim;
use crate::view::{mon_status_class, read_team, MonSnap, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX};

/// Per physical side: each mon's (HP, stamina), the KO bitmap, the active roster index per lane and
/// that active's status class.
struct Board {
    mons: [Vec<MonSnap>; 2],
    ko: [u32; 2],
    actives: [[u32; 2]; 2],
    status: [[u8; 2]; 2],
}

fn board(sim: &mut Sim) -> Board {
    let bk = sim.battle_key;
    let ko = [side_ko_bitmap(sim, bk, 0), side_ko_bitmap(sim, bk, 1)];
    let mons = [0u8, 1].map(|s| read_team(sim, bk, U256::from(s), ko[s as usize], 0).to_vec());
    let lanes = active_slots(sim, bk);
    let obs = Seat { cpu: 1 }; // virtual index == physical side
    let status = [0usize, 1].map(|s| [0usize, 1].map(|l| match lanes[s * 2 + l] {
        EMPTY_LANE => 0,
        i => mon_status_class(sim, obs, bk, s as u8, i as usize),
    }));
    Board { mons, ko, actives: [[lanes[0], lanes[1]], [lanes[2], lanes[3]]], status }
}

/// Some standing opposing mon only the two own actives together can knock out this turn: each one's
/// best quoted damage alone falls short of its HP, their sum does not (doubles; `side` attacking).
fn focus_only_ko(sim: &mut Sim, b: &Board, side: u8) -> bool {
    let live = |s: usize, i: u32| i != EMPTY_LANE && b.ko[s] & (1 << i) == 0;
    let (own, opp) = (side as usize, 1 - side as usize);
    let mine: Vec<usize> = b.actives[own].iter().filter(|&&i| live(own, i)).map(|&i| i as usize).collect();
    if mine.len() < 2 {
        return false;
    }
    b.actives[opp].iter().filter(|&&i| live(opp, i)).any(|&t| {
        let hp = b.mons[opp][t as usize].hp;
        let d: Vec<i64> = mine.iter().map(|&m| crate::duo::best_damage(sim, sim.battle_key, side, m, t as usize)).collect();
        d.iter().all(|&x| x < hp) && d.iter().sum::<i64>() >= hp
    })
}

/// The battlefield effects up, by contract name.
fn fields(sim: &mut Sim, names: &HashMap<Address, String>) -> Vec<String> {
    let (effs, _) = Engine::getEffects(&mut sim.world, sim.battle_key, U256::from(2u64), U256::from(2u64));
    effs.iter().map(|e| names.get(&e.effect).cloned().unwrap_or_else(|| format!("{}", e.effect))).collect()
}

/// The game's event lines (see the module docs), one per turn plus the result line.
pub struct EventLog<'m> {
    m: &'m Match,
    game: usize,
    /// Contract address -> name, for the field names.
    names: &'m HashMap<Address, String>,
    pre: Option<(Board, Vec<String>, Vec<u8>)>,
    /// Each side's max HP per team slot (read at the first turn).
    max_hp: Option<[Vec<i64>; 2]>,
    out: String,
}

impl<'m> EventLog<'m> {
    pub fn new(m: &'m Match, game: usize, names: &'m HashMap<Address, String>) -> Self {
        EventLog { m, game, names, pre: None, max_hp: None, out: String::new() }
    }

    fn lanes(&self) -> usize {
        if self.m.mode == BattleMode::Singles { 1 } else { 2 }
    }

    fn mon(&self, side: usize, idx: u32) -> u32 {
        self.m.ids[side].get(idx as usize).copied().unwrap_or(u32::MAX)
    }
}

impl Observer for EventLog<'_> {
    fn before_execute(&mut self, sim: &mut Sim, _turn: &Turn) {
        let b = board(sim);
        self.max_hp.get_or_insert_with(|| b.mons.clone().map(|side| side.iter().map(|m| m.max_hp).collect()));
        let ffko = if self.lanes() == 2 { [0u8, 1].into_iter().filter(|&s| focus_only_ko(sim, &b, s)).collect() } else { Vec::new() };
        self.pre = Some((b, fields(sim, self.names), ffko));
    }

    fn after_execute(&mut self, sim: &mut Sim, turn: &Turn) {
        let ((pre, fields, ffko), post) = (self.pre.take().expect("before_execute ran"), board(sim));
        let mode = if self.m.mode == BattleMode::Singles { "singles" } else { "doubles" };
        let [p0, p1] = self.m.pilots.map(|p| p.name);
        let o = &mut String::new();
        let _ = write!(o, r#"{{"game":{},"seed":{},"mode":"{mode}","turn":{},"flag":{},"pilots":[{},{}],"before":["#, self.game, self.m.seed, turn.t, turn.flag, json_str(p0), json_str(p1));
        let mut sep = "";
        for side in 0..2 {
            for slot in 0..self.lanes() {
                let i = pre.actives[side][slot];
                if i == EMPTY_LANE {
                    continue;
                }
                let Some(m) = pre.mons[side].get(i as usize) else { continue };
                let status = pre.status[side][slot];
                let boosted = m.stat_sat_score() > 0.05;
                let _ = write!(
                    o,
                    r#"{sep}{{"side":{side},"slot":{slot},"mon":{},"hp":{},"stamina":{},"status":{status},"boosted":{boosted}}}"#,
                    self.mon(side, i),
                    m.hp,
                    m.stamina()
                );
                sep = ",";
            }
        }
        o.push_str(r#"],"actions":["#);
        sep = "";
        for side in 0..2 {
            let Some(a) = turn.moves[side] else { continue };
            let mvs = match a {
                Action::Single(m) => vec![m],
                Action::Slots(s) => s.to_vec(),
            };
            for (slot, mv) in mvs.into_iter().enumerate().take(self.lanes()) {
                let what = match mv.move_index {
                    SWITCH_MOVE_INDEX => format!(r#""switch":{}"#, self.mon(side, mv.extra_data as u32)),
                    NO_OP_INDEX => r#""rest":true"#.to_string(),
                    lane => {
                        let i = pre.actives[side][slot] as usize;
                        let word = self.m.teams[side].get(i).and_then(|mon| mon.moves.get(lane as usize)).copied();
                        let name = word.and_then(crate::roster::move_name_of).unwrap_or("?");
                        let nibble = mv.extra_data >> 12;
                        let mut target = if self.lanes() == 2 && nibble != 0 {
                            let abs: Vec<String> = (0..4).filter(|a| nibble & (1 << a) != 0).map(|a| a.to_string()).collect();
                            format!(r#","target":[{}]"#, abs.join(","))
                        } else {
                            String::new()
                        };
                        let named = match word.filter(|w| self.lanes() == 2 && !MoveSlotLib::isInline(*w)).map(|w| input_type_of(MoveSlotLib::toIMoveSet(w))) {
                            Some(InputType::SelfMon) => Some(side),
                            Some(InputType::OpponentMon) => Some(1 - side),
                            _ => None,
                        };
                        if let Some(s) = named {
                            let _ = write!(target, r#","names":{{"side":{s},"mon":{}}}"#, self.mon(s, (mv.extra_data & 0xfff) as u32));
                        }
                        format!(r#""move":{lane},"name":{}{target}"#, json_str(name))
                    }
                };
                let _ = write!(o, r#"{sep}{{"side":{side},"slot":{slot},{what}}}"#);
                sep = ",";
            }
        }
        o.push_str(r#"],"damage":["#);
        sep = "";
        for side in 0..2 {
            for (i, (a, b)) in pre.mons[side].iter().zip(&post.mons[side]).map(|(a, b)| (a.hp, b.hp)).enumerate() {
                if a != b {
                    let _ = write!(o, r#"{sep}{{"side":{side},"mon":{},"hp":{}}}"#, self.mon(side, i as u32), a - b);
                    sep = ",";
                }
            }
        }
        o.push_str(r#"],"kos":["#);
        sep = "";
        for side in 0..2 {
            let fresh = post.ko[side] & !pre.ko[side];
            for i in (0..32).filter(|i| fresh & (1 << i) != 0) {
                let _ = write!(o, r#"{sep}{{"side":{side},"mon":{}}}"#, self.mon(side, i));
                sep = ",";
            }
        }
        o.push_str(r#"],"switches":["#);
        sep = "";
        for side in 0..2 {
            for slot in 0..self.lanes() {
                let (a, b) = (pre.actives[side][slot], post.actives[side][slot]);
                if a != b && b != EMPTY_LANE {
                    let from = if a == EMPTY_LANE { "null".to_string() } else { self.mon(side, a).to_string() };
                    let _ = write!(o, r#"{sep}{{"side":{side},"slot":{slot},"from":{from},"to":{}}}"#, self.mon(side, b));
                    sep = ",";
                }
            }
        }
        o.push_str(r#"],"fields":["#);
        for (k, f) in fields.iter().enumerate() {
            let _ = write!(o, "{}{}", if k == 0 { "" } else { "," }, json_str(f));
        }
        if self.lanes() == 2 {
            let sides: Vec<String> = ffko.iter().map(|s| s.to_string()).collect();
            let _ = write!(o, r#"],"ffko":[{}"#, sides.join(","));
        }
        o.push_str("]}\n");
        self.out.push_str(o);
    }
}

impl EventLog<'_> {
    /// The game's lines, closed by its result line.
    pub fn finish(mut self, out: &Outcome) -> String {
        let winner = out.winner.map_or("null".to_string(), |w| w.to_string());
        let hp = self.max_hp.take().unwrap_or_default();
        let team = |s: usize| {
            let mons: Vec<String> = self.m.ids[s].iter().enumerate().map(|(i, id)| format!(r#"{{"mon":{id},"max_hp":{}}}"#, hp[s].get(i).copied().unwrap_or(0))).collect();
            format!("[{}]", mons.join(","))
        };
        let _ = writeln!(
            self.out,
            r#"{{"game":{},"seed":{},"teams":[{},{}],"winner":{winner},"turns":{}}}"#,
            self.game,
            self.m.seed,
            team(0),
            team(1),
            out.turns
        );
        self.out
    }
}

/// Play `matches` (game ids from `first_id`) with an event log each: the outcomes in match order
/// (a panicking game is `Err`) and the log text, in game order.
pub fn play_logged(matches: &[Match], first_id: usize, book: &HashMap<String, Address>, threads: usize) -> (Vec<Result<Outcome, String>>, String) {
    let (outcomes, events, _) = play_observed(matches, first_id, book, threads, true, false);
    (outcomes, events)
}

/// [`play_logged`] with either log optional: the event lines (`events`) and the fizzle audit's
/// lines (`audit`, [`crate::fizzle::Audit`]), each in game order.
pub fn play_observed(
    matches: &[Match], first_id: usize, book: &HashMap<String, Address>, threads: usize, events: bool, audit: bool,
) -> (Vec<Result<Outcome, String>>, String, String) {
    let names: HashMap<Address, String> = crate::roster::address_book().into_iter().map(|(n, a)| (a, n)).collect();
    let items: Vec<(usize, &Match)> = matches.iter().enumerate().map(|(i, m)| (first_id + i, m)).collect();
    let recs = run_batch(&items, threads, |&(id, m)| {
        let mut obs = (
            events.then(|| EventLog::new(m, id, &names)),
            audit.then(|| crate::fizzle::Audit::new(id, m.pilots.map(|p| p.name), m.peek_seat)),
        );
        let out = play(m, book, &mut obs);
        (out, obs.0.map(|log| log.finish(&out)).unwrap_or_default(), obs.1.map(|a| a.text).unwrap_or_default())
    });
    let (mut text, mut audit_text) = (String::new(), String::new());
    let outcomes = recs
        .into_iter()
        .zip(&items)
        .map(|(r, &(id, m))| match r {
            Ok((out, lines, audited)) => {
                text.push_str(&lines);
                audit_text.push_str(&audited);
                Ok(out)
            }
            Err(e) => {
                if events {
                    let _ = writeln!(text, r#"{{"game":{id},"seed":{},"error":{}}}"#, m.seed, json_str(&e));
                }
                Err(e)
            }
        })
        .collect();
    (outcomes, text, audit_text)
}

/// `s` as a JSON string literal.
fn json_str(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    o.push('"');
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            c if (c as u32) < 0x20 => {
                let _ = write!(o, "\\u{:04x}", c as u32);
            }
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Pilot;

    /// The log adds up: per game, one turn line per turn played, every line valid JSON, and the
    /// losing side's KOs cover its team.
    #[test]
    fn event_log_is_consistent() {
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let book = crate::roster::address_book();
        for (mode, pilot) in [(BattleMode::Singles, "heuristic"), (BattleMode::Doubles, "doubles-hard")] {
            let p = Pilot::named(pilot);
            let matches = crate::draft::basket(&roster, mode, 6, 0xbeefcafe, 10_000, &[[p; 2]], false);
            let (outcomes, text) = play_logged(&matches, 0, &book, 2);
            let lines: Vec<serde_json::Value> = text.lines().map(|l| serde_json::from_str(l).expect("valid JSON")).collect();
            for (g, out) in outcomes.iter().enumerate() {
                let out = out.as_ref().expect("no panics");
                let game: Vec<&serde_json::Value> = lines.iter().filter(|e| e["game"] == g).collect();
                let turns = game.iter().filter(|e| e.get("turn").is_some()).count();
                assert_eq!(turns as u32, out.turns, "{pilot} game {g}: turn lines");
                let Some(w) = out.winner else { continue };
                // Distinct mons: one that revives (Rise From The Grave) can go down twice.
                let mut kos: Vec<u64> = game.iter().flat_map(|e| e["kos"].as_array().cloned().unwrap_or_default()).filter(|k| k["side"] == 1 - w).map(|k| k["mon"].as_u64().unwrap()).collect();
                kos.sort_unstable();
                kos.dedup();
                assert_eq!(kos.len(), matches[g].ids[1 - w as usize].len(), "{pilot} game {g}: loser's KOs");
            }
        }
    }

    /// The log, plus each turn's active statuses read before and after it executes.
    struct StatusTruth<'m> {
        log: EventLog<'m>,
        pre: Vec<[[u8; 2]; 2]>,
        changed: usize,
    }

    fn active_statuses(sim: &mut Sim) -> [[u8; 2]; 2] {
        let lanes = active_slots(sim, sim.battle_key);
        let obs = Seat { cpu: 1 };
        [0usize, 1].map(|s| [0usize, 1].map(|l| match lanes[s * 2 + l] {
            EMPTY_LANE => 0,
            i => mon_status_class(sim, obs, sim.battle_key, s as u8, i as usize),
        }))
    }

    impl Observer for StatusTruth<'_> {
        fn before_execute(&mut self, sim: &mut Sim, turn: &Turn) {
            self.pre.push(active_statuses(sim));
            self.log.before_execute(sim, turn);
        }

        fn after_execute(&mut self, sim: &mut Sim, turn: &Turn) {
            let before = *self.pre.last().unwrap();
            let lanes = active_slots(sim, sim.battle_key);
            let obs = Seat { cpu: 1 };
            for s in 0..2 {
                for l in 0..2 {
                    let i = lanes[s * 2 + l];
                    if i != EMPTY_LANE && mon_status_class(sim, obs, sim.battle_key, s as u8, i as usize) != before[s][l] {
                        self.changed += 1;
                    }
                }
            }
            self.log.after_execute(sim, turn);
        }
    }

    /// `before` reports each active's status as it stood before the turn, not after it.
    #[test]
    fn event_log_status_is_pre_turn() {
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let book = crate::roster::address_book();
        let names: HashMap<Address, String> = book.iter().map(|(n, a)| (*a, n.clone())).collect();
        let mut changed = 0;
        for (mode, pilot) in [(BattleMode::Singles, "heuristic"), (BattleMode::Doubles, "doubles-hard")] {
            let p = Pilot::named(pilot);
            for (g, m) in crate::draft::basket(&roster, mode, 6, 0xbeefcafe, 10_000, &[[p; 2]], false).iter().enumerate() {
                let mut t = StatusTruth { log: EventLog::new(m, g, &names), pre: Vec::new(), changed: 0 };
                let out = play(m, &book, &mut t);
                changed += t.changed;
                let text = t.log.finish(&out);
                let turns: Vec<serde_json::Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).filter(|e: &serde_json::Value| e.get("turn").is_some()).collect();
                assert_eq!(turns.len(), t.pre.len(), "{pilot} game {g}: one line per executed turn");
                for (line, pre) in turns.iter().zip(&t.pre) {
                    for e in line["before"].as_array().unwrap() {
                        let (s, l) = (e["side"].as_u64().unwrap() as usize, e["slot"].as_u64().unwrap() as usize);
                        assert_eq!(e["status"].as_u64().unwrap() as u8, pre[s][l], "{pilot} game {g} turn {}: side {s} slot {l}", line["turn"]);
                    }
                }
            }
        }
        assert!(changed > 0, "no status changed mid-turn; the test checks nothing");
    }
}
