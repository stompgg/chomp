//! Reusable observers of the turn loop ([`crate::game::Observer`]) and the per-game records they
//! produce ([`Probe`]). Each one rides [`crate::game::play`], so an instrumented batch plays
//! exactly the games the plain one does.

use std::collections::HashMap;

use chomp_rt::{Address, B256};

use crate::bot::{Action, BattleMode, Bot};
use crate::config::Policy;
use crate::doubles::{active_slots, side_ko_bitmap, side_slots, EMPTY_LANE};
use crate::evaluator::DEFAULT_WEIGHTS;
use crate::game::{play, run_batch, Match, Observer, Outcome, Turn};
use crate::greedy;
use crate::jsrng::JsRng;
use crate::roster::Roster;
use crate::sim::{pack_side, Sim};
use crate::view::{
    active_mon_indices, capture_view, ko_bitmap, mon_current_hp, mon_max_hp, Mv,
    Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU, VOPP,
};

/// Non-flipped observer seat: the view helpers' `vp` argument then maps straight to the physical
/// side (VOPP = p0, VCPU = p1).
pub const OBS: Seat = Seat { cpu: 1 };

/// An observer that hands back a per-game record once the game ends.
pub trait Probe: Observer {
    type Rec: Send;
    fn finish(self, out: &Outcome) -> Self::Rec;
}

impl Probe for () {
    type Rec = ();
    fn finish(self, _out: &Outcome) {}
}

impl<A: Probe, B: Probe> Probe for (A, B) {
    type Rec = (A::Rec, B::Rec);
    fn finish(self, out: &Outcome) -> Self::Rec {
        (self.0.finish(out), self.1.finish(out))
    }
}

/// `Probe` for an observer whose record is one of its fields, handed back as is.
#[macro_export]
macro_rules! probe_field {
    ($t:ty, $field:tt: $rec:ty) => {
        impl $crate::probe::Probe for $t {
            type Rec = $rec;
            fn finish(self, _out: &$crate::game::Outcome) -> $rec {
                self.$field
            }
        }
    };
}

/// Play every match with a fresh probe from `make`, across `threads`; results in match order,
/// a panicking game as `Err`.
pub fn run<'m, P: Probe>(
    matches: &'m [Match],
    book: &HashMap<String, Address>,
    threads: usize,
    make: impl Fn(&'m Match) -> P + Sync,
) -> Vec<Result<(Outcome, P::Rec), String>> {
    run_batch(matches, threads, |m| {
        let mut p = make(m);
        let out = play(m, book, &mut p);
        (out, p.finish(&out))
    })
}

/// Plain games: outcomes only.
pub fn run_plain(matches: &[Match], book: &HashMap<String, Address>, threads: usize) -> Vec<Result<Outcome, String>> {
    run(matches, book, threads, |_| ()).into_iter().map(|r| r.map(|(o, ())| o)).collect()
}

// ── Moves: every turn's submissions ────────────────────────────────────────────────────────────

/// Per-turn physical submissions.
#[derive(Default)]
pub struct MoveLog(pub Vec<[Option<Action>; 2]>);

impl Observer for MoveLog {
    fn before_execute(&mut self, _sim: &mut Sim, turn: &Turn) {
        self.0.push(turn.moves);
    }
}

probe_field!(MoveLog, 0: Vec<[Option<Action>; 2]>);

// ── KO attribution + active turns (both modes) ─────────────────────────────────────────────────
//
// Each turn credits the fighters (active-turn count) and diffs the KO bitmaps across the turn.
// Singles credits every fresh KO to the opposing active mon — the "which mon held the opposing
// active slot at the moment of KO" proxy [ruled 2026-07-08]. Doubles has two opposing actives, so
// credit comes from the target nibble the killer's side aimed; a KO both slots aimed at is replayed
// with each alone, and only a uniquely lethal one is credited.

/// One attributed knockout.
#[derive(Clone, Copy, Debug)]
pub struct KoEvent {
    pub turn: u32,
    /// Physical seat of the KOing mon.
    pub killer_seat: u8,
    pub killer_id: u32,
    pub victim_id: u32,
}

/// Per-game per-mon attribution, folded by [`crate::analysis`].
#[derive(Default)]
pub struct KoRecord {
    /// Active-turn count per team slot, per side (parallel to the match's ids).
    pub active_turns: [Vec<u32>; 2],
    pub kos: Vec<KoEvent>,
    /// Doubles: KOs both opposing slots aimed at and neither (or both) was lethal alone.
    pub shared: u32,
    /// Doubles: KOs no opposing move aimed at (status, recoil, ally damage).
    pub incidental: u32,
}

pub struct KoTally<'a> {
    m: &'a Match,
    rec: KoRecord,
    /// This turn's actives per side (EMPTY_LANE = none) and KO bitmaps before it executed.
    pre: [[u32; 2]; 2],
    ko_before: [u32; 2],
    /// Doubles: the pre-turn rollback point for the co-kill counterfactuals.
    snap: Option<B256>,
}

impl<'a> KoTally<'a> {
    pub fn new(m: &'a Match) -> Self {
        let rec = KoRecord { active_turns: [vec![0; m.ids[0].len()], vec![0; m.ids[1].len()]], ..Default::default() };
        KoTally { m, rec, pre: [[EMPTY_LANE; 2]; 2], ko_before: [0; 2], snap: None }
    }

    fn singles_after(&mut self, sim: &mut Sim, t: u32) {
        let bk = sim.battle_key;
        let ids = &self.m.ids;
        for victim in 0..2usize {
            let fresh = ko_bitmap(sim, OBS, bk, victim as u8) & !self.ko_before[victim];
            let Some(&killer_id) = ids[1 - victim].get(self.pre[1 - victim][0] as usize) else { continue };
            for (slot, &victim_id) in ids[victim].iter().enumerate() {
                if fresh & (1u32 << slot) != 0 {
                    self.rec.kos.push(KoEvent { turn: t, killer_seat: 1 - victim as u8, killer_id, victim_id });
                }
            }
        }
    }

    fn doubles_after(&mut self, sim: &mut Sim, turn: &Turn) {
        let snap = self.snap.take().expect("snapshot taken before the turn");
        let bk = sim.battle_key;
        for side in 0..2usize {
            let fresh = side_ko_bitmap(sim, bk, side as u8) & !self.ko_before[side];
            if fresh == 0 {
                continue;
            }
            let opp = 1 - side;
            let opp_moves = turn.moves[opp].map(Action::slots).unwrap_or([Mv::NO_OP; 2]);
            let (victim_ids, killer_ids) = (&self.m.ids[side], &self.m.ids[opp]);
            for v in 0..victim_ids.len() {
                if fresh & (1u32 << v) == 0 {
                    continue;
                }
                let Some(v_i) = (0..2).find(|&i| self.pre[side][i] == v as u32) else {
                    self.rec.incidental += 1; // victim wasn't an active slot this turn
                    continue;
                };
                let v_abs = side_slots(side as u8)[v_i];
                let aimers: Vec<usize> = (0..2).filter(|&i| aimed_at(opp_moves[i], v_abs)).collect();
                if aimers.is_empty() {
                    self.rec.incidental += 1; // nothing targeted it — status, recoil, or ally damage
                    continue;
                }
                // Both aimed → replay each alone; the one lethal by itself earns the credit.
                let lethal: Vec<usize> = if aimers.len() == 2 {
                    aimers
                        .into_iter()
                        .filter(|&i| would_ko_alone(sim, snap, opp as u8, i, opp_moves[i], side as u8, v, turn.salts))
                        .collect()
                } else {
                    aimers
                };
                let [i] = lethal.as_slice() else {
                    self.rec.shared += 1;
                    continue;
                };
                match killer_ids.get(self.pre[opp][*i] as usize) {
                    Some(&killer_id) => self.rec.kos.push(KoEvent {
                        turn: turn.t,
                        killer_seat: opp as u8,
                        killer_id,
                        victim_id: victim_ids[v],
                    }),
                    None => self.rec.incidental += 1,
                }
            }
        }
        sim.dispose_fork(snap);
    }
}

impl Observer for KoTally<'_> {
    fn before_execute(&mut self, sim: &mut Sim, _turn: &Turn) {
        let bk = sim.battle_key;
        if sim.mode() == BattleMode::Singles {
            let (p0a, p1a) = active_mon_indices(sim, OBS, bk);
            self.pre = [[p0a as u32, EMPTY_LANE], [p1a as u32, EMPTY_LANE]];
            self.ko_before = [ko_bitmap(sim, OBS, bk, VOPP), ko_bitmap(sim, OBS, bk, VCPU)];
        } else {
            // Slot occupancy before the turn: a KO'd slot may be vacated by the time we look after.
            let slots = active_slots(sim, bk);
            self.pre = [[slots[0], slots[1]], [slots[2], slots[3]]];
            self.ko_before = [side_ko_bitmap(sim, bk, 0), side_ko_bitmap(sim, bk, 1)];
            self.snap = Some(sim.snapshot(bk));
        }
        for side in 0..2 {
            for &mon in &self.pre[side] {
                if let Some(c) = self.rec.active_turns[side].get_mut(mon as usize) {
                    *c += 1;
                }
            }
        }
    }

    fn after_execute(&mut self, sim: &mut Sim, turn: &Turn) {
        if sim.mode() == BattleMode::Singles {
            self.singles_after(sim, turn.t);
        } else {
            self.doubles_after(sim, turn);
        }
    }
}

probe_field!(KoTally<'_>, rec: KoRecord);

/// Was `mv` a real attack aimed at absolute slot `abs`? Switch / rest carry no target nibble.
fn aimed_at(mv: Mv, abs: usize) -> bool {
    mv.move_index != SWITCH_MOVE_INDEX && mv.move_index != NO_OP_INDEX && (mv.extra_data >> 12) & (1u16 << abs) != 0
}

/// Counterfactual: replayed from `snap` with only `mv` on `atk_side`'s slot `atk_i` and everything
/// else resting, does `victim` still go down? The real turn's salts are reused so accuracy/crit land
/// as close to the observed turn as a one-sided replay can.
#[allow(clippy::too_many_arguments)]
fn would_ko_alone(sim: &mut Sim, snap: B256, atk_side: u8, atk_i: usize, mv: Mv, victim_side: u8, victim_mon: usize, salts: [u128; 2]) -> bool {
    let (m0, m1) = if atk_i == 0 { (mv, Mv::NO_OP) } else { (Mv::NO_OP, mv) };
    let a = atk_side as usize;
    let mine = pack_side(m0.move_index, m0.extra_data, m1.move_index, m1.extra_data, salts[a]);
    let theirs = pack_side(NO_OP_INDEX, 0, NO_OP_INDEX, 0, salts[1 - a]);
    let (side0, side1) = if atk_side == 0 { (mine, theirs) } else { (theirs, mine) };
    let fork = sim.apply_hypothetical_slot(snap, side0, side1);
    let down = side_ko_bitmap(sim, fork, victim_side) & (1u32 << victim_mon) != 0;
    sim.dispose_fork(fork);
    down
}

// ── Narration: one printed line per turn ───────────────────────────────────────────────────────

/// Re-run one singles game printing the turn-by-turn story (each side's active mon, HP, chosen
/// move), flagging where p1 left the greedy baseline. Same result as a plain play.
pub fn narrate_game(m: &Match, book: &HashMap<String, Address>, roster: &Roster) -> Outcome {
    let team_str = |ids: &[u32]| ids.iter().map(|&id| roster.mon_name(id)).collect::<Vec<_>>().join(", ");
    println!(
        "seed {:#x}  p0({:?})=[{}]  vs  p1({:?})=[{}]",
        m.seed, m.pilots[0].name, team_str(&m.ids[0]), m.pilots[1].name, team_str(&m.ids[1])
    );
    let mut n = Narrator { m, roster, pre: Default::default(), greedy_cf: None, deviations: 0 };
    let out = play(m, book, &mut n);
    let deviations = n.deviations;
    match out.winner {
        Some(w) if out.turns < m.max_turns => println!(
            "== {} wins after {} turns · p1 diverged from greedy on {deviations} turns ==",
            if w == 1 { "p1" } else { "p0" },
            out.turns
        ),
        w => println!(
            "== turn cap after {} turns (winner_index {}) · p1 diverged from greedy on {deviations} turns ==",
            m.max_turns,
            w.unwrap_or(2)
        ),
    }
    out
}

struct Narrator<'a> {
    m: &'a Match,
    roster: &'a Roster,
    /// Pre-decision actives, HP and max HP per side.
    pre: ([usize; 2], [i64; 2], [i64; 2]),
    /// What greedy would have picked for p1 this turn (None when p1 is greedy or did not act).
    greedy_cf: Option<Mv>,
    deviations: u32,
}

impl Narrator<'_> {
    fn label(&self, mv: Mv, ids: &[u32], active: usize) -> String {
        if mv.move_index == SWITCH_MOVE_INDEX {
            format!("switch→{}", self.roster.mon_name(ids[mv.extra_data as usize]))
        } else if mv.move_index == NO_OP_INDEX {
            "rest".to_string()
        } else {
            let base = self.roster.move_name(ids[active], mv.move_index);
            if mv.extra_data != 0 { format!("{base}(tgt {})", mv.extra_data) } else { base }
        }
    }
}

impl Observer for Narrator<'_> {
    fn before_decide(&mut self, sim: &mut Sim, _turn: &Turn) {
        let bk = sim.battle_key;
        let (p0a, p1a) = active_mon_indices(sim, OBS, bk);
        self.pre = (
            [p0a, p1a],
            [mon_current_hp(sim, OBS, bk, VOPP, p0a), mon_current_hp(sim, OBS, bk, VCPU, p1a)],
            [mon_max_hp(sim, OBS, bk, VOPP, p0a), mon_max_hp(sim, OBS, bk, VCPU, p1a)],
        );
        self.greedy_cf = None;
    }

    fn decide(&mut self, sim: &mut Sim, _turn: &Turn, side: usize, _bot: &mut dyn Bot, peek: Option<Mv>, rng: &mut JsRng) -> Option<Action> {
        // Counterfactual: what would greedy pick in this exact state, with the same reveal? A copied
        // rng + restored fork counter + greedy's own dispose_all leave the live decision unperturbed.
        if side == 1 && self.m.pilots[1].policy != Policy::Greedy {
            let seat = Seat { cpu: 1 };
            let cf_view = capture_view(sim, seat, sim.battle_key);
            let mut cf_rng = *rng;
            let saved_fc = sim.fork_counter();
            self.greedy_cf = Some(greedy::decide(sim, seat, &cf_view, peek, &mut cf_rng, &DEFAULT_WEIGHTS));
            sim.set_fork_counter(saved_fc);
        }
        None
    }

    fn before_execute(&mut self, _sim: &mut Sim, turn: &Turn) {
        let ([a0, a1], [h0, h1], [x0, x1]) = self.pre;
        let ids = &self.m.ids;
        let lbl = |i: usize, a: usize| turn.mv(i).map(|m| self.label(m, &ids[i], a)).unwrap_or_else(|| "—".into());
        let (l0, l1) = (lbl(0, a0), lbl(1, a1));
        let cf_note = match (turn.mv(1), self.greedy_cf) {
            (Some(h), Some(g)) if h != g => {
                self.deviations += 1;
                format!("  ⟂ greedy→{}", self.label(g, &ids[1], a1))
            }
            _ => String::new(),
        };
        println!(
            "T{:<3} p0 {:>10}({h0:>4}/{x0:<4}) {l0:<26}| p1 {:>10}({h1:>4}/{x1:<4}) {l1:<26}{cf_note}",
            turn.t,
            self.roster.mon_name(ids[0][a0]),
            self.roster.mon_name(ids[1][a1]),
        );
    }
}
