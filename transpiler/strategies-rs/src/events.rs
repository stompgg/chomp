//! The turn-by-turn event log behind `bench --events`: an [`Observer`] that writes one JSON line per
//! turn. Per-mon win rates, KO attribution, switch / rest mix, stalls and persona trajectories are
//! all computed from it afterwards (BENCH.md has example one-liners).
//!
//! Schema: one JSON object per line (keys in any order), in game order then turn order. A turn line is written after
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
//!   id) or a rest. A side missing here did not act (a forced-switch turn).
//! - `damage`: every mon whose HP fell during the turn, and by how much (negative = healed).
//! - `kos`: the mons knocked out this turn. `switches`: the actives that changed.
//! - `fields`: the battlefield effects up before the turn, by contract name.
//!
//! Each game ends with a result line, carrying both teams (mon id and max HP per team slot):
//! `{"game":0,"seed":10000,"teams":[[{"mon":10,"max_hp":311,"moves":["Bull Rush",...]},...],[...]],"winner":1,"turns":37}`
//! (`moves`: the four equipped lanes by name, in lane order).
//! `winner` is null on the turn cap. A game that panicked has a single line instead,
//! `{"game":0,"seed":10000,"error":"..."}`.

use std::collections::HashMap;
use std::fmt::Write;

use chomp_engine::Engine;
use chomp_rt::{Address, U256};
use serde_json::{json, Value};

use crate::view::OBS;
use crate::bot::{Action, BattleMode};
use crate::doubles::{active_slots, side_ko_bitmap, EMPTY_LANE};
use crate::game::{play, run_batch, Match, Observer, Outcome, Turn};
use crate::sim::Sim;
use crate::view::{mon_status_class, read_team, MonSnap, NO_OP_INDEX, SWITCH_MOVE_INDEX};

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
    let status = [0usize, 1].map(|s| [0usize, 1].map(|l| match lanes[s * 2 + l] {
        EMPTY_LANE => 0,
        i => mon_status_class(sim, OBS, bk, s as u8, i as usize),
    }));
    Board { mons, ko, actives: [[lanes[0], lanes[1]], [lanes[2], lanes[3]]], status }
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
    pre: Option<(Board, Vec<String>)>,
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
        self.pre = Some((b, fields(sim, self.names)));
    }

    fn after_execute(&mut self, sim: &mut Sim, turn: &Turn) {
        let ((pre, fields), post) = (self.pre.take().expect("before_execute ran"), board(sim));
        let lanes = self.lanes();
        let mut before = Vec::new();
        for side in 0..2 {
            for slot in 0..lanes {
                let i = pre.actives[side][slot];
                let Some(m) = pre.mons[side].get(i as usize).filter(|_| i != EMPTY_LANE) else { continue };
                before.push(json!({"side": side, "slot": slot, "mon": self.mon(side, i), "hp": m.hp, "stamina": m.stamina(),
                                   "status": pre.status[side][slot], "boosted": m.stat_sat_score() > 0.05}));
            }
        }
        let mut actions = Vec::new();
        for side in 0..2 {
            let Some(a) = turn.moves[side] else { continue };
            let mvs = match a {
                Action::Single(m) => vec![m],
                Action::Slots(s) => s.to_vec(),
            };
            for (slot, mv) in mvs.into_iter().enumerate().take(lanes) {
                actions.push(match mv.move_index {
                    SWITCH_MOVE_INDEX => json!({"side": side, "slot": slot, "switch": self.mon(side, mv.extra_data as u32)}),
                    NO_OP_INDEX => json!({"side": side, "slot": slot, "rest": true}),
                    lane => {
                        let i = pre.actives[side][slot] as usize;
                        let word = self.m.teams[side].get(i).and_then(|mon| mon.moves.get(lane as usize)).copied();
                        let name = word.and_then(crate::roster::move_name_of).unwrap_or("?");
                        json!({"side": side, "slot": slot, "move": lane, "name": name})
                    }
                });
            }
        }
        let mut damage = Vec::new();
        let mut kos = Vec::new();
        let mut switches = Vec::new();
        for side in 0..2 {
            for (i, (a, b)) in pre.mons[side].iter().zip(&post.mons[side]).map(|(a, b)| (a.hp, b.hp)).enumerate() {
                if a != b {
                    damage.push(json!({"side": side, "mon": self.mon(side, i as u32), "hp": a - b}));
                }
            }
            let fresh = post.ko[side] & !pre.ko[side];
            kos.extend((0..32).filter(|i| fresh & (1 << i) != 0).map(|i| json!({"side": side, "mon": self.mon(side, i)})));
            for slot in 0..lanes {
                let (a, b) = (pre.actives[side][slot], post.actives[side][slot]);
                if a != b && b != EMPTY_LANE {
                    let from = (a != EMPTY_LANE).then(|| self.mon(side, a));
                    switches.push(json!({"side": side, "slot": slot, "from": from, "to": self.mon(side, b)}));
                }
            }
        }
        let line = json!({
            "game": self.game, "seed": self.m.seed, "mode": if self.m.mode == BattleMode::Singles { "singles" } else { "doubles" },
            "turn": turn.t, "flag": turn.flag, "pilots": self.m.pilots.map(|p| p.name), "before": before, "actions": actions,
            "damage": damage, "kos": kos, "switches": switches, "fields": fields,
        });
        let _ = writeln!(self.out, "{line}");
    }
}

impl EventLog<'_> {
    /// The game's lines, closed by its result line.
    pub fn finish(mut self, out: &Outcome) -> String {
        let hp = self.max_hp.take().unwrap_or_default();
        let team = |s: usize| -> Vec<Value> {
            self.m.ids[s]
                .iter()
                .enumerate()
                .map(|(i, id)| {
                    let moves: Vec<&str> = self.m.teams[s].get(i).map_or(Vec::new(), |mon| mon.moves.iter().map(|w| crate::roster::move_name_of(*w).unwrap_or("?")).collect());
                    json!({"mon": id, "max_hp": hp[s].get(i).copied().unwrap_or(0), "moves": moves})
                })
                .collect()
        };
        let line = json!({"game": self.game, "seed": self.m.seed, "teams": [team(0), team(1)], "winner": out.winner, "turns": out.turns});
        let _ = writeln!(self.out, "{line}");
        self.out
    }
}

/// Play `matches` (game ids from `first_id`) with an event log each: the outcomes in match order
/// (a panicking game is `Err`) and the log text, in game order.
pub fn play_logged(matches: &[Match], first_id: usize, book: &HashMap<String, Address>, threads: usize) -> (Vec<Result<Outcome, String>>, String) {
    let names: HashMap<Address, String> = crate::roster::address_book().into_iter().map(|(n, a)| (a, n)).collect();
    let items: Vec<(usize, &Match)> = matches.iter().enumerate().map(|(i, m)| (first_id + i, m)).collect();
    let recs = run_batch(&items, threads, |&(id, m)| {
        let mut log = EventLog::new(m, id, &names);
        let out = play(m, book, &mut log);
        (out, log.finish(&out))
    });
    let mut text = String::new();
    let outcomes = recs
        .into_iter()
        .zip(&items)
        .map(|(r, &(id, m))| match r {
            Ok((out, lines)) => {
                text.push_str(&lines);
                Ok(out)
            }
            Err(e) => {
                let _ = writeln!(text, "{}", json!({"game": id, "seed": m.seed, "error": e}));
                Err(e)
            }
        })
        .collect();
    (outcomes, text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Pilot;

    /// The log adds up: per game, one turn line per turn played, every line valid JSON, and the
    /// losing side's KOs cover its team.
    #[test]
    fn event_log_is_consistent() {
        let book = crate::testutil::book();
        for (mode, pilot) in [(BattleMode::Singles, "heuristic"), (BattleMode::Doubles, "doubles-hard")] {
            let p = Pilot::named(pilot);
            let matches = crate::testutil::basket(mode, 6, &[[p; 2]], false);
            let (outcomes, text) = play_logged(&matches, 0, book, 2);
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
        [0usize, 1].map(|s| [0usize, 1].map(|l| match lanes[s * 2 + l] {
            EMPTY_LANE => 0,
            i => mon_status_class(sim, OBS, sim.battle_key, s as u8, i as usize),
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
            for s in 0..2 {
                for l in 0..2 {
                    let i = lanes[s * 2 + l];
                    if i != EMPTY_LANE && mon_status_class(sim, OBS, sim.battle_key, s as u8, i as usize) != before[s][l] {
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
        let book = crate::testutil::book();
        let names: HashMap<Address, String> = book.iter().map(|(n, a)| (*a, n.clone())).collect();
        let mut changed = 0;
        for (mode, pilot) in [(BattleMode::Singles, "heuristic"), (BattleMode::Doubles, "doubles-hard")] {
            let p = Pilot::named(pilot);
            for (g, m) in crate::testutil::basket(mode, 6, &[[p; 2]], false).iter().enumerate() {
                let mut t = StatusTruth { log: EventLog::new(m, g, &names), pre: Vec::new(), changed: 0 };
                let out = play(m, book, &mut t);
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
