//! Strength + behaviour of one singles bot, blind, on seat-swapped twin drafts.
//!
//! Every draft is played twice on the same teams and seed with the candidate in each seat. Per
//! opponent it prints the candidate's score with a draft-level CI and, when `--base` is given,
//! the paired difference against the baseline bot on the same drafts. Over all games it prints
//! behaviour stats for the candidate seat: free-turn action mix (attack / status / setup /
//! switch / rest) and its entropy, per-mon action entropy, mean same-class run length, a 2-gram
//! predictability score, the wasted status-move rate (fork-vs-rest, `audit::signature`), stint
//! length, the play-style tells (setup on entry, switching while boosted, resting or switching
//! while an attack is affordable, priority finishers), style-layer counters and ms per decision.
//!
//!   humanlab --cand sweeper --base search-shipped --opps search-shipped,greedy --games 500 --peek
//!   humanlab --cand alchemist --base search-shipped --team alchemist --games 500 --peek --no-audit
//!
//!   humanlab --coverage --games 2000            # share of drafted teams each persona supports
//!   humanlab --cand clockwork --base search-shipped --team drafted:clockwork --games 500 --peek
//!
//! `--team drafted:PERSONA` keeps drafts whose p1 team fills one of the persona's plans and seats
//! that team for the pilots under test (the opponent keeps the draft's p0 team).
//! `--team set:PERSONA` seats a different role-filling team per draft (`arena::role_team`: random
//! distinct mons, loadouts of any 4 catalog moves chosen to fill the persona's plans).
//! `--coverage` also lists the plans each authored CPU team (`script/cpu-teams.json`) supports.
//! `--team NAME|SPEC` seats a fixed team (`arena::fixed_team`) for the pilots under test; every
//! opponent keeps its drafted team across the seat swap. With `--base`, the baseline's play
//! profile prints next to the candidate's, and plan telemetry prints for plan personas.

use std::collections::HashMap;
use std::path::PathBuf;

use chomp_engine::Engine;
use chomp_rt::{B256, U256};
use chomp_engine::Structs::Mon;
use chomp_strategies::arena::{build_specs_full, fixed_team, role_team, seat_fixed_team, FixedTeam};
use chomp_strategies::jsrng::derive;
use chomp_strategies::audit::signature;
use chomp_strategies::bots;
use chomp_strategies::game::{play_game_hooked, run_batch_indexed, GameSpec};
use chomp_strategies::evaluator::stat_sat_score;
use chomp_strategies::persona::{setup_lane, take_decide_time, take_first_dev, take_stats, StyleStats};
use chomp_strategies::plans::{
    chrono_elapsed, crit_window, mon_effect, read_field, take_plan_stats, Lanes, PlanStats, CAUSES, PERSONAS, PLANS,
};
use chomp_strategies::shared::{build_damage_calc_context, estimate_damage_meta};
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::sim::{Field, HypoMove, Sim};
use chomp_strategies::view::{
    active_mon_indices, decode_meta, ko_bitmap, mon_current_hp, mon_current_stamina, mon_skip_turn, move_slot,
    slot_is_damaging, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX,
};

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}
fn arg_u(args: &[String], flag: &str, def: u64) -> u64 {
    arg(args, flag).and_then(|v| v.parse().ok()).unwrap_or(def)
}

const OBS: Seat = Seat { cpu: 1 };
const ATTACK: usize = 0;
const STATUS: usize = 1; // non-damaging, not the mon's curated setup move
const SETUP: usize = 2;
const SWITCH: usize = 3;
const REST: usize = 4;
/// Plan pieces whose use rates the play profile reports.
const PLAN_MOVES: [&str; 21] = [
    "Chill Out", "Wither Away", "Deep Freeze", "Grave Affliction", "Pistol Squat", "Invoke Taboo", "Somniphobia",
    "Hard Reset", "Rock Pull", "Summon Storm", "Cloud Strike", "Dual Shock", "Mega Star Blast", "Chain Expansion",
    "Round Trip", "Hit And Dip", "Chronoffense", "Nine Nine Nine", "Unbounded Strike", "Renormalize", "Eternal Grudge",
];

fn team_lanes(team: &[Mon]) -> Vec<Lanes> {
    team.iter()
        .map(|m| {
            let mut l = [None; 4];
            for (i, w) in m.moves.iter().take(4).enumerate() {
                l[i] = roster::move_name_of(*w);
            }
            l
        })
        .collect()
}
const CLASSES: [&str; 5] = ["attack", "status", "setup", "switch", "rest"];
/// Player-visible tell events tracked per game for noticeability (plus the first deviation from Hell).
const NOTICE: [&str; 7] = ["setup-entry", "prio-KO", "stay-low", "boosted-stay", "cash-in", "trap", "deviation"];
const N_NOTICE: usize = NOTICE.len();
const NOTICE_WINDOW: u32 = 5;

/// Per event kind: games with it, games with it within the first `NOTICE_WINDOW` free turns, and
/// the sum of the 1-based free-turn index of its first occurrence.
#[derive(Default, Clone, Copy)]
struct Notice {
    any: [u64; N_NOTICE],
    early: [u64; N_NOTICE],
    first_sum: [u64; N_NOTICE],
    /// Games with any persona-relevant event (all kinds but deviation) in the window.
    early_any: u64,
}

impl Notice {
    fn add(&mut self, o: &Notice) {
        for i in 0..N_NOTICE {
            self.any[i] += o.any[i];
            self.early[i] += o.early[i];
            self.first_sum[i] += o.first_sum[i];
        }
        self.early_any += o.early_any;
    }
    fn record(&mut self, first: &[u32; N_NOTICE]) {
        for i in 0..N_NOTICE {
            if first[i] > 0 {
                self.any[i] += 1;
                self.early[i] += (first[i] <= NOTICE_WINDOW) as u64;
                self.first_sum[i] += first[i] as u64;
            }
        }
        self.early_any += first[..N_NOTICE - 1].iter().any(|&f| f > 0 && f <= NOTICE_WINDOW) as u64;
    }
}

#[derive(Default, Clone)]
struct Beh {
    free_turns: u64,
    class: [u64; 5],
    /// (mon id) -> counts over [slot0..3, switch, rest]
    per_mon: HashMap<u32, [u64; 6]>,
    /// Free-turn class sequence with context (own hp bucket) for the 2-gram model.
    seqs: Vec<Vec<(u8, u8)>>,
    status_uses: u64,
    status_wasted: u64,
    /// Wasted AND resting would have kept more stamina (the blunder count).
    costly: u64,
    setup_uses: u64,
    setup_wasted: u64,
    /// (mon id, lane) -> (uses, wasted) for non-damaging moves.
    waste_by_move: HashMap<(u32, u8), (u64, u64)>,
    tells: Tells,
    notice: Notice,
    plan_tells: PlanTells,
    style: StyleStats,
    plan: PlanStats,
    /// Search-bot decisions on the candidate's thread and their wall time (vs a non-search
    /// opponent this is the candidate's own cost).
    decide_n: u64,
    decide_t: std::time::Duration,
    turns: u64,
    games: u64,
    /// Turn-by-turn narration (`--narrate`), never aggregated.
    log: String,
}

impl Beh {
    fn add(&mut self, o: &Beh) {
        self.free_turns += o.free_turns;
        for i in 0..5 {
            self.class[i] += o.class[i];
        }
        for (k, v) in &o.per_mon {
            let e = self.per_mon.entry(*k).or_default();
            for i in 0..6 {
                e[i] += v[i];
            }
        }
        self.seqs.extend(o.seqs.iter().cloned());
        self.status_uses += o.status_uses;
        self.status_wasted += o.status_wasted;
        self.costly += o.costly;
        self.setup_uses += o.setup_uses;
        self.setup_wasted += o.setup_wasted;
        for (k, v) in &o.waste_by_move {
            let e = self.waste_by_move.entry(*k).or_default();
            e.0 += v.0;
            e.1 += v.1;
        }
        self.tells.add(&o.tells);
        self.notice.add(&o.notice);
        self.plan_tells.add(&o.plan_tells);
        self.plan.add(&o.plan);
        let (a, b) = (&mut self.style, &o.style);
        a.decisions += b.decisions;
        a.tooled += b.tooled;
        a.deviations += b.deviations;
        a.hell_forbidden += b.hell_forbidden;
        a.overrides += b.overrides;
        a.extra_deepens += b.extra_deepens;
        a.cash_hell += b.cash_hell;
        a.cash_avail += b.cash_avail;
        a.cash_taken += b.cash_taken;
        self.decide_n += o.decide_n;
        self.decide_t += o.decide_t;
        self.turns += o.turns;
        self.games += o.games;
    }
}

/// Play-style tells, candidate seat, free turns only.
#[derive(Default, Clone, Copy)]
struct Tells {
    /// Stints (own active, consecutive turns in front) with at least one free turn.
    stints: u64,
    /// ... whose mon has a curated setup move; ... that set up on their first free turn.
    setup_stints: u64,
    setup_first: u64,
    /// Free turns with the own active boosted; ... that switched out.
    boosted: u64,
    boosted_switch: u64,
    /// Free turns with an affordable attack; ... that rested; ... that switched.
    able: u64,
    able_rest: u64,
    able_switch: u64,
    /// Free turns where an affordable priority attack would KO (estimate); ... that used one.
    prio_ko: u64,
    prio_ko_taken: u64,
    /// Attack turns with two or more affordable attacks; ... that took the highest estimate.
    attack_choice: u64,
    attack_max: u64,
}

impl Tells {
    fn add(&mut self, o: &Tells) {
        self.stints += o.stints;
        self.setup_stints += o.setup_stints;
        self.setup_first += o.setup_first;
        self.boosted += o.boosted;
        self.boosted_switch += o.boosted_switch;
        self.able += o.able;
        self.able_rest += o.able_rest;
        self.able_switch += o.able_switch;
        self.prio_ko += o.prio_ko;
        self.prio_ko_taken += o.prio_ko_taken;
        self.attack_choice += o.attack_choice;
        self.attack_max += o.attack_max;
    }
}

/// Plan tells, candidate seat: free-turn move uses by name, cash-ins and trap hits.
#[derive(Default, Clone)]
struct PlanTells {
    names: HashMap<&'static str, u64>,
    /// Deep Freeze on a frostbitten target / Grave Affliction on a statused target; ... whose
    /// status appeared while a different own mon was in front.
    cash: u64,
    cash_cross: u64,
    /// Invoke Taboo landed on a mon that did not switch; ... that mon then reused the move.
    taboo_set: u64,
    taboo_hit: u64,
    /// Somniphobia / Hard Reset used; ... the opponent rested within 4 turns.
    rest_set: u64,
    rest_hit: u64,
    /// Rock Pull used; ... into a switch.
    pull: u64,
    pull_hit: u64,
    /// Field / charge tells by key (see `play`).
    ext: HashMap<&'static str, i64>,
}

impl PlanTells {
    fn add(&mut self, o: &PlanTells) {
        for (k, v) in &o.names {
            *self.names.entry(k).or_default() += v;
        }
        self.cash += o.cash;
        self.cash_cross += o.cash_cross;
        self.taboo_set += o.taboo_set;
        self.taboo_hit += o.taboo_hit;
        self.rest_set += o.rest_set;
        self.rest_hit += o.rest_hit;
        self.pull += o.pull;
        self.pull_hit += o.pull_hit;
        for (k, v) in &o.ext {
            *self.ext.entry(k).or_default() += v;
        }
    }
}

fn status_of(sim: &mut Sim, bk: B256, phys: usize, mon: usize) -> u8 {
    u64::try_from(Engine::getMonStatusClass(&mut sim.world, bk, U256::from(phys as u64), U256::from(mon as u64))).unwrap_or(0) as u8
}

fn entropy(c: &[u64]) -> f64 {
    let n: u64 = c.iter().sum();
    if n == 0 {
        return 0.0;
    }
    c.iter().filter(|&&x| x > 0).map(|&x| {
        let p = x as f64 / n as f64;
        -p * p.log2()
    }).sum()
}

/// Was the regular move `mv` a no-op for `side` this turn (same outcome as resting)?
/// Returns (wasted, costly): costly = resting would also have kept more stamina.
fn wasted(sim: &mut Sim, side: usize, mv: HypoMove, opp: Option<HypoMove>, vp: u8, active: usize) -> (bool, bool) {
    let fork = |sim: &mut Sim, m: HypoMove| {
        let mut ms = [None, None];
        ms[side] = Some(m);
        ms[1 - side] = opp;
        sim.apply_hypothetical(ms[0], ms[1])
    };
    let skip = Some((vp, active));
    let fa = fork(sim, mv);
    let sa = signature(sim, fa, skip);
    let sta_a = mon_current_stamina(sim, OBS, fa, vp, active);
    let died = ko_bitmap(sim, OBS, fa, vp) & (1u32 << active) != 0;
    sim.dispose_fork(fa);
    let fb = fork(sim, HypoMove { move_index: NO_OP_INDEX, salt: mv.salt, extra_data: 0 });
    let sb = signature(sim, fb, skip);
    let sta_b = mon_current_stamina(sim, OBS, fb, vp, active);
    sim.dispose_fork(fb);
    let w = sa == sb && !died;
    (w, w && sta_b > sta_a)
}

fn play(
    spec: &GameSpec, cand_seat: usize, book: &HashMap<String, chomp_rt::Address>, audit: bool,
    narr: Option<&roster::Roster>,
) -> (Option<u8>, Beh) {
    let _ = take_stats();
    let _ = take_plan_stats();
    let _ = take_decide_time();
    let _ = take_first_dev();
    let mut first = [0u32; N_NOTICE];
    let mut free_i = 0u32;
    let mut pending = [false; N_NOTICE];
    let mut beh = Beh { games: 1, ..Default::default() };
    let mut seq: Vec<(u8, u8)> = Vec::new();
    let (mut stint, mut stint_first): (Option<usize>, bool) = (None, false);
    let ids = if cand_seat == 0 { spec.p0_ids.clone() } else { spec.p1_ids.clone() };
    // Plan-tell state: status source per opposing mon, the pending taboo / rest trap.
    let opp_phys = 1 - cand_seat;
    let mut src: Vec<Option<usize>> = vec![None; 8];
    let mut prev_status = [0u8; 8];
    let mut prev_active: Option<usize> = None;
    let mut taboo: Option<(usize, u8)> = None;
    let mut rest_until: Option<u32> = None;
    let cseat = Seat { cpu: cand_seat as u8 };
    // HP sums (own, opposing) before a turn that ends with an own storm tick / before every turn.
    let mut storm_prev: Option<(i64, i64)> = None;
    let mut all_prev: Option<(i64, i64)> = None;
    let mut ko_prev = 0u32;
    let mut chain_prev = 0i64;
    let out = play_game_hooked(spec, book, false, |sim, t, moves, salts| {
        let bk: B256 = sim.battle_key;
        let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag;
        beh.turns += 1;
        if let Some(r) = narr {
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            let mut side = |phys: usize| {
                let (act, vp, ids) = if phys == 0 { (a0, 0u8, &spec.p0_ids) } else { (a1, 1u8, &spec.p1_ids) };
                let id = ids.get(act).copied().unwrap_or(0);
                let max = chomp_strategies::view::mon_max_hp(sim, OBS, bk, vp, act).max(1);
                let hp = mon_current_hp(sim, OBS, bk, vp, act);
                let sta = mon_current_stamina(sim, OBS, bk, vp, act);
                let boost = if stat_sat_score(sim, OBS, bk, vp, act) > 0.05 { "+" } else { "" };
                let st = status_of(sim, bk, phys, act);
                let act_s = match moves[phys] {
                    None => "-".to_string(),
                    Some(m) if m.move_index == SWITCH_MOVE_INDEX => {
                        format!("switch->{}", r.mon_name(ids.get(m.extra_data as usize).copied().unwrap_or(0)))
                    }
                    Some(m) if m.move_index == NO_OP_INDEX => "rest".to_string(),
                    Some(m) => move_slot(sim, OBS, bk, vp, act, m.move_index as usize)
                        .and_then(roster::move_name_of)
                        .unwrap_or("?")
                        .to_string(),
                };
                format!("{}{boost}({}% s{sta}{}) {act_s}", r.mon_name(id), hp * 100 / max, if st != 0 { format!(" st{st}") } else { String::new() })
            };
            let me = side(cand_seat);
            let op = side(1 - cand_seat);
            beh.log.push_str(&format!("  T{t:<2} CPU {me:<44} | P {op}\n"));
        }
        {
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            let (me, opp) = if cand_seat == 0 { (a0, a1) } else { (a1, a0) };
            let n_opp = if cand_seat == 0 { spec.p1_team.len() } else { spec.p0_team.len() };
            for m in 0..n_opp.min(8) {
                let st = status_of(sim, bk, opp_phys, m);
                if st != prev_status[m] {
                    src[m] = if st == 0 { None } else { prev_active };
                    prev_status[m] = st;
                }
            }
            prev_active = Some(me);
            let field = read_field(sim, cseat, bk);
            let turn = chomp_strategies::view::turn_id(sim, bk);
            let (own_sum, opp_sum) = {
                let v = chomp_strategies::view::capture_view(sim, cseat, bk);
                (v.p1.iter().map(|m| m.hp.max(0)).sum::<i64>(), v.p0.iter().map(|m| m.hp.max(0)).sum::<i64>())
            };
            let ko_now = ko_bitmap(sim, cseat, bk, 1);
            {
                let ext = &mut beh.plan_tells.ext;
                if let Some(p) = storm_prev.take() {
                    *ext.entry("storm-turns").or_default() += 1;
                    *ext.entry("storm-hpdiff").or_default() += (p.1 - opp_sum) - (p.0 - own_sum);
                }
                if let Some(p) = all_prev.take() {
                    *ext.entry("all-turns").or_default() += 1;
                    *ext.entry("all-hpdiff").or_default() += (p.1 - opp_sum) - (p.0 - own_sum);
                }
                if field.storm.is_some_and(|s| s.0 == 1) {
                    storm_prev = Some((own_sum, opp_sum));
                }
                all_prev = Some((own_sum, opp_sum));
                *ext.entry("revive").or_default() += (ko_prev & !ko_now).count_ones() as i64;
                ko_prev = ko_now;
                let chain_now = field.chain.filter(|c| c.0 == 1).map_or(0, |c| c.1 as i64);
                if chain_prev > chain_now {
                    *ext.entry("chain-charges-used").or_default() += chain_prev - chain_now;
                }
                chain_prev = chain_now;
            }
            let pt = &mut beh.plan_tells;
            let om = moves[opp_phys];
            if let Some((m, lane)) = taboo {
                match om {
                    Some(o) if opp == m && o.move_index == lane => {
                        pt.taboo_hit += 1;
                        taboo = None;
                    }
                    _ if opp != m => taboo = None,
                    _ => {}
                }
            }
            if let Some(until) = rest_until {
                if om.is_some_and(|o| o.move_index == NO_OP_INDEX) && t <= until {
                    pt.rest_hit += 1;
                    rest_until = None;
                } else if t > until {
                    rest_until = None;
                }
            }
            if let (Some(mv), true) = (moves[cand_seat], flag == 2) {
                let vp = if cand_seat == 0 { 0u8 } else { 1u8 };
                let name = match mv.move_index {
                    SWITCH_MOVE_INDEX => Some("switch"),
                    NO_OP_INDEX => Some("rest"),
                    i => move_slot(sim, OBS, bk, vp, me, i as usize).and_then(roster::move_name_of),
                };
                if let Some(n) = name {
                    *pt.names.entry(n).or_default() += 1;
                    let mut tell = |k: &'static str, v: i64| *pt.ext.entry(k).or_default() += v;
                    let dmg = mv.move_index < 4
                        && move_slot(sim, OBS, bk, vp, me, mv.move_index as usize).is_some_and(|w| slot_is_damaging(sim, bk, w));
                    if dmg && crit_window(sim, cseat, bk, 1, turn) {
                        tell("nines-crit-hit", 1);
                    }
                    let chain_up = field.chain.is_some_and(|c| c.0 == 1);
                    match n {
                        "Cloud Strike" => tell(if field.storm.is_some_and(|s| s.0 == 1) { "cs-in-storm" } else { "cs-plain" }, 1),
                        "Mega Star Blast" => tell(if field.overclock[1] > 0 { "msb-overclocked" } else { "msb-plain" }, 1),
                        "Pistol Squat" | "Round Trip" | "Hit And Dip" | "switch" if chain_up => tell("chain-pivot", 1),
                        "Chronoffense" => match chrono_elapsed(sim, cseat, bk, 1, me, turn) {
                            None => tell("chrono-anchor", 1),
                            Some(t) => {
                                tell("chrono-release", 1);
                                tell("chrono-elapsed", t as i64);
                                if t >= 4 {
                                    tell("chrono-release-4+", 1);
                                }
                            }
                        },
                        "Unbounded Strike" => {
                            let lvl = mon_effect(sim, cseat, bk, 1, me, roster::addr_of("Baselight"))
                                .map_or(0, |d| chomp_rt::b256_to_u256(d).wrapping_to::<u64>() & 0xff);
                            tell(if lvl >= 3 { "us-empowered" } else { "us-plain" }, 1);
                        }
                        "Eternal Grudge" => {
                            let ready = mon_effect(sim, cseat, bk, 1, me, roster::addr_of("RiseFromTheGrave")).is_some();
                            tell(if ready { "grudge-will-rise" } else { "grudge-final" }, 1);
                        }
                        _ => {}
                    }
                    let ost = prev_status[opp.min(7)];
                    match n {
                        "Deep Freeze" if ost == 2 => {
                            pending[4] = true;
                            pt.cash += 1;
                            pt.cash_cross += (src[opp.min(7)] != Some(me)) as u64;
                        }
                        "Grave Affliction" if ost != 0 && ost != 6 => {
                            pending[4] = true;
                            pt.cash += 1;
                            pt.cash_cross += (src[opp.min(7)] != Some(me)) as u64;
                        }
                        "Invoke Taboo" => {
                            pending[5] = true;
                            if let Some(o) = om.filter(|o| o.move_index < 4) {
                                pt.taboo_set += 1;
                                taboo = Some((opp, o.move_index));
                            }
                        }
                        "Somniphobia" | "Hard Reset" => {
                            pending[5] |= n == "Hard Reset"; // Somniphobia is ordinary Hell play, not a trap tell
                            pt.rest_set += 1;
                            rest_until = Some(t + 4);
                        }
                        "Rock Pull" => {
                            pending[5] = true;
                            pt.pull += 1;
                            pt.pull_hit += om.is_some_and(|o| o.move_index == SWITCH_MOVE_INDEX) as u64;
                        }
                        _ => {}
                    }
                }
            }
        }
        let Some(mv) = moves[cand_seat] else { return };
        if flag != 2 || chomp_strategies::view::turn_id(sim, bk) == 0 {
            return; // forced replacement or lead pick: not a play-style choice
        }
        let (a0, a1) = active_mon_indices(sim, OBS, bk);
        let (active, vp) = if cand_seat == 0 { (a0, 0u8) } else { (a1, 1u8) };
        let id = ids.get(active).copied().unwrap_or(0);
        let hp_bucket = {
            let max = chomp_strategies::view::mon_max_hp(sim, OBS, bk, vp, active).max(1);
            let hp = chomp_strategies::view::mon_current_hp(sim, OBS, bk, vp, active);
            ((hp * 3 / max).clamp(0, 2)) as u8
        };
        beh.free_turns += 1;
        free_i += 1;
        let mut events = std::mem::take(&mut pending);
        let lane = match mv.move_index {
            i if i < 4 => i as usize,
            i if i == SWITCH_MOVE_INDEX => 4,
            _ => 5,
        };
        beh.per_mon.entry(id).or_default()[lane] += 1;
        let setup = setup_lane(&(0..4).map(|i| move_slot(sim, OBS, bk, vp, active, i)).collect::<Vec<_>>());
        let class = if mv.move_index == SWITCH_MOVE_INDEX {
            SWITCH
        } else if mv.move_index >= 4 {
            REST
        } else {
            let dmg = move_slot(sim, OBS, bk, vp, active, mv.move_index as usize)
                .map(|w| slot_is_damaging(sim, bk, w))
                .unwrap_or(false);
            if dmg {
                ATTACK
            } else if setup == Some(mv.move_index as usize) {
                SETUP
            } else {
                STATUS
            }
        };
        beh.class[class] += 1;
        // Stints and tells.
        if stint != Some(active) {
            stint = Some(active);
            stint_first = true;
            beh.tells.stints += 1;
        }
        let t = &mut beh.tells;
        if stint_first && setup.is_some() {
            t.setup_stints += 1;
            t.setup_first += (class == SETUP) as u64;
            events[0] |= class == SETUP;
        }
        stint_first = false;
        if stat_sat_score(sim, OBS, bk, vp, active) > 0.05 {
            t.boosted += 1;
            t.boosted_switch += (class == SWITCH) as u64;
            events[3] |= class == ATTACK;
        }
        {
            let max = chomp_strategies::view::mon_max_hp(sim, OBS, bk, vp, active).max(1);
            let hp = mon_current_hp(sim, OBS, bk, vp, active);
            let ko = ko_bitmap(sim, OBS, bk, vp);
            let bench = (0..ids.len()).any(|m| m != active && ko & (1u32 << m) == 0);
            events[2] |= hp * 3 <= max && bench && class == ATTACK;
        }
        // Affordable attacks: (lane, damage estimate, priority, KO) against the opposing active.
        let opp_active = if cand_seat == 0 { a1 } else { a0 };
        let stamina = mon_current_stamina(sim, OBS, bk, vp, active);
        let opp_hp = mon_current_hp(sim, OBS, bk, 1 - vp, opp_active);
        let mut dctx = build_damage_calc_context(sim, OBS, bk, vp, active, 1 - vp, opp_active);
        let mut attacks: Vec<(u8, i64, bool)> = Vec::new();
        for lane in 0..4u8 {
            let Some(slot) = move_slot(sim, OBS, bk, vp, active, lane as usize) else { break };
            if !slot_is_damaging(sim, bk, slot) {
                continue;
            }
            let meta = decode_meta(sim, OBS, bk, vp, active, slot);
            if meta.stamina as i64 > stamina {
                continue;
            }
            attacks.push((lane, estimate_damage_meta(&mut dctx, &meta), meta.priority > 3));
        }
        if !attacks.is_empty() {
            t.able += 1;
            t.able_rest += (class == REST) as u64;
            t.able_switch += (class == SWITCH) as u64;
        }
        if attacks.iter().any(|&(_, d, p)| p && d >= opp_hp) {
            t.prio_ko += 1;
            let took = attacks.iter().any(|&(l, d, p)| p && d >= opp_hp && l == mv.move_index);
            t.prio_ko_taken += took as u64;
            events[1] |= took;
        }
        for (k, e) in events.iter().enumerate() {
            if *e && first[k] == 0 {
                first[k] = free_i;
            }
        }
        if class == ATTACK && attacks.len() >= 2 {
            let max = attacks.iter().map(|a| a.1).max().unwrap_or(0);
            t.attack_choice += 1;
            t.attack_max += attacks.iter().any(|&(l, d, _)| l == mv.move_index && d >= max) as u64;
        }
        seq.push((class as u8, hp_bucket));
        if audit && (class == STATUS || class == SETUP) {
            let status = u64::try_from(Engine::getMonStatusClass(&mut sim.world, bk, U256::from(cand_seat as u64), U256::from(active as u64))).unwrap_or(0);
            let asleep = mon_skip_turn(sim, OBS, bk, vp, active) || status == 3 || status == 5;
            if !asleep {
                let setup = class == SETUP;
                if setup { beh.setup_uses += 1 } else { beh.status_uses += 1 }
                let opp = moves[1 - cand_seat]
                    .map(|o| HypoMove { move_index: o.move_index, salt: salts[1 - cand_seat], extra_data: o.extra_data });
                let m = HypoMove { move_index: mv.move_index, salt: salts[cand_seat], extra_data: mv.extra_data };
                let (w, costly) = wasted(sim, cand_seat, m, opp, vp, active);
                beh.costly += costly as u64;
                let e = beh.waste_by_move.entry((id, mv.move_index)).or_default();
                e.0 += 1;
                e.1 += w as u64;
                if w && std::env::var("HL_DEBUG").is_ok() {
                    let (o0, o1) = active_mon_indices(sim, OBS, bk);
                    let oact = if cand_seat == 0 { o1 } else { o0 };
                    let oids = if cand_seat == 0 { &spec.p1_ids } else { &spec.p0_ids };
                    let ostat = u64::try_from(Engine::getMonStatusClass(&mut sim.world, bk, U256::from(1 - cand_seat as u64), U256::from(oact as u64))).unwrap_or(0);
                    let st = mon_current_stamina(sim, OBS, bk, vp, active);
                    eprintln!("WASTE mon={id} lane={} opp_mon={} opp_status={ostat} opp_move={:?} my_stamina={st}", mv.move_index, oids.get(oact).copied().unwrap_or(0), moves[1 - cand_seat].map(|m| (m.move_index, m.extra_data)));
                }
                if w {
                    if setup { beh.setup_wasted += 1 } else { beh.status_wasted += 1 }
                }
            }
        }
    });
    beh.seqs.push(seq);
    first[N_NOTICE - 1] = take_first_dev().1;
    beh.notice.record(&first);
    beh.style = take_stats();
    beh.plan = take_plan_stats();
    (beh.decide_n, beh.decide_t) = take_decide_time();
    (out.winner_seat, beh)
}

/// How often a drafted team carries each persona's tools (both teams of every draft).
fn coverage(templates: &[GameSpec]) {
    const PRIO: [&str; 3] = ["Mega Star Blast", "Sneak Attack", "Old Vengeance"];
    let (mut n, mut s1, mut s2, mut s3, mut prio, mut freeze, mut grave, mut alch, mut taboo, mut reset, mut trick) =
        (0u32, 0u32, 0u32, 0u32, 0u32, 0u32, 0u32, 0u32, 0u32, 0u32, 0u32);
    for t in templates {
        for (ids, mons) in [(&t.p0_ids, &t.p0_team), (&t.p1_ids, &t.p1_team)] {
            n += 1;
            let _ = ids;
            let setups = mons.iter().filter(|m| setup_lane(&m.moves.iter().map(|w| Some(*w)).collect::<Vec<_>>()).is_some()).count();
            s1 += (setups >= 1) as u32;
            s2 += (setups >= 2) as u32;
            s3 += (setups >= 3) as u32;
            let names: Vec<&str> = mons.iter().flat_map(|m| m.moves.iter().filter_map(|w| roster::move_name_of(*w))).collect();
            let has = |x: &str| names.contains(&x);
            prio += PRIO.iter().any(|p| has(p)) as u32;
            freeze += has("Deep Freeze") as u32;
            grave += has("Grave Affliction") as u32;
            alch += (has("Deep Freeze") || has("Grave Affliction")) as u32;
            taboo += has("Invoke Taboo") as u32;
            reset += has("Hard Reset") as u32;
            trick += (has("Invoke Taboo") || has("Hard Reset")) as u32;
        }
    }
    let p = |x: u32| 100.0 * x as f64 / n.max(1) as f64;
    let roles: Vec<String> = PERSONAS
        .iter()
        .map(|(pp, name)| {
            let k = templates
                .iter()
                .flat_map(|t| [&t.p0_team, &t.p1_team])
                .filter(|team| !pp.support(&team_lanes(team), false).is_empty())
                .count() as u32;
            format!("{name} {:.0}%", p(k))
        })
        .collect();
    println!("# role-based plan support over {n} drafted teams: {}", roles.join(", "));
    println!(
        "# coverage over {n} drafted teams: curated-setup mons >=1 {:.0}% >=2 {:.0}% >=3 {:.0}%; priority attack {:.0}%; Alchemist cash-in piece {:.0}% (Deep Freeze {:.0}%, Grave Affliction {:.0}%); Trickster trap piece {:.0}% (Invoke Taboo {:.0}%, Hard Reset {:.0}%)",
        p(s1), p(s2), p(s3), p(prio), p(alch), p(freeze), p(grave), p(trick), p(taboo), p(reset)
    );
}

fn report(label: &str, b: &Beh, roster: &roster::Roster, wall: f64) {
    let ft = b.free_turns.max(1) as f64;
    println!("\n# behaviour of {label} over {} games ({} free turns, {:.1} turns/game, wall {:.0}s)", b.games, b.free_turns, b.turns as f64 / b.games.max(1) as f64, wall);
    let mix: Vec<String> = CLASSES.iter().enumerate().map(|(i, n)| format!("{n} {:.1}%", 100.0 * b.class[i] as f64 / ft)).collect();
    println!("mix: {}", mix.join(", "));
    println!("class entropy: {:.3} bits", entropy(&b.class));
    let (mut ew, mut en) = (0.0, 0.0);
    for v in b.per_mon.values() {
        let n: u64 = v.iter().sum();
        ew += entropy(v) * n as f64;
        en += n as f64;
    }
    println!("per-mon action entropy (6 lanes, turn-weighted): {:.3} bits", ew / en.max(1.0));
    // Mean run length of the same action class; 2-gram predictability (context = prev class, hp bucket).
    let (mut runs, mut run_n) = (0u64, 0u64);
    let mut counts: HashMap<(u8, u8), [u64; 5]> = HashMap::new();
    let (mut hits, mut preds) = (0u64, 0u64);
    for s in &b.seqs {
        let mut prev: Option<u8> = None;
        for &(c, hb) in s {
            if prev != Some(c) {
                runs += 1;
            }
            run_n += 1;
            if let Some(p) = prev {
                let e = counts.entry((p, hb)).or_default();
                if e.iter().sum::<u64>() > 0 {
                    let guess = (0..5).max_by_key(|&i| (e[i], 5 - i)).unwrap();
                    hits += (guess == c as usize) as u64;
                    preds += 1;
                }
                e[c as usize] += 1;
            }
            prev = Some(c);
        }
    }
    println!("mean same-class run length: {:.2}", run_n as f64 / runs.max(1) as f64);
    println!("2-gram predictability (online, prev class + hp bucket): {:.1}%", 100.0 * hits as f64 / preds.max(1) as f64);
    println!(
        "wasted (fork-vs-rest): setup {:.1}% of {} uses, other status {:.1}% of {} uses; {:.2}% of free turns; COSTLY (stamina-burning no-op) {:.2}% of free turns",
        100.0 * b.setup_wasted as f64 / b.setup_uses.max(1) as f64,
        b.setup_uses,
        100.0 * b.status_wasted as f64 / b.status_uses.max(1) as f64,
        b.status_uses,
        100.0 * (b.setup_wasted + b.status_wasted) as f64 / ft,
        100.0 * b.costly as f64 / ft
    );
    let mut wm: Vec<_> = b.waste_by_move.iter().filter(|(_, v)| v.1 > 0).collect();
    wm.sort_by(|a, b| b.1 .1.cmp(&a.1 .1));
    let top: Vec<String> = wm
        .iter()
        .take(5)
        .map(|((id, lane), (u, w))| format!("{}/{} {}/{}", roster.mon_name(*id), roster.move_name(*id, *lane), w, u))
        .collect();
    println!("  most-wasted (wasted/uses): {}", top.join("; "));
    println!("mean stint length (free turns per stint): {:.2}", b.free_turns as f64 / b.tells.stints.max(1) as f64);
    let t = &b.tells;
    let pct = |a: u64, n: u64| 100.0 * a as f64 / n.max(1) as f64;
    println!(
        "tells: setup on entry {:.1}% of {} setup-mon stints; switch while boosted {:.1}% of {} turns; rest while able {:.1}% / switch while able {:.1}% of {} turns; priority KO taken {:.1}% of {} chances; max-damage attack {:.1}% of {} attack choices",
        pct(t.setup_first, t.setup_stints), t.setup_stints,
        pct(t.boosted_switch, t.boosted), t.boosted,
        pct(t.able_rest, t.able), pct(t.able_switch, t.able), t.able,
        pct(t.prio_ko_taken, t.prio_ko), t.prio_ko,
        pct(t.attack_max, t.attack_choice), t.attack_choice
    );
    let st = &b.style;
    if st.decisions > 0 {
        println!(
            "style: tools on {:.1}% of {} free decisions; deviates from Hell {:.1}%; Hell pick forbidden {:.1}% (C override {:.1}%); extra deepened rows {:.2}/decision",
            pct(st.tooled, st.decisions), st.decisions,
            pct(st.deviations, st.decisions),
            pct(st.hell_forbidden, st.decisions), pct(st.overrides, st.decisions),
            st.extra_deepens as f64 / st.decisions as f64
        );
        if st.cash_hell + st.cash_avail > 0 {
            println!(
                "cash-ins: Hell's pick already one {:.1}%; another offered {:.1}%, taken {:.1}% of free decisions",
                pct(st.cash_hell, st.decisions), pct(st.cash_avail, st.decisions), pct(st.cash_taken, st.decisions)
            );
        }
    }
    if b.decide_n > 0 {
        println!(
            "cost: {:.3} ms per search-bot decision on the candidate's thread ({} decisions)",
            b.decide_t.as_secs_f64() * 1000.0 / b.decide_n as f64,
            b.decide_n
        );
    }
    let n = &b.notice;
    let g = b.games.max(1) as f64;
    let ev: Vec<String> = NOTICE
        .iter()
        .enumerate()
        .map(|(i, k)| {
            format!(
                "{k} {:.0}%/{:.0}% (first @{:.1})",
                100.0 * n.early[i] as f64 / g,
                100.0 * n.any[i] as f64 / g,
                n.first_sum[i] as f64 / n.any[i].max(1) as f64
            )
        })
        .collect();
    println!("notice (games with event in first {NOTICE_WINDOW} free turns / at all, mean first free turn): {}", ev.join("; "));
    println!("notice: any tell event in first {NOTICE_WINDOW} free turns in {:.0}% of games", 100.0 * n.early_any as f64 / g);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let drafts = arg_u(&args, "--games", 300) as usize;
    let wseed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads = arg_u(&args, "--threads", 2) as usize;
    let audit = !args.iter().any(|a| a == "--no-audit");
    // The pilots under test see the opponent's revealed move (production CPUs peek); opponents never do.
    let peek = args.iter().any(|a| a == "--peek");
    // The opponent sees the pilot's reveal instead (pilots blind): head-to-head against a peeking CPU.
    let opp_peek = args.iter().any(|a| a == "--opp-peek");
    assert!(!(peek && opp_peek), "--peek and --opp-peek are exclusive");
    let dump = arg(&args, "--dump");
    let narrate = arg_u(&args, "--narrate", 0) as usize;
    let mut dump_lines: Vec<String> = Vec::new();
    let cand = bots::parse(&arg(&args, "--cand").unwrap_or("search-shipped".into())).expect("unknown --cand");
    let team_arg = arg(&args, "--team");
    let cand_or = |a: &[String]| bots::parse(&arg(a, "--cand").unwrap_or("search-shipped".into())).expect("--cand");
    let base = arg(&args, "--base").map(|b| bots::parse(&b).expect("unknown --base"));
    let opps = arg(&args, "--opps").unwrap_or_else(|| "search-shipped,search-d1,greedy".into());
    let root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&root);
    let book = roster::address_book();
    if args.iter().any(|a| a == "--coverage") {
        let (tpl, _) = build_specs_full(&roster, drafts, wseed, seed_base, &[(cand_or(&args), cand_or(&args))], false, Field::None);
        let teams: Vec<Vec<Lanes>> = tpl.iter().flat_map(|t| [team_lanes(&t.p0_team), team_lanes(&t.p1_team)]).collect();
        println!("# auto-pick coverage over {} drafted teams (default loadouts)", teams.len());
        for (p, name) in PERSONAS {
            let n = teams.iter().filter(|t| !p.support(t, false).is_empty()).count();
            let per: Vec<String> = p
                .plans()
                .iter()
                .map(|&d| format!("{} {:.1}%", PLANS[d].name, 100.0 * teams.iter().filter(|t| (PLANS[d].support)(t)).count() as f64 / teams.len() as f64))
                .collect();
            println!("{name:>12}: {:5.1}% of teams ({})", 100.0 * n as f64 / teams.len() as f64, per.join(", "));
        }
        // The authored CPU teams (`script/cpu-teams.json`), default loadouts.
        for spec in ["Mulong,Nirvamma,Ekineki,Inutia", "Ghouliath,Sofabbi,Volthare,Aurox", "Malalien,Pengym,Xmon,Glob"] {
            let t = team_lanes(&fixed_team(&roster, spec).mons);
            let on: Vec<String> = PERSONAS
                .iter()
                .map(|(p, name)| {
                    let s: Vec<&str> = p.support(&t, false).iter().map(|&d| PLANS[d].name).collect();
                    format!("{name} [{}]", s.join(" "))
                })
                .collect();
            println!("# cpu team {spec}: {}", on.join(", "));
        }
        return;
    }
    // drafted:PERSONA = per-draft teams that support the persona; otherwise one fixed team.
    let drafted_for = team_arg.as_deref().and_then(|t| t.strip_prefix("drafted:")).map(|n| {
        PERSONAS.iter().find(|(_, pn)| *pn == n).unwrap_or_else(|| panic!("unknown persona {n}")).0
    });
    // set:PERSONA = a different role-filling team per draft (`arena::role_team`), same across seats and pilots.
    let set_for = team_arg.as_deref().and_then(|t| t.strip_prefix("set:")).map(|n| {
        PERSONAS.iter().find(|(_, pn)| *pn == n).unwrap_or_else(|| panic!("unknown persona {n}")).0
    });
    let set_teams: Option<Vec<FixedTeam>> = set_for.map(|p| {
        let score = |t: &[Lanes]| p.support(t, false).len();
        (0..drafts)
            .map(|d| {
                (0..10_000u32)
                    .find_map(|k| role_team(&roster, &mut derive(wseed ^ 0x5e75, (d as u32) * 10_000 + k), &score))
                    .expect("set: no role-filling team")
            })
            .collect()
    });
    let team = if drafted_for.is_some() || set_for.is_some() { None } else { team_arg.as_ref().map(|t| fixed_team(&roster, t)) };

    let mut coverage_done = false;
    let mut total = Beh::default();
    let mut total_base = Beh::default();
    let t_all = std::time::Instant::now();
    println!(
        "# cand={cand} base={base:?} drafts={drafts} {}, seat-swapped twins, team {}",
        if peek { "pilots peek" } else if opp_peek { "opponent peeks" } else { "blind" },
        team.as_ref().map_or_else(|| team_arg.clone().unwrap_or("drafted".into()), |t| t.name.clone())
    );
    if let Some(st) = &set_teams {
        let mut distinct: Vec<Vec<U256>> = st.iter().map(|t| t.mons.iter().flat_map(|m| m.moves.clone()).collect()).collect();
        distinct.sort();
        distinct.dedup();
        let mut freq: Vec<(String, usize)> = roster
            .mons
            .iter()
            .map(|m| (m.name.clone(), st.iter().filter(|t| t.ids.contains(&m.id)).count()))
            .collect();
        freq.sort_by_key(|(_, c)| std::cmp::Reverse(*c));
        let fifth = st
            .iter()
            .filter(|t| t.ids.iter().zip(&t.mons).any(|(id, m)| {
                roster.mon_by_id(*id).is_some_and(|r| r.catalog.iter().skip(4).any(|c| m.moves.contains(&c.word)))
            }))
            .count();
        let f: Vec<String> = freq.iter().map(|(n, c)| format!("{n} {:.0}%", 100.0 * *c as f64 / st.len() as f64)).collect();
        println!("# set: {} teams, {} distinct; with a 5th move {:.0}%; mons: {}", st.len(), distinct.len(), 100.0 * fifth as f64 / st.len() as f64, f.join(", "));
    }
    println!(
        "{:>15} {:>15} {:>15} {:>16} {:>11} {:>15} {:>7}",
        "opponent", "cand", "base", "diff vs base", "draws c/b", "ms/dec c/b", "secs"
    );
    for o in opps.split(',') {
        let opp = bots::parse(o).expect("unknown opponent");
        let t = std::time::Instant::now();
        let (templates, _) = match drafted_for {
            None => build_specs_full(&roster, drafts, wseed, seed_base, &[(cand, opp)], false, Field::None),
            Some(p) => {
                // Over-draft, keep the drafts whose p1 team supports the persona.
                let (all, x) = build_specs_full(&roster, drafts * 8, wseed, seed_base, &[(cand, opp)], false, Field::None);
                let keep: Vec<GameSpec> =
                    all.into_iter().filter(|t| !p.support(&team_lanes(&t.p1_team), false).is_empty()).take(drafts).collect();
                assert_eq!(keep.len(), drafts, "drafted: too few supporting drafts");
                (keep, x)
            }
        };
        if team.is_none() && drafted_for.is_none() && set_teams.is_none() && !coverage_done {
            coverage_done = true;
            coverage(&templates);
        }
        // jobs: (draft, pilot under test, its seat)
        let mut jobs: Vec<GameSpec> = Vec::new();
        let mut seats: Vec<usize> = Vec::new();
        let pilots: Vec<&'static str> = std::iter::once(cand).chain(base).collect();
        for (d, tpl) in templates.iter().enumerate() {
            for &p in &pilots {
                for seat in [1usize, 0] {
                    let mut s = tpl.clone();
                    s.peek_seat = if peek {
                        Some(seat as u8)
                    } else if opp_peek {
                        Some(1 - seat as u8)
                    } else {
                        None
                    };
                    if let Some(team) = &team {
                        seat_fixed_team(&mut s, seat as u8, team);
                    } else if let Some(st) = &set_teams {
                        seat_fixed_team(&mut s, seat as u8, &st[d]);
                    } else if drafted_for.is_some() {
                        let t = FixedTeam { name: "drafted".into(), ids: tpl.p1_ids.clone(), mons: tpl.p1_team.clone() };
                        seat_fixed_team(&mut s, seat as u8, &t);
                    }
                    if seat == 1 {
                        s.p1_strategy = p;
                        s.p0_strategy = opp;
                    } else {
                        s.p0_strategy = p;
                        s.p1_strategy = opp;
                    }
                    jobs.push(s);
                    seats.push(seat);
                }
            }
        }
        let per = pilots.len() * 2;
        let res = run_batch_indexed(&jobs, threads, |i, s| play(s, seats[i], &book, audit, (i / per < narrate).then_some(&roster)));
        for d in 0..narrate.min(drafts) {
            for pi in 0..pilots.len() {
                if let Ok((w, beh)) = &res[d * per + pi * 2] {
                    println!("## narrate draft {d} vs {o}: {} in seat 1, winner {w:?}\n{}", pilots[pi], beh.log);
                }
            }
        }
        let (mut diffs, mut cs, mut bs, mut draws, mut bdraws) = (Vec::new(), Vec::new(), Vec::new(), 0u32, 0u32);
        let (mut row_c, mut row_b) = (Beh::default(), Beh::default());
        for d in 0..drafts {
            let mut sc = [0.0f64; 2];
            for (pi, sc_p) in sc.iter_mut().enumerate().take(pilots.len()) {
                for k in 0..2 {
                    let (seat, r) = (seats[d * per + pi * 2 + k], &res[d * per + pi * 2 + k]);
                    match r {
                        Ok((w, beh)) => {
                            *sc_p += match w {
                                Some(s) if *s as usize == seat => 1.0,
                                Some(_) => 0.0,
                                None => {
                                    if pi == 0 {
                                        draws += 1;
                                    } else {
                                        bdraws += 1;
                                    }
                                    0.5
                                }
                            };
                            if pi == 0 {
                                total.add(beh);
                                row_c.add(beh);
                            } else {
                                total_base.add(beh);
                                row_b.add(beh);
                            }
                        }
                        Err(_) => *sc_p += 0.5,
                    }
                }
            }
            cs.push(sc[0] / 2.0);
            if base.is_some() {
                bs.push(sc[1] / 2.0);
            }
            dump_lines.push(format!("{o}\t{d}\t{}", sc[0] / 2.0));
            if base.is_some() {
                diffs.push((sc[0] - sc[1]) / 2.0);
            }
        }
        let ci = |v: &[f64]| {
            let n = v.len() as f64;
            let m = v.iter().sum::<f64>() / n;
            let var = v.iter().map(|x| (x - m) * (x - m)).sum::<f64>() / (n - 1.0).max(1.0);
            (m, 1.96 * (var / n).sqrt())
        };
        let (cm, cc) = ci(&cs);
        let bstr = if bs.is_empty() {
            "-".to_string()
        } else {
            let (bm, bc) = ci(&bs);
            format!("{:.1}% ±{:.1}", bm * 100.0, bc * 100.0)
        };
        // A searching opponent's decisions share the thread counter: compare rows vs non-search opponents.
        let ms = |b: &Beh| b.decide_t.as_secs_f64() * 1000.0 / b.decide_n.max(1) as f64;
        let dstr = if diffs.is_empty() {
            "-".to_string()
        } else {
            let (dm, dc) = ci(&diffs);
            format!("{:+.1} ±{:.1}pt", dm * 100.0, dc * 100.0)
        };
        println!(
            "{:>15} {:>7.1}% ±{:>4.1} {:>15} {:>16} {:>5}/{:<5} {:>7.2}/{:<7.2} {:>7.0}",
            o,
            cm * 100.0,
            cc * 100.0,
            bstr,
            dstr,
            draws,
            bdraws,
            ms(&row_c),
            ms(&row_b),
            t.elapsed().as_secs_f64()
        );
    }

    if let Some(path) = &dump {
        std::fs::write(path, dump_lines.join("\n") + "\n").expect("--dump");
    }
    report(cand, &total, &roster, t_all.elapsed().as_secs_f64());
    if base.is_some() {
        report("base", &total_base, &roster, t_all.elapsed().as_secs_f64());
    }
    let b = &total;
    let pct = |a: u64, n: u64| 100.0 * a as f64 / n.max(1) as f64;
    let ps = &b.plan;
    if ps.decisions > 0 {
        println!(
            "plans: {:.1}% of {} free decisions in a plan; deviates from Hell {:.1}%; {} selections, {:.2} ms each ({:.3} ms amortized per free decision)",
            pct(ps.in_plan, ps.decisions), ps.decisions, pct(ps.deviations, ps.decisions), ps.selections,
            ps.select_time.as_secs_f64() * 1000.0 / ps.selections.max(1) as f64,
            ps.select_time.as_secs_f64() * 1000.0 / ps.decisions as f64
        );
        println!(
            "plan overhead per decision: board {:.3} ms, lands probes {:.3} ms",
            ps.board_time.as_secs_f64() * 1000.0 / ps.decisions.max(1) as f64,
            ps.lands_time.as_secs_f64() * 1000.0 / ps.decisions.max(1) as f64
        );
        for (i, d) in PLANS.iter().enumerate() {
            if ps.started[i] == 0 {
                continue;
            }
            let aborted: u64 = ps.aborted[i].iter().sum();
            let causes: Vec<String> = CAUSES
                .iter()
                .enumerate()
                .filter(|(c, _)| ps.aborted[i][*c] > 0)
                .map(|(c, (_, n))| format!("{n} {}", ps.aborted[i][c]))
                .collect();
            println!(
                "  {:<7} started {:>5} | completed {:>5.1}% | paid {:>5.1}% (cross-mon {:.1}% of paid) | aborted {:>5.1}% [{}] | mean length {:.2} | gave up {:.1}/start",
                d.name, ps.started[i], pct(ps.completed[i], ps.started[i]), pct(ps.paid[i], ps.started[i]),
                pct(ps.cross[i], ps.paid[i]), pct(aborted, ps.started[i]), causes.join(", "),
                ps.length[i] as f64 / (ps.paid[i] + aborted).max(1) as f64, ps.gave_up[i] / ps.started[i] as f64
            );
        }
        let paid: u64 = ps.paid.iter().sum();
        let started: u64 = ps.started.iter().sum();
        let cross: u64 = ps.cross.iter().sum();
        println!("  total   started {started} | paid {:.1}% | cross-mon {:.1}% of paid", pct(paid, started), pct(cross, paid));
    }
    // Play profiles: candidate vs baseline on the same games (same team when --team).
    let profile = |label: &str, b: &Beh| {
        let ft = b.free_turns.max(1) as f64;
        let per100 = |x: u64| 100.0 * x as f64 / ft;
        let pt = &b.plan_tells;
        let mut names: Vec<_> = pt.names.iter().collect();
        names.sort_by(|a, b| b.1.cmp(a.1).then(a.0.cmp(b.0)));
        let top: Vec<String> = names.iter().take(12).map(|(n, c)| format!("{n} {:.1}", per100(**c))).collect();
        println!("{label:>6}: {} free turns; per 100 free turns: {}", b.free_turns, top.join(", "));
        let plan_moves: Vec<String> = PLAN_MOVES
            .iter()
            .filter_map(|n| pt.names.get(n).map(|c| format!("{n} {:.2}", per100(*c))))
            .collect();
        println!("{label:>6}: plan moves per 100 free turns: {}", plan_moves.join(", "));
        println!(
            "{label:>6}: tells per 100 free turns: cash-ins {:.2} (cross-mon {:.0}%), taboo set {:.2} hit {:.0}%, rest-trap set {:.2} hit {:.0}%, rock pull {:.2} hit {:.0}%; stint {:.2}; switch {:.1}%",
            per100(pt.cash), pct(pt.cash_cross, pt.cash),
            per100(pt.taboo_set), pct(pt.taboo_hit, pt.taboo_set),
            per100(pt.rest_set), pct(pt.rest_hit, pt.rest_set),
            per100(pt.pull), pct(pt.pull_hit, pt.pull),
            b.free_turns as f64 / b.tells.stints.max(1) as f64,
            pct(b.class[SWITCH], b.free_turns)
        );
        let ext = &pt.ext;
        let g = |k: &str| *ext.get(k).unwrap_or(&0);
        let mut keys: Vec<_> = ext.keys().filter(|k| !k.contains("turns") && !k.contains("hpdiff") && **k != "chrono-elapsed").collect();
        keys.sort();
        let items: Vec<String> = keys.iter().map(|k| format!("{k} {:.2}", per100(g(k) as u64))).collect();
        println!("{label:>6}: field/charge tells per 100 free turns: {}", items.join(", "));
        println!(
            "{label:>6}: HP diff per turn (opp lost - own lost): own-storm turns {:+.1} over {}, all turns {:+.1}; chrono mean elapsed at release {:.2}",
            g("storm-hpdiff") as f64 / g("storm-turns").max(1) as f64, g("storm-turns"),
            g("all-hpdiff") as f64 / g("all-turns").max(1) as f64,
            g("chrono-elapsed") as f64 / g("chrono-release").max(1) as f64
        );
    };
    println!("\n# play profile");
    profile("cand", &total);
    if base.is_some() {
        profile("base", &total_base);
    }
}
