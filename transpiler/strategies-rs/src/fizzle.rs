//! Dead actions: a move that changes nothing a player cares about compared with not acting.
//!
//! **The check.** Fork the position, play the action for one turn, and fork it again with the
//! acting slot resting instead (the pass), the opponent's action held fixed; the action is dead
//! when the two outcomes are the same except for the acting mon's own stamina, and that stamina is
//! no higher than after the pass (spending stamina is not a change). "The same" is the whole turn
//! outcome ([`crate::audit::signature`]: actives, KOs, every mon's state deltas and skip flag,
//! every effect and its data on both sides and the battlefield, the battle's globalKV), read first
//! as a cheap digest (HP, deltas, KOs, lanes) that settles nearly every live move without the full
//! read.
//!
//! - **A rest** restores stamina, so it is live below the stamina cap. At the cap it is compared
//!   the same way with the slot making no submission at all, and is dead when that changes nothing
//!   (a rest under Hard Reset, which swaps the rester out, is live). **A switch** is never dead.
//! - **A move's own bookkeeping is not a change**: the data (not the presence) of its own
//!   contract's effects on the mover, and the globalKV entries keyed by (the mover, the move's
//!   contract) ([`crate::audit::Own`]). Snack Break at full HP only bumps its own halving counter,
//!   so it is dead; Iron Wall's first cast adds its effect, so it is live.
//! - **Randomness.** The Engine's turn rng is a hash of the two salts, so a fixed salt pair rolls
//!   the same accuracy for a side in every position: two fixed pairs read a 60% move as dead
//!   whenever both happen to miss for that side. The pairs are therefore drawn from the position
//!   (its turn id, [`salt_pair`]) and the first reply is compared on [`ROLLS`] of them: dead only
//!   if no roll changes anything, so a move that misses on some rolls is not dead (a 60% move
//!   reads dead with probability 0.4^6 = 0.4%, an 85% move 1e-5; every non-damaging move is
//!   accuracy 100). Further replies test what the opponent's action changes, not the roll, and run
//!   on one pair each.
//! - **The opponent's action.** With the reveal, exactly the revealed move. Blind, rest first and
//!   then each of the opponent's moves (switches left out: a move that only matters if the
//!   opponent happens to switch is a read, not a play): dead only if dead against every one, so a
//!   move whose effect depends on what the opponent does (Invoke Taboo) is dead only when no move
//!   of theirs would make it work. Doubles is the same per slot: the opposing slots resting, then
//!   up to [`DOUBLES_REPLIES`] opposing joints with no switch, most threatening first.
//!
//! The personas use it at their pick (`persona::band_pick` forbids a dead row and picks the next;
//! `persona::settle` replaces a dead final pick by the best live row); the shipped bots never
//! call it. [`Audit`] applies the same check to every action played in a game, against the
//! opponent's actual action.

use std::collections::HashMap;
use std::fmt::Write;
use std::panic::{catch_unwind, AssertUnwindSafe};

use chomp_rt::{B256, U256};

use crate::audit::{signature_with, Own};

use crate::bot::{Action, BattleMode};
use crate::doubles::{active_slots, side_ko_bitmap, side_slots, EMPTY_LANE};
use crate::game::{Observer, Turn};
use crate::jsrng::JsRng;
use crate::sim::{pack_side, HypoMove, Sim};
use crate::view::{
    active_mon_indices, apply_hypothetical_from, calculate_valid_moves, mon_current_stamina, move_slot, read_team,
    turn_id, Mv, Seat, NO_OP_INDEX,
};

/// No submission at all: a lane past the mon's four, which the Engine skips silently (no move, and
/// unlike a rest no stamina and no rest triggers). What a rest is compared with.
const NOTHING: Mv = Mv { move_index: 4, extra_data: 0 };

/// Salt pairs the first reply is compared on.
pub const ROLLS: u64 = 6;

/// The `k`-th (p0, p1) salt pair at `bk` (splitmix64 of the turn id and `k`).
pub fn salt_pair(sim: &mut Sim, bk: B256, k: u64) -> (u128, u128) {
    let mut z = turn_id(sim, bk).wrapping_mul(ROLLS).wrapping_add(k).wrapping_add(1).wrapping_mul(0x9e37_79b9_7f4a_7c15);
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    z ^= z >> 31;
    (u128::from(z as u32), u128::from((z >> 32) as u32))
}

/// Opposing joints a doubles check tries after both opposing slots resting.
pub const DOUBLES_REPLIES: usize = 2;

/// Seed of the local stream that draws payload targets for the opponent's blind replies (no
/// draw from any seat's stream).
const REPLY_SEED: u32 = 0xF122;

/// A row's verdict: live, dead only by a slot resting at the stamina cap, or dead by a move.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Dead {
    Live,
    /// A rest at the cap that changes nothing (what a slot with no live option falls back to).
    Rest,
    /// A move that changes nothing.
    Move,
}

/// Per-row verdicts of one decision (a row is checked at most once).
#[derive(Default, Debug)]
pub struct Verdicts(HashMap<usize, Dead>);

impl Verdicts {
    pub fn get_or(&mut self, i: usize, f: impl FnOnce() -> Dead) -> Dead {
        if let Some(&d) = self.0.get(&i) {
            return d;
        }
        let d = f();
        self.0.insert(i, d);
        d
    }
}

/// What a turn changed that the cheap read can see: both sides' mons (HP, every delta but the
/// actors' stamina, KO, skip flag) and the active lanes.
fn digest(sim: &mut Sim, bk: B256, actors: &[(u8, usize)]) -> Vec<i64> {
    let mut v = Vec::with_capacity(160);
    for side in 0..2u8 {
        let ko = side_ko_bitmap(sim, bk, side);
        let team = read_team(sim, bk, U256::from(side), ko, 0);
        for (i, m) in team.iter().enumerate() {
            v.push(m.hp);
            v.push(m.ko as i64);
            v.push(m.skip as i64);
            for (k, d) in m.delta.iter().enumerate() {
                if k != 1 || !actors.contains(&(side, i)) {
                    v.push(*d as i64);
                }
            }
        }
    }
    v.extend(active_slots(sim, bk).map(i64::from));
    v
}

/// One fork's outcome, as the check compares it: the digest without the actors' stamina, and each
/// actor's stamina.
struct Outcome {
    digest: Vec<i64>,
    stamina: Vec<i64>,
    key: B256,
}

fn outcome(sim: &mut Sim, key: B256, actors: &[(u8, usize)]) -> Outcome {
    let obs = Seat { cpu: 1 };
    let stamina = actors.iter().map(|&(side, mon)| mon_current_stamina(sim, obs, key, side, mon)).collect();
    Outcome { digest: digest(sim, key, actors), stamina, key }
}

/// Whether the action's fork (`act`) changed nothing for `actors[i]` that the reference fork
/// (`pass`: that actor resting, or for a rest not acting at all) did not: equal digests, equal full
/// signatures (all but the actor's stamina and `own`'s bookkeeping), and the actor's stamina no
/// higher. Disposes `pass`.
fn same(sim: &mut Sim, act: &Outcome, pass: Outcome, actors: &[(u8, usize)], i: usize, own: Option<Own>) -> bool {
    let mut eq = act.digest == pass.digest && act.stamina[i] <= pass.stamina[i];
    if eq {
        let skip = Some(actors[i]);
        eq = signature_with(sim, act.key, skip, own) == signature_with(sim, pass.key, skip, own);
    }
    sim.dispose_fork(pass.key);
    eq
}

/// Runs `f` (which forks) with the fork counter restored afterwards; a panicking fork (a reverting
/// hypothetical) reads as a change, so nothing is called dead on its account.
fn guarded(sim: &mut Sim, f: impl FnOnce(&mut Sim) -> bool) -> bool {
    let fc = sim.fork_counter();
    let r = catch_unwind(AssertUnwindSafe(|| f(sim)));
    if r.is_err() {
        sim.world.reset_transient();
    }
    sim.set_fork_counter(fc);
    r.unwrap_or(false)
}

/// The opponent's replies a blind singles check holds fixed: rest, then each of its valid moves.
pub fn singles_replies(sim: &mut Sim, seat: Seat, bk: B256, reveal: Option<Mv>) -> Vec<Mv> {
    if let Some(r) = reveal {
        return vec![r];
    }
    let opp = Seat { cpu: 1 - seat.cpu };
    let mut out = vec![Mv::NO_OP];
    out.extend(calculate_valid_moves(sim, opp, bk, &mut JsRng::new(REPLY_SEED)).moves);
    out
}

/// Whether the CPU's singles action `mv` at `bk` is dead (module docs), the opponent's action
/// `reveal` (None = blind: every reply of [`singles_replies`]). A switch never is.
pub fn singles_dead(sim: &mut Sim, seat: Seat, bk: B256, mv: Mv, reveal: Option<Mv>) -> bool {
    singles_dead_as(sim, seat, bk, mv, reveal, Rules::ALL)
}

/// Which of the rules a check applies (the personas apply all of them; the audit also asks
/// without the bookkeeping rule, to tell which verdicts it decides).
#[derive(Clone, Copy, Debug)]
struct Rules {
    /// A rest at the stamina cap can be dead.
    rest: bool,
    /// A move's own bookkeeping ([`Own`]) is not a change.
    bookkeeping: bool,
}

impl Rules {
    const ALL: Rules = Rules { rest: true, bookkeeping: true };
    const STRICT: Rules = Rules { rest: true, bookkeeping: false };
}

/// The contract whose own bookkeeping `side`'s mon `mon` leaves out when playing lane `lane`
/// (None for an inline move: it keeps no state).
fn own_of(sim: &mut Sim, bk: B256, side: u8, mon: usize, lane: u8) -> Option<Own> {
    let word = move_slot(sim, Seat { cpu: 1 }, bk, side, mon, lane as usize)?;
    if chomp_engine::moves::MoveSlotLib::isInline(word) {
        return None;
    }
    Some(Own { side, mon, contract: chomp_engine::moves::MoveSlotLib::toIMoveSet(word) })
}

/// A rest by a mon whose stamina is already at its cap (only then can a rest be dead).
fn capped(sim: &mut Sim, bk: B256, side: u8, mon: usize) -> bool {
    crate::view::mon_state(sim, Seat { cpu: 1 }, bk, side, mon, chomp_engine::Enums::MonStateIndexName::Stamina) >= 0
}

/// [`singles_dead`] under `rules`.
fn singles_dead_as(sim: &mut Sim, seat: Seat, bk: B256, mv: Mv, reveal: Option<Mv>, rules: Rules) -> bool {
    let rest = mv.move_index == NO_OP_INDEX && rules.rest;
    if !(mv.move_index < 4 || rest) {
        return false;
    }
    let (_, me) = active_mon_indices(sim, seat, bk);
    if rest && !capped(sim, bk, seat.cpu, me) {
        return false; // the rest restores stamina
    }
    let own = if rest || !rules.bookkeeping { None } else { own_of(sim, bk, seat.cpu, me, mv.move_index) };
    let actor = [(seat.cpu, me)];
    let hypo = |m: Mv, salt: u128| HypoMove { move_index: m.move_index, salt, extra_data: m.extra_data };
    let check = |sim: &mut Sim, o: Mv, rolls: u64| {
        (0..rolls).all(|k| {
            let (s0, s1) = salt_pair(sim, bk, k);
            guarded(sim, |sim| {
                // Virtual sides: vp0 = the opponent, vp1 = the CPU; salts by physical side. A move
                // is compared with a rest, a rest with no submission at all.
                let (mine, theirs) = if seat.cpu == 1 { (s1, s0) } else { (s0, s1) };
                let a = apply_hypothetical_from(sim, seat, bk, Some(hypo(o, theirs)), Some(hypo(mv, mine)));
                let a = outcome(sim, a, &actor);
                let reference = if rest { NOTHING } else { Mv::NO_OP };
                let p = apply_hypothetical_from(sim, seat, bk, Some(hypo(o, theirs)), Some(hypo(reference, mine)));
                let p = outcome(sim, p, &actor);
                let dead = same(sim, &a, p, &actor, 0, own);
                sim.dispose_fork(a.key);
                dead
            })
        })
    };
    // The first reply settles nearly every live move; the rest are read only for a dead one.
    let first = reveal.unwrap_or(Mv::NO_OP);
    if !check(sim, first, ROLLS) {
        return false;
    }
    if reveal.is_some() {
        return true;
    }
    singles_replies(sim, seat, bk, None).into_iter().skip(1).all(|o| check(sim, o, 1))
}

/// A doubles joint (slot 0, slot 1) of `side` (physical).
pub type Joint = (Mv, Mv);

/// Whether `side`'s joint at `bk` plays a dead move in either slot (module docs), the opposing
/// joints `replies` held fixed (the first is checked for every slot; the others only for a slot
/// dead against all before them).
pub fn joint_dead(sim: &mut Sim, bk: B256, side: u8, joint: Joint, replies: &[Joint]) -> bool {
    !dead_slots(sim, bk, side, joint, &[0, 1], replies, Rules::ALL).is_empty()
}

/// Whether slot `s` of `side`'s joint plays a dead move.
pub fn slot_dead(sim: &mut Sim, bk: B256, side: u8, joint: Joint, s: usize, replies: &[Joint]) -> bool {
    !dead_slots(sim, bk, side, joint, &[s], replies, Rules::ALL).is_empty()
}

/// The slots of `side`'s joint whose action is dead (doubles; empty when none is).
pub fn joint_dead_slots(sim: &mut Sim, bk: B256, side: u8, joint: Joint, replies: &[Joint]) -> Vec<usize> {
    dead_slots(sim, bk, side, joint, &[0, 1], replies, Rules::ALL)
}

/// The slots among `slots` whose move is dead. Each (reply, roll) forks the joint once and, per
/// slot still in question, the joint with that slot resting: a slot leaves at its first change.
fn dead_slots(sim: &mut Sim, bk: B256, side: u8, joint: Joint, slots: &[usize], replies: &[Joint], rules: Rules) -> Vec<usize> {
    let lanes = active_slots(sim, bk);
    let ko = side_ko_bitmap(sim, bk, side);
    let pick = |s: usize| if s == 0 { joint.0 } else { joint.1 };
    // Slots playing a move, or resting at the stamina cap, with a live mon in the lane (a KO'd mon
    // left standing in its lane, or an empty one, makes no decision).
    let mut open: Vec<(usize, (u8, usize))> = slots
        .iter()
        .filter_map(|&s| {
            let mon = lanes[side_slots(side)[s]];
            (mon != EMPTY_LANE && ko & (1 << mon) == 0).then_some((s, (side, mon as usize)))
        })
        .filter(|&(s, (_, mon))| pick(s).move_index < 4 || (rules.rest && pick(s).move_index == NO_OP_INDEX && capped(sim, bk, side, mon)))
        .collect();
    let owns: Vec<(usize, Option<Own>)> = open
        .iter()
        .map(|&(s, (_, mon))| (s, if rules.bookkeeping && pick(s).move_index < 4 { own_of(sim, bk, side, mon, pick(s).move_index) } else { None }))
        .collect();
    let own = |s: usize| owns.iter().find(|x| x.0 == s).and_then(|x| x.1);
    if replies.is_empty() {
        return Vec::new();
    }
    let word = |j: Joint, salt: u128| pack_side(j.0.move_index, j.0.extra_data, j.1.move_index, j.1.extra_data, salt);
    for (r, &o) in replies.iter().enumerate() {
        for k in 0..if r == 0 { ROLLS } else { 1 } {
            if open.is_empty() {
                return Vec::new();
            }
            let (s0, s1) = salt_pair(sim, bk, k);
            let actors: Vec<(u8, usize)> = open.iter().map(|x| x.1).collect();
            let fc = sim.fork_counter();
            let still = catch_unwind(AssertUnwindSafe(|| {
                let fork = |sim: &mut Sim, mine: Joint| {
                    let (w0, w1) = if side == 0 { (word(mine, s0), word(o, s1)) } else { (word(o, s0), word(mine, s1)) };
                    let k = sim.apply_hypothetical_slot(bk, w0, w1);
                    outcome(sim, k, &actors)
                };
                let a = fork(sim, joint);
                let still: Vec<bool> = (0..open.len())
                    .map(|i| {
                        let s = open[i].0;
                        // A move is compared with a rest, a rest with no submission at all.
                        let instead = if pick(s).move_index == NO_OP_INDEX { NOTHING } else { Mv::NO_OP };
                        let p = fork(sim, if s == 0 { (instead, joint.1) } else { (joint.0, instead) });
                        same(sim, &a, p, &actors, i, own(s))
                    })
                    .collect();
                sim.dispose_fork(a.key);
                still
            }));
            if still.is_err() {
                sim.world.reset_transient();
            }
            sim.set_fork_counter(fc);
            // A panicking fork reads as a change: nothing is called dead on its account.
            let still = still.unwrap_or_else(|_| vec![false; open.len()]);
            open = open.into_iter().zip(still).filter(|(_, d)| *d).map(|(x, _)| x).collect();
        }
    }
    open.into_iter().map(|(s, _)| s).collect()
}

/// The opposing joints a doubles check holds fixed: both slots resting, then up to
/// [`DOUBLES_REPLIES`] of `candidates` (most threatening first) that switch neither slot.
pub fn doubles_replies(candidates: impl IntoIterator<Item = Joint>) -> Vec<Joint> {
    let rest = (Mv::NO_OP, Mv::NO_OP);
    let mut out = vec![rest];
    let stays = |j: &Joint| j.0.move_index != crate::view::SWITCH_MOVE_INDEX && j.1.move_index != crate::view::SWITCH_MOVE_INDEX;
    out.extend(candidates.into_iter().filter(|j| *j != rest && stays(j)).take(DOUBLES_REPLIES));
    out
}

/// The fizzle audit behind `bench --fizzle`: on every free turn (both sides acting, past the lead
/// pick), each acting slot's action is checked as the personas check theirs, against the
/// opponent's actual action. One line per side per free turn:
/// `game  turn  side  pilot  slot:mon id:action:verdict ...`, where verdict is `-` (live), or for a
/// dead action its kind: `P` (a rest at the stamina cap that changes nothing), `B` (a move whose
/// only change is its own bookkeeping, e.g. Snack Break at full HP), `Z` (the mon was
/// asleep or zapped, or put to sleep before it acted), `K` (it fell before it acted), `T` (its
/// target fell before it landed) or `D` (it acted and changed nothing). A dead move's verdict carries a fifth field: `1` when the decider
/// could have seen it was dead (the check the personas run with the seat's information: the
/// reveal, or blind every reply that stays in), `0` when only the opponent's actual action made it
/// dead.
pub struct Audit<'a> {
    game: usize,
    pilots: [&'a str; 2],
    /// The seat that sees the reveal (None = blind).
    peek_seat: Option<u8>,
    pub text: String,
}

impl<'a> Audit<'a> {
    pub fn new(game: usize, pilots: [&'a str; 2], peek_seat: Option<u8>) -> Self {
        Audit { game, pilots, peek_seat, text: String::new() }
    }
}

/// An action's name for the audit: the move's name, `rest`, or `switch`.
fn label(sim: &mut Sim, bk: B256, side: u8, mon: usize, m: Mv) -> String {
    match m.move_index {
        i if i < 4 => move_slot(sim, Seat { cpu: 1 }, bk, side, mon, i as usize)
            .and_then(crate::roster::move_name_of)
            .unwrap_or("?")
            .to_string(),
        NO_OP_INDEX => "rest".to_string(),
        _ => "switch".to_string(),
    }
}

/// Why a dead move changed nothing (the [`Audit`] verdicts): `Z` (asleep or zapped before the turn,
/// or put to sleep before it acted), `K` (knocked out before it acted), `T` (its target, the
/// opposing mon it aims at, fell before it landed: in doubles usually to the ally's hit) or `D`.
/// `pass` forks the turn with the mon resting (the first salt pair).
fn cause(sim: &mut Sim, bk: B256, actor: (u8, usize), target: Option<usize>, pass: impl FnOnce(&mut Sim) -> B256) -> &'static str {
    let obs = Seat { cpu: 1 };
    let stopped = |sim: &mut Sim, k: B256| {
        let ko = side_ko_bitmap(sim, k, actor.0);
        let snap = read_team(sim, k, U256::from(actor.0), ko, 0)[actor.1];
        crate::view::skips_turn(crate::view::mon_status_class(sim, obs, k, actor.0, actor.1), &snap)
    };
    if stopped(sim, bk) {
        return "Z";
    }
    let fc = sim.fork_counter();
    let after = catch_unwind(AssertUnwindSafe(|| {
        let k = pass(sim);
        let fell = side_ko_bitmap(sim, k, actor.0) & (1 << actor.1) != 0;
        let slept = stopped(sim, k);
        let downed = |sim: &mut Sim, key: B256| target.is_some_and(|t| side_ko_bitmap(sim, key, 1 - actor.0) & (1 << t) != 0);
        let target_fell = downed(sim, k) && !downed(sim, bk);
        sim.dispose_fork(k);
        (fell, slept, target_fell)
    }));
    if after.is_err() {
        sim.world.reset_transient();
    }
    sim.set_fork_counter(fc);
    match after {
        Ok((true, _, _)) => "K",
        Ok((_, true, _)) => "Z",
        Ok((_, _, true)) => "T",
        _ => "D",
    }
}

impl Observer for Audit<'_> {
    fn before_execute(&mut self, sim: &mut Sim, turn: &Turn) {
        let bk = sim.battle_key;
        if turn.flag != 2 || turn_id(sim, bk) == 0 {
            return;
        }
        let (Some(a0), Some(a1)) = (turn.moves[0], turn.moves[1]) else { return };
        let acts = [a0, a1];
        let mon_id = |sim: &mut Sim, side: u8, mon: usize| sim.mon_id_phys(U256::from(side), mon);
        for side in 0..2u8 {
            let mut line = format!("{}\t{}\t{}\t{}", self.game, turn.t, side, self.pilots[side as usize]);
            match (sim.mode(), acts[side as usize], acts[1 - side as usize]) {
                (BattleMode::Singles, Action::Single(mv), Action::Single(theirs)) => {
                    let seat = Seat { cpu: side };
                    let (_, me) = active_mon_indices(sim, seat, bk);
                    let dead = singles_dead(sim, seat, bk, mv, Some(theirs));
                    let v = if dead {
                        let reveal = (self.peek_seat == Some(side)).then_some(theirs);
                        let seen = if singles_dead(sim, seat, bk, mv, reveal) { ":1" } else { ":0" };
                        let (s0, s1) = salt_pair(sim, bk, 0);
                        let front = active_mon_indices(sim, seat, bk).0;
                        let h = |m: Mv, salt: u128| Some(HypoMove { move_index: m.move_index, salt, extra_data: m.extra_data });
                        let (p0, p1) = if side == 0 { (h(Mv::NO_OP, s0), h(theirs, s1)) } else { (h(theirs, s0), h(Mv::NO_OP, s1)) };
                        let why = if mv.move_index == NO_OP_INDEX {
                            "P"
                        } else if !singles_dead_as(sim, seat, bk, mv, Some(theirs), Rules::STRICT) {
                            "B"
                        } else {
                            cause(sim, bk, (side, me), Some(front), |sim| sim.apply_hypothetical_from(bk, p0, p1))
                        };
                        format!("{why}{seen}")
                    } else {
                        "-".to_string()
                    };
                    let _ = write!(line, "\t0:{}:{}:{v}", mon_id(sim, side, me), label(sim, bk, side, me, mv));
                }
                (BattleMode::Doubles, mine, theirs) => {
                    let (mine, theirs) = (mine.slots(), theirs.slots());
                    let lanes = active_slots(sim, bk);
                    let ko = side_ko_bitmap(sim, bk, side);
                    for s in 0..2 {
                        let mon = lanes[side_slots(side)[s]];
                        if mon == EMPTY_LANE || ko & (1 << mon) != 0 {
                            continue; // no live mon in the lane: its submission is not a decision
                        }
                        let (m, mon) = (mine[s], mon as usize);
                        let dead = slot_dead(sim, bk, side, (mine[0], mine[1]), s, &[(theirs[0], theirs[1])]);
                        let v = if dead {
                            let replies = doubles_replies(crate::doubles::side_joint(sim, bk, 1 - side, 0));
                            // The opposing mon the move's target nibble names, if any.
                            let aim = side_slots(1 - side)
                                .into_iter()
                                .find(|&abs| (m.extra_data >> 12) & (1 << abs) != 0)
                                .map(|abs| lanes[abs])
                                .filter(|&l| l != EMPTY_LANE)
                                .map(|l| l as usize);
                            let seen = if slot_dead(sim, bk, side, (mine[0], mine[1]), s, &replies) { ":1" } else { ":0" };
                            let pass = if s == 0 { (Mv::NO_OP, mine[1]) } else { (mine[0], Mv::NO_OP) };
                            let (s0, s1) = salt_pair(sim, bk, 0);
                            let word = |j: (Mv, Mv), salt: u128| pack_side(j.0.move_index, j.0.extra_data, j.1.move_index, j.1.extra_data, salt);
                            let (w0, w1) = if side == 0 { (word(pass, s0), word((theirs[0], theirs[1]), s1)) } else { (word((theirs[0], theirs[1]), s0), word(pass, s1)) };
                            let joint = (mine[0], mine[1]);
                            let why = if m.move_index == NO_OP_INDEX {
                                "P"
                            } else if dead_slots(sim, bk, side, joint, &[s], &[(theirs[0], theirs[1])], Rules::STRICT).is_empty() {
                                "B"
                            } else {
                                cause(sim, bk, (side, mon), aim, |sim| sim.apply_hypothetical_slot(bk, w0, w1))
                            };
                            format!("{why}{seen}")
                        } else {
                            "-".to_string()
                        };
                        let _ = write!(line, "\t{s}:{}:{}:{v}", mon_id(sim, side, mon), label(sim, bk, side, mon, m));
                    }
                }
                _ => continue,
            }
            line.push('\n');
            self.text.push_str(&line);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bot::BattleMode;
    use crate::roster::{address_book, load_roster, Roster};
    use crate::view::{capture_view, SWITCH_MOVE_INDEX};
    use chomp_engine::Structs::Mon;

    /// A mon by name, its first lanes equipped with the named catalog moves (the rest default).
    fn mon(r: &Roster, name: &str, moves: &[&str]) -> (u32, Mon) {
        let m = r.mons.iter().find(|m| m.name == name).unwrap_or_else(|| panic!("{name}"));
        let mut t = crate::draft::build_team_mon(m);
        for (lane, mv) in moves.iter().enumerate() {
            t.moves[lane] = m.catalog.iter().find(|c| c.name == *mv).unwrap_or_else(|| panic!("{name}: {mv}")).word;
        }
        (m.id, t)
    }

    /// A battle after the leads: p0 leads `p0` (and in doubles `p0b`), p1 leads `p1` (`p1b`); the
    /// benches are filled with other mons.
    fn battle(r: &Roster, mode: BattleMode, leads: [Vec<(u32, Mon)>; 2]) -> Sim {
        let used: Vec<u32> = leads.iter().flatten().map(|(id, _)| *id).collect();
        let mut filler = r.mons.iter().filter(|m| !used.contains(&m.id)).map(|m| (m.id, crate::draft::build_team_mon(m)));
        let teams: [Vec<(u32, Mon)>; 2] = leads.map(|mut t| {
            while t.len() < 4 {
                t.push(filler.next().expect("enough mons"));
            }
            t
        });
        let ids = teams.clone().map(|t| t.iter().map(|(id, _)| *id).collect::<Vec<_>>());
        let mons = teams.map(|t| t.into_iter().map(|(_, m)| m).collect::<Vec<_>>());
        let mut sim = Sim::new(mode, mons, ids, &address_book(), crate::sim::Field::None);
        match mode {
            BattleMode::Singles => sim.execute_turn(SWITCH_MOVE_INDEX, 1, 0, SWITCH_MOVE_INDEX, 2, 0),
            BattleMode::Doubles => {
                let lead = |salt| pack_side(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1, salt);
                sim.execute_slot_turn(lead(1), lead(2));
            }
        }
        sim
    }

    const CPU: Seat = Seat { cpu: 1 };
    const REST: Option<Mv> = Some(Mv::NO_OP);

    fn lane(i: u8) -> Mv {
        Mv { move_index: i, extra_data: 0 }
    }

    /// Singles: the CPU (p1) plays `cpu`, the opponent `opp`, salts fixed.
    fn turn(sim: &mut Sim, opp: Mv, cpu: Mv) {
        sim.execute_turn(opp.move_index, 7, opp.extra_data, cpu.move_index, 8, cpu.extra_data);
    }

    fn dead(sim: &mut Sim, mv: Mv, reveal: Option<Mv>) -> bool {
        let bk = sim.battle_key;
        singles_dead(sim, CPU, bk, mv, reveal)
    }

    /// Loop fires once per switch-in: live on the first cast, dead after it (the reveal or blind),
    /// and live again after a switch out and back in.
    #[test]
    fn loop_is_dead_once_used_this_stint() {
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &[])], vec![mon(&r, "Iblivion", &["Loop"])]]);
        assert!(!dead(&mut sim, lane(0), REST), "the first Loop boosts");
        turn(&mut sim, Mv::NO_OP, lane(0));
        assert!(dead(&mut sim, lane(0), REST), "a second Loop this stint does nothing");
        assert!(dead(&mut sim, lane(0), None), "dead blind too: against every reply that stays in");
        assert!(!dead(&mut sim, Mv { move_index: SWITCH_MOVE_INDEX, extra_data: 1 }, REST), "a switch is never dead");
        turn(&mut sim, Mv::NO_OP, Mv { move_index: SWITCH_MOVE_INDEX, extra_data: 1 });
        turn(&mut sim, Mv::NO_OP, Mv { move_index: SWITCH_MOVE_INDEX, extra_data: 0 });
        assert!(!dead(&mut sim, lane(0), REST), "re-armed by the switch out");
    }

    /// Iron Wall adds its effect once per stint (and its 20% heal with it): the second cast is dead.
    #[test]
    fn a_second_iron_wall_is_dead() {
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &[])], vec![mon(&r, "Aurox", &["Iron Wall"])]]);
        assert!(!dead(&mut sim, lane(0), REST));
        turn(&mut sim, Mv::NO_OP, lane(0));
        assert!(dead(&mut sim, lane(0), REST));
        assert!(dead(&mut sim, lane(0), None));
    }

    /// One status per mon: Chill Out on a frostbitten target is dead, an attack on it is not.
    #[test]
    fn status_on_an_afflicted_target_is_dead() {
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &[])], vec![mon(&r, "Pengym", &["Chill Out", "Pistol Squat"])]]);
        assert!(!dead(&mut sim, lane(0), REST));
        turn(&mut sim, Mv::NO_OP, lane(0));
        assert!(dead(&mut sim, lane(0), REST));
        assert!(!dead(&mut sim, lane(1), REST), "an attack still lands");
    }

    /// A field already up: Chain Expansion is a single global instance.
    #[test]
    fn a_field_already_up_is_dead() {
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &[])], vec![mon(&r, "Inutia", &["Chain Expansion"])]]);
        assert!(!dead(&mut sim, lane(0), REST));
        turn(&mut sim, Mv::NO_OP, lane(0));
        assert!(dead(&mut sim, lane(0), REST));
    }

    /// Heals with nothing to do: Gilded Recovery with no status on the team is dead. Snack Break at
    /// full HP is not: it heals nothing but spends one of its halving heals (a change, if a bad one).
    #[test]
    fn heals_with_nothing_to_heal() {
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &[])], vec![mon(&r, "Aurox", &["Gilded Recovery"])]]);
        assert!(dead(&mut sim, lane(0), REST), "nothing to cure");
    }

    /// A move's own bookkeeping is not a change: Snack Break at full HP only bumps its own halving
    /// counter (a globalKV entry keyed by the mon and the move), so it is dead; hurt, it heals. Iron
    /// Wall's and Loop's first casts add their effect, so they stay live.
    #[test]
    fn own_bookkeeping_is_not_a_change() {
        let r = load_roster(&crate::cli::chomp_root());
        let foe = || vec![mon(&r, "Gorillax", &["Throw Pebble"])];
        let mut sim = battle(&r, BattleMode::Singles, [foe(), vec![mon(&r, "Sofabbi", &["Snack Break"])]]);
        assert!(dead(&mut sim, lane(0), REST), "full HP: only the counter moves");
        let bk = sim.battle_key;
        assert!(!singles_dead_as(&mut sim, CPU, bk, lane(0), REST, Rules::STRICT), "the counter is a change to the strict check");
        turn(&mut sim, lane(0), Mv::NO_OP);
        assert!(!dead(&mut sim, lane(0), REST), "hurt: it heals");
        let mut sim = battle(&r, BattleMode::Singles, [foe(), vec![mon(&r, "Aurox", &["Iron Wall"])]]);
        assert!(!dead(&mut sim, lane(0), REST), "Iron Wall's first cast adds its effect");
        let mut sim = battle(&r, BattleMode::Singles, [foe(), vec![mon(&r, "Iblivion", &["Loop"])]]);
        assert!(!dead(&mut sim, lane(0), REST), "Loop's first cast boosts");
    }

    /// A rest restores stamina, so it is live below the cap; at the cap it changes nothing (against
    /// a rest or an attack) and is dead. A switch never is.
    #[test]
    fn a_rest_at_the_stamina_cap_is_dead() {
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &["Throw Pebble"])], vec![mon(&r, "Pengym", &["Pistol Squat"])]]);
        assert!(dead(&mut sim, Mv::NO_OP, REST), "full stamina, nothing else to change");
        assert!(dead(&mut sim, Mv::NO_OP, Some(lane(0))), "the attack lands either way");
        assert!(!dead(&mut sim, lane(0), REST), "the attack is live");
        turn(&mut sim, Mv::NO_OP, lane(0));
        assert!(!dead(&mut sim, Mv::NO_OP, REST), "below the cap the rest restores stamina");
        let mut sim = battle(&r, BattleMode::Doubles, [vec![mon(&r, "Gorillax", &[]), mon(&r, "Embursa", &[])], vec![mon(&r, "Pengym", &[]), mon(&r, "Aurox", &[])]]);
        let bk = sim.battle_key;
        let rest = [(Mv::NO_OP, Mv::NO_OP)];
        assert!(slot_dead(&mut sim, bk, 1, (Mv::NO_OP, Mv::NO_OP), 0, &rest), "doubles: a capped rest per slot");
    }

    /// Invoke Taboo brands the move the opponent plays this turn: dead against a rest or a switch,
    /// live against a move, and live blind (some reply of theirs makes it work).
    #[test]
    fn invoke_taboo_needs_a_move_to_taboo() {
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &[])], vec![mon(&r, "Xmon", &["Invoke Taboo"])]]);
        assert!(dead(&mut sim, lane(0), REST));
        assert!(dead(&mut sim, lane(0), Some(Mv { move_index: SWITCH_MOVE_INDEX, extra_data: 1 })));
        assert!(!dead(&mut sim, lane(0), Some(lane(0))));
        assert!(!dead(&mut sim, lane(0), None));
    }

    /// Doubles, per slot: a second Loop and a second Iron Wall are dead, whichever slot plays them;
    /// a frostbitten target's second Chill Out too.
    #[test]
    fn doubles_slots_are_checked_one_by_one() {
        let r = load_roster(&crate::cli::chomp_root());
        let opp = vec![mon(&r, "Gorillax", &[]), mon(&r, "Embursa", &[])];
        let cpu = vec![mon(&r, "Iblivion", &["Loop"]), mon(&r, "Aurox", &["Iron Wall"])];
        let mut sim = battle(&r, BattleMode::Doubles, [opp.clone(), cpu]);
        let rest = [(Mv::NO_OP, Mv::NO_OP)];
        let joint = (lane(0), lane(0));
        let bk = sim.battle_key;
        assert!(!slot_dead(&mut sim, bk, 1, joint, 0, &rest) && !slot_dead(&mut sim, bk, 1, joint, 1, &rest));
        let rest_word = pack_side(NO_OP_INDEX, 0, NO_OP_INDEX, 0, 3);
        sim.execute_slot_turn(rest_word, pack_side(0, 0, 0, 0, 4));
        let bk = sim.battle_key;
        assert!(slot_dead(&mut sim, bk, 1, joint, 0, &rest), "Loop again");
        assert!(slot_dead(&mut sim, bk, 1, joint, 1, &rest), "Iron Wall again");
        assert!(joint_dead(&mut sim, bk, 1, (lane(0), Mv::NO_OP), &rest));
        assert!(!slot_dead(&mut sim, bk, 1, (Mv::NO_OP, Mv::NO_OP), 1, &rest), "Aurox spent 3 stamina: its rest restores");

        let cpu = vec![mon(&r, "Pengym", &["Chill Out"]), mon(&r, "Aurox", &[])];
        let mut sim = battle(&r, BattleMode::Doubles, [opp, cpu]);
        let at = |abs: usize| Mv { move_index: 0, extra_data: 1 << (12 + abs) };
        let bk = sim.battle_key;
        assert!(!slot_dead(&mut sim, bk, 1, (at(0), Mv::NO_OP), 0, &rest));
        sim.execute_slot_turn(rest_word, pack_side(0, at(0).extra_data, NO_OP_INDEX, 0, 4));
        let bk = sim.battle_key;
        assert!(slot_dead(&mut sim, bk, 1, (at(0), Mv::NO_OP), 0, &rest), "the same target again");
        assert!(!slot_dead(&mut sim, bk, 1, (at(1), Mv::NO_OP), 0, &rest), "the other opposing slot is clean");
    }

    /// The band's final pick: a persona whose rule (or the shipped pick) lands on the dead Loop
    /// plays a live row instead, and a live pick is left alone.
    #[test]
    fn settle_replaces_a_dead_pick_with_a_live_row() {
        use crate::search::{decide_styled, RootValues, SearchOpts, MUNCH_SINGLES_DEPTH};
        let r = load_roster(&crate::cli::chomp_root());
        let mut sim = battle(&r, BattleMode::Singles, [vec![mon(&r, "Gorillax", &[])], vec![mon(&r, "Iblivion", &["Loop"])]]);
        turn(&mut sim, Mv::NO_OP, lane(0));
        let bk = sim.battle_key;
        let view = capture_view(&mut sim, CPU, bk);
        let mut rng = JsRng::new(1);
        let mut played = |want: Mv| {
            let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
                let i = rv.rows.iter().position(|m| *m == want).expect("row on offer");
                crate::persona::settle(sim, rv, i, &[])
            };
            let w = &crate::evaluator::HELL_WEIGHTS;
            decide_styled(&mut sim, CPU, &view, Mv::NO_OP, w, MUNCH_SINGLES_DEPTH, true, &mut rng, &SearchOpts::default(), 0.0, &mut policy)
        };
        let got = played(lane(0));
        assert_ne!(got, lane(0), "the dead Loop is replaced");
        let switch = Mv { move_index: SWITCH_MOVE_INDEX, extra_data: 1 };
        assert_eq!(played(switch), switch, "a live pick stands");
    }

    /// Every persona of both modes (orderings, plans, singles-native, duo rules, value personas)
    /// plays almost no move the audit finds dead with the persona's own information (under 1% of
    /// its decisions in singles, 3% in doubles; not counting the rest a persona falls back to when
    /// nothing live is within the margin), and the shipped searches, which are not guarded, play
    /// several: the check covers every persona path.
    #[test]
    fn every_persona_avoids_moves_it_can_see_are_dead() {
        use crate::config::{Pilot, Policy, CONFIGS};
        use crate::game::play;
        let roster = load_roster(&crate::cli::chomp_root());
        let book = address_book();
        let seen = |pilot: Pilot| -> (usize, usize) {
            let (mode, opp) = match pilot.mode() {
                BattleMode::Singles => (BattleMode::Singles, Pilot::named("search-shipped")),
                BattleMode::Doubles => (BattleMode::Doubles, Pilot::named("doubles-sparse-shipped")),
            };
            let games = if mode == BattleMode::Singles { 6 } else { 12 };
            let mut ms = crate::draft::basket(&roster, mode, games, 0xbeefcafe, 10_000, &[[opp, pilot]], false);
            if mode == BattleMode::Singles {
                ms.iter_mut().for_each(|m| m.peek_seat = Some(1));
            }
            let (mut decisions, mut dead) = (0, 0);
            for m in &ms {
                let mut audit = Audit::new(0, m.pilots.map(|p| p.name), m.peek_seat);
                play(m, &book, &mut audit);
                for line in audit.text.lines().filter(|l| l.split('\t').nth(2) == Some("1")) {
                    decisions += 1;
                    // A dead rest is what a persona plays when nothing live is within the margin.
                    dead += line.split('\t').skip(4).any(|s| s.ends_with(":1") && !s.ends_with(":P:1")) as usize;
                }
            }
            (decisions, dead)
        };
        for name in ["search-shipped", "doubles-sparse-shipped"] {
            let (n, shipped) = seen(Pilot::named(name));
            println!("{name}: {shipped} seen-dead of {n} decisions");
            assert!(shipped * 100 >= 2 * n, "the unguarded {name} plays seen-dead moves: {shipped} of {n}");
        }
        for (name, policy) in CONFIGS {
            let persona = matches!(
                policy,
                Policy::Search(Some(_)) | Policy::Solo(_) | Policy::Value(_) | Policy::DoublesSparse(Some(_)) | Policy::DoublesDuo(_)
            );
            if !persona {
                continue;
            }
            let (n, dead) = seen(Pilot::named(name));
            println!("{name}: {dead} seen-dead of {n} decisions");
            assert!(n > 50, "{name}: too few decisions ({n})");
            // Doubles: the audit's blind replies are the opponent's first joints, not the persona's
            // most threatening ones, so a few of its verdicts disagree with the persona's.
            let tolerance = if policy.mode() == BattleMode::Singles { 100 } else { 33 };
            assert!(dead * tolerance <= n, "{name}: {dead} seen-dead decisions of {n}");
        }
    }

    #[test]
    fn replies_lead_with_rest_and_skip_switches() {
        let sw = Mv { move_index: SWITCH_MOVE_INDEX, extra_data: 1 };
        let hit = Mv { move_index: 0, extra_data: 1 << 12 };
        let r = doubles_replies([(sw, hit), (hit, Mv::NO_OP), (Mv::NO_OP, Mv::NO_OP), (hit, hit)]);
        assert_eq!(r, vec![(Mv::NO_OP, Mv::NO_OP), (hit, Mv::NO_OP), (hit, hit)]);
    }
}
