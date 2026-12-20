//! Campaign runs (PLAN_ROGUELIKE.md, "The Campaign"): a player pilot through up to five sub-games
//! against CPU teams on P0's held key, through the Engine's own sub-game start. Each battle's
//! recruit, revive, heal, boon, bench swap and opponent (with its buffs baked into its stats word)
//! is one SubGameLib patch; HP, stamina, KOs and statuses carry by the Engine's boundary rules.
//!
//! The player's choices between battles are cheap fixed heuristics ([`play_run`]). Zap level 2 is
//! approximated between turns ([`Zapper`]); stats boons are written as a stats-only change
//! ([`sync_stats`]), standing in for a SET_STATS op SubGameLib doesn't have yet.

use std::collections::HashMap;

use chomp_engine::lib::SubGameLib as sg;
use chomp_engine::Constants;
use chomp_engine::Structs::{Mon, MonStats};
use chomp_rt::{Address, U256};

use crate::bot::BattleMode;
use crate::config::{promoted, Pilot};
use crate::doubles::{active_slots, side_ko_bitmap, EMPTY_LANE};
use crate::draft::{build_team_mon, draw_ids, equip_pilot_loadouts, Wrand};
use crate::game::{play_on, Match, Observer, Turn, MAX_TURNS};
use crate::replay::apply_facet;
use crate::roster::{addr_to_word, Roster};
use crate::sim::{book_addr, Sim};
use crate::view::{status_lanes, status_of};

// ── Buffs ───────────────────────────────────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Buff {
    Stamina,
    Speed,
    Hp,
    Zap,
    /// +15% / +33% attack and special attack.
    Damage,
}

pub const BUFFS: [Buff; 5] = [Buff::Stamina, Buff::Speed, Buff::Hp, Buff::Zap, Buff::Damage];

impl Buff {
    pub fn name(self) -> &'static str {
        match self {
            Buff::Stamina => "stamina",
            Buff::Speed => "speed",
            Buff::Hp => "hp",
            Buff::Zap => "zap",
            Buff::Damage => "damage",
        }
    }
}

/// The buffs a schedule's random entries draw from at `level`. The rest (HP, Zap, damage L2) are
/// elite: only fixed entries place them.
fn normal_pool(level: u8) -> &'static [Buff] {
    if level == 1 { &[Buff::Stamina, Buff::Speed, Buff::Damage] } else { &[Buff::Stamina, Buff::Speed] }
}

/// A buff at level 1 or 2, applied to every opposing mon of one battle.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct BuffLv {
    pub buff: Buff,
    pub level: u8,
}

impl BuffLv {
    pub fn label(self) -> String {
        format!("{}{}", self.buff.name(), self.level)
    }

    /// `zap2`, `speed1`, ...
    pub fn parse(s: &str) -> Option<BuffLv> {
        let (name, lv) = s.split_at(s.len().checked_sub(1)?);
        let level = lv.parse().ok().filter(|l| (1..=2).contains(l))?;
        Some(BuffLv { buff: BUFFS.into_iter().find(|b| b.name() == name)?, level })
    }
}

/// Every buff that reduces to stats, baked in the way SET_MON's stats word carries it.
pub fn buff_stats(stats: &mut MonStats, buffs: &[BuffLv]) {
    for b in buffs {
        let pct = |v: u32, l1: u32, l2: u32| v * if b.level == 1 { l1 } else { l2 } / 100;
        match b.buff {
            Buff::Stamina => stats.stamina += b.level as u32,
            Buff::Speed => stats.speed = pct(stats.speed, 133, 150),
            Buff::Hp => stats.hp = pct(stats.hp, 133, 150),
            Buff::Zap => {}
            Buff::Damage => {
                stats.attack = pct(stats.attack, 115, 133);
                stats.specialAttack = pct(stats.specialAttack, 115, 133);
            }
        }
    }
}

fn zap_level(buffs: &[BuffLv]) -> u8 {
    buffs.iter().filter(|b| b.buff == Buff::Zap).map(|b| b.level).max().unwrap_or(0)
}

/// Zap on the player's side. Level 1 is the plan's after-send-in ADD_EFFECT on the lead (both in
/// doubles). Level 2 zaps every mon that enters a player slot, forced replacements included,
/// applied after the turn it entered on (SwitchInEffect zaps on entry).
struct Zapper {
    level: u8,
    effect: Address,
    seen: [u32; 2],
}

impl Observer for Zapper {
    fn after_execute(&mut self, sim: &mut Sim, turn: &Turn) {
        if self.level == 0 || sim.winner_index() != 2 {
            return;
        }
        let key = sim.battle_key;
        let slots = active_slots(sim, key);
        let ko = side_ko_bitmap(sim, key, 0);
        let n = if sim.mode() == BattleMode::Singles { 1 } else { 2 };
        let mut ops = Vec::new();
        for s in 0..n {
            let m = slots[s];
            let live = m != EMPTY_LANE && ko & (1 << m) == 0;
            let zap = if self.level == 1 { turn.t == 0 } else { m != self.seen[s] };
            if live && zap {
                ops.extend(add_effect(0, m as u8, self.effect));
            }
        }
        self.seen = [slots[0], slots[1]];
        if !ops.is_empty() {
            sim.apply_ops(ops);
        }
    }
}

// ── SubGameLib words ────────────────────────────────────────────────────────────────────────────

fn header(mode: BattleMode, reset: bool, p0: usize, p1: usize) -> U256 {
    let mode = if mode == BattleMode::Singles { Constants::BATTLE_MODE_SINGLES } else { Constants::BATTLE_MODE_DOUBLES };
    let flags = if reset { sg::FLAG_RESET } else { U256::ZERO };
    (U256::from(mode) << 160) | (flags << 168) | (U256::from(p0 as u64) << 176) | (U256::from(p1 as u64) << 184)
}

fn head(op: U256, side: u8, lane: u8, payload: U256) -> U256 {
    op | (U256::from(side) << 8) | (U256::from(lane) << 16) | (payload << 24)
}

/// MonStats' storage word, as the Engine reads it back.
fn stats_word(s: &MonStats) -> U256 {
    U256::from(s.hp)
        | (U256::from(s.stamina) << 32)
        | (U256::from(s.speed) << 64)
        | (U256::from(s.attack) << 96)
        | (U256::from(s.defense) << 128)
        | (U256::from(s.specialAttack) << 160)
        | (U256::from(s.specialDefense) << 192)
        | (U256::from(s.type1 as u8) << 224)
        | (U256::from(s.type2 as u8) << 232)
        | (U256::from(s.critBonus) << 240)
}

/// SET_MON: resets the lane, so the mon arrives at full HP and stamina.
fn set_mon(side: u8, lane: usize, m: &Mon) -> Vec<U256> {
    let mut v = vec![head(sg::OP_SET_MON, side, lane as u8, U256::ZERO), stats_word(&m.stats), m.ability];
    v.extend((0..4).map(|i| m.moves.get(i).copied().unwrap_or(U256::ZERO)));
    v
}

/// SET_STATE with deltas from max (None leaves the field alone).
fn set_state(lane: usize, hp_delta: Option<i32>, stamina_delta: Option<i32>) -> U256 {
    let fields = hp_delta.map_or(U256::ZERO, |_| sg::STATE_HP) | stamina_delta.map_or(U256::ZERO, |_| sg::STATE_STAMINA);
    let payload = fields | (U256::from(hp_delta.unwrap_or(0) as u32) << 8) | (U256::from(stamina_delta.unwrap_or(0) as u32) << 40);
    head(sg::OP_SET_STATE, 0, lane as u8, payload)
}

fn add_effect(side: u8, lane: u8, effect: Address) -> [U256; 2] {
    [head(sg::OP_ADD_EFFECT, side, lane, addr_to_word(effect)), U256::ZERO]
}

fn swap_lanes(a: usize, b: usize) -> U256 {
    head(sg::OP_SWAP_LANES, 0, a as u8, U256::from(b))
}

// ── Teams ───────────────────────────────────────────────────────────────────────────────────────

fn bst(s: &MonStats) -> u32 {
    s.hp + s.attack + s.defense + s.specialAttack + s.specialDefense + s.speed
}

/// A mon with its id, as the run holds it (unbuffed words).
#[derive(Clone)]
pub struct Unit {
    pub id: u32,
    pub mon: Mon,
}

/// Starter offers: `n` random mons on their default loadouts with a rolled facet.
fn starters(roster: &Roster, n: usize, rng: &mut Wrand) -> Vec<Unit> {
    draw_ids(roster, n, rng)
        .into_iter()
        .map(|id| {
            let mut mon = build_team_mon(roster.mon_by_id(id).expect("roster id"));
            apply_facet(&mut mon.stats, 1 + rng.pick(12) as u8);
            Unit { id, mon }
        })
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tier {
    /// One-ply greedy (singles) / doubles-medium; below the tiers the campaign offers today.
    Medium,
    Persona,
    Hard,
    Hell,
    /// The named CPUs set in this mask over [`crate::config::CONFIGS`]; a mode none of them plays
    /// draws from the promoted personas.
    Set(u64),
}

impl Tier {
    pub fn parse(s: &str) -> Option<Tier> {
        match s {
            "medium" => Some(Tier::Medium),
            "persona" => Some(Tier::Persona),
            "hard" => Some(Tier::Hard),
            "hell" => Some(Tier::Hell),
            _ => {
                let mut mask = 0u64;
                for name in s.split('+') {
                    mask |= 1 << crate::config::CONFIGS.iter().position(|(n, _)| *n == name)?;
                }
                Some(Tier::Set(mask))
            }
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Tier::Medium => "medium",
            Tier::Persona => "persona",
            Tier::Hard => "hard",
            Tier::Hell => "hell",
            Tier::Set(_) => "set",
        }
    }

    /// The tier's CPU in `mode`; a persona is drawn from the promoted ones.
    pub fn pilot(self, mode: BattleMode, rng: &mut Wrand) -> Pilot {
        let singles = mode == BattleMode::Singles;
        Pilot::named(match self {
            Tier::Medium if singles => "greedy",
            Tier::Medium => "doubles-medium",
            Tier::Hard if singles => "heuristic",
            Tier::Hard => "doubles-hard",
            Tier::Hell if singles => "search-shipped",
            Tier::Hell => "doubles-sparse-shipped",
            Tier::Persona => {
                let names = promoted(mode);
                names[rng.pick(names.len())]
            }
            Tier::Set(mask) => {
                let names: Vec<&str> = crate::config::CONFIGS.iter().enumerate().filter(|(i, (_, p))| mask >> i & 1 == 1 && p.mode() == mode).map(|(_, (n, _))| *n).collect();
                if names.is_empty() {
                    return Tier::Persona.pilot(mode, rng);
                }
                names[rng.pick(names.len())]
            }
        })
    }
}

/// One offered opponent: its CPU, its team (unbuffed, the pilot's own loadouts) and its buffs.
#[derive(Clone)]
pub struct Opp {
    pub mode: BattleMode,
    pub pilot: Pilot,
    pub team: Vec<Unit>,
    pub buffs: Vec<BuffLv>,
}

impl Opp {
    /// A random team of `size` for `pilot`, equipped as the pilot equips a drafted team.
    pub fn draw(roster: &Roster, pilot: Pilot, mode: BattleMode, size: usize, rng: &mut Wrand, wseed: u32, draft: usize) -> Opp {
        let ids = draw_ids(roster, size, rng);
        let team: Vec<Mon> = ids.iter().map(|&id| build_team_mon(roster.mon_by_id(id).unwrap())).collect();
        let mut m = Match { seed: 0, max_turns: 0, mode, field: crate::sim::Field::None, teams: [Vec::new(), team], ids: [Vec::new(), ids], pilots: [pilot, pilot], peek_seat: None };
        equip_pilot_loadouts(roster, &mut m, wseed, draft);
        let [_, team] = m.teams;
        let [_, ids] = m.ids;
        Opp { mode, pilot, team: ids.into_iter().zip(team).map(|(id, mon)| Unit { id, mon }).collect(), buffs: Vec::new() }
    }

    fn bst(&self) -> u32 {
        self.team.iter().map(|u| bst(&u.mon.stats)).sum()
    }

    /// The SET_MON ops for every side-1 lane, and the buffed mons they write.
    fn patch(&self) -> (Vec<U256>, Vec<Mon>) {
        let mut ops = Vec::new();
        let mut mons = Vec::new();
        for (lane, u) in self.team.iter().enumerate() {
            let mut mon = u.mon.clone();
            buff_stats(&mut mon.stats, &self.buffs);
            ops.extend(set_mon(1, lane, &mon));
            mons.push(mon);
        }
        (ops, mons)
    }
}

// ── Player lanes ────────────────────────────────────────────────────────────────────────────────

/// A player lane: its mon and carried state, read off the held key after each battle and kept
/// current through the patch the player is building.
#[derive(Clone)]
struct Lane {
    unit: Unit,
    hp: i64,
    stamina: i64,
    ko: bool,
    /// No status, so a Bless can land.
    clean: bool,
}

impl Lane {
    fn fresh(unit: Unit) -> Lane {
        let (hp, stamina) = (unit.mon.stats.hp as i64, unit.mon.stats.stamina as i64);
        Lane { unit, hp, stamina, ko: false, clean: true }
    }

    fn max_hp(&self) -> i64 {
        self.unit.mon.stats.hp as i64
    }

    fn max_stamina(&self) -> i64 {
        self.unit.mon.stats.stamina as i64
    }

    fn frac(&self) -> f64 {
        if self.ko { 0.0 } else { self.hp as f64 / self.max_hp() as f64 }
    }

    /// How much the lane is worth fielding: effective stat total, a KO'd mon last.
    fn fitness(&self) -> f64 {
        if self.ko { -1.0 } else { self.frac() * bst(&self.unit.mon.stats) as f64 }
    }

    /// SET_STATE on lane `i` to absolute HP / stamina, mirrored here.
    fn set(&mut self, i: usize, hp: Option<i64>, stamina: Option<i64>) -> U256 {
        if let Some(h) = hp {
            (self.hp, self.ko) = (h, h <= 0);
        }
        if let Some(s) = stamina {
            self.stamina = s;
        }
        set_state(i, hp.map(|h| (h - self.max_hp()) as i32), stamina.map(|s| (s - self.max_stamina()) as i32))
    }
}

fn fittest(lanes: &[Lane], ix: impl Iterator<Item = usize>) -> Option<usize> {
    ix.max_by(|&a, &b| lanes[a].fitness().total_cmp(&lanes[b].fitness()))
}

fn weakest(lanes: &[Lane], ix: impl Iterator<Item = usize>) -> Option<usize> {
    ix.min_by(|&a, &b| lanes[a].fitness().total_cmp(&lanes[b].fitness()))
}

/// Refresh every lane's HP, stamina, KO and status from the held key.
fn read_lanes(sim: &mut Sim, lanes: &mut [Lane]) {
    let key = sim.battle_key;
    let statuses = status_lanes(sim, key);
    let sk = sim.storage_key(key);
    let norm = |d: i32| if d == Constants::CLEARED_MON_STATE_SENTINEL { 0 } else { d as i64 };
    for (i, l) in lanes.iter_mut().enumerate() {
        let (hp_d, st_d, ko) = sim.world.Engine.battleConfig.read(&sk, |c| (c.p0States[i].hpDelta, c.p0States[i].staminaDelta, c.p0States[i].isKnockedOut));
        (l.hp, l.stamina, l.ko) = (l.max_hp() + norm(hp_d), l.max_stamina() + norm(st_d), ko);
        l.clean = status_of(statuses, U256::ZERO, i) == 0;
    }
}

/// Write each lane's stats word where the run changed it, keeping its state, status and effects:
/// what a stats-only patch op would do. Current stamina is unchanged.
fn sync_stats(sim: &mut Sim, lanes: &[Lane]) {
    let key = sim.battle_key;
    let sk = sim.storage_key(key);
    let cfg = sim.world.Engine.battleConfig.get_mut(&sk);
    for (i, l) in lanes.iter().enumerate() {
        let (old, new) = (&cfg.p0Team[i].stats, &l.unit.mon.stats);
        if (old.stamina, old.critBonus) == (new.stamina, new.critBonus) {
            continue;
        }
        let grew = new.stamina as i32 - old.stamina as i32;
        (cfg.p0Team[i].stats.stamina, cfg.p0Team[i].stats.critBonus) = (new.stamina, new.critBonus);
        let st = &mut cfg.p0States[i];
        let base = if st.staminaDelta == Constants::CLEARED_MON_STATE_SENTINEL { 0 } else { st.staminaDelta };
        st.staminaDelta = base - grew;
    }
}

// ── Battles ─────────────────────────────────────────────────────────────────────────────────────

/// Play one sub-game: `player_ops` (recruits, heals, swaps) then the opponent's lanes, then the
/// battle. The player fields lanes below `size`. Returns the winning seat (None on the turn cap).
/// A singles CPU sees the player's committed move, as munch ships it.
#[allow(clippy::too_many_arguments)]
fn play_battle(sim: &mut Sim, zap: Address, player: Pilot, lanes: &[Lane], size: usize, opp: &Opp, mut patch: Vec<U256>, reset: bool, seed: u32) -> Option<u8> {
    let (opp_ops, opp_team) = opp.patch();
    patch.extend(opp_ops);
    let fielded = &lanes[..size];
    let teams = [fielded.iter().map(|l| l.unit.mon.clone()).collect(), opp_team];
    let ids = [fielded.iter().map(|l| l.unit.id).collect(), opp.team.iter().map(|u| u.id).collect()];
    sim.start_sub_game(header(opp.mode, reset, size, opp.team.len()), patch, &teams, ids);
    sync_stats(sim, lanes);
    let m = Match {
        seed,
        max_turns: MAX_TURNS,
        mode: opp.mode,
        field: crate::sim::Field::None,
        teams,
        ids: [Vec::new(), Vec::new()],
        pilots: [player, opp.pilot],
        peek_seat: (opp.mode == BattleMode::Singles).then_some(1),
    };
    let mut zapper = Zapper { level: zap_level(&opp.buffs), effect: zap, seen: [EMPTY_LANE; 2] };
    play_on(sim, &m, &mut zapper).winner
}

// ── Runs ────────────────────────────────────────────────────────────────────────────────────────

/// Starters kept (one more is offered), lanes the run holds (fielded plus bench), and the battle
/// whose win brings the boon.
const START: usize = 2;
const ROSTER_CAP: usize = 5;
const BOON_AFTER: usize = 3;

/// One battle of the run script: the player's fielded size and each offer's mode (None: a coin flip).
pub struct Stage {
    pub size: usize,
    pub modes: &'static [Option<BattleMode>],
}

const S: Option<BattleMode> = Some(BattleMode::Singles);
const D: Option<BattleMode> = Some(BattleMode::Doubles);

pub const STAGES: [Stage; 5] = [
    Stage { size: 2, modes: &[S] },
    Stage { size: 3, modes: &[S, D] },
    Stage { size: 4, modes: &[S, D, None] },
    Stage { size: 4, modes: &[D] },
    Stage { size: 4, modes: &[D] },
];

/// One entry of a battle's buff list: a fixed buff, or a random one from the level's normal pool
/// (distinct within the offer).
#[derive(Clone, Copy, Debug)]
pub enum BuffSpec {
    Fixed(BuffLv),
    Random(u8),
}

/// Buffs per battle. Text: five `;`-separated battles, each `-` or `+`-joined entries (`L1` a random
/// normal level-1 buff, `zap2` a fixed one), each optionally drawn with a probability (`zap2?0.25`).
#[derive(Clone, Debug)]
pub struct Schedule {
    pub name: String,
    pub battles: Vec<Vec<(BuffSpec, f64)>>,
}

impl Schedule {
    /// The named presets: `c3` (the decided schedule) and `none`.
    pub fn preset(name: &str) -> Option<&'static str> {
        match name {
            "c3" => Some("-;-;L1;L1+L1;L2+L2"),
            "none" => Some("-;-;-;-;-"),
            _ => None,
        }
    }

    pub fn parse(name: &str, text: &str) -> Result<Schedule, String> {
        let entry = |e: &str| -> Option<(BuffSpec, f64)> {
            let (e, p) = match e.trim().split_once('?') {
                Some((e, p)) => (e, p.parse().ok()?),
                None => (e.trim(), 1.0),
            };
            let spec = match e {
                "L1" => BuffSpec::Random(1),
                "L2" => BuffSpec::Random(2),
                _ => BuffSpec::Fixed(BuffLv::parse(e)?),
            };
            Some((spec, p))
        };
        let battles: Vec<Vec<(BuffSpec, f64)>> = text
            .split(';')
            .map(|b| match b.trim() {
                "-" | "" => Ok(Vec::new()),
                b => b.split('+').map(|e| entry(e).ok_or_else(|| format!("schedule {name}: bad buff {e:?}"))).collect(),
            })
            .collect::<Result<_, _>>()?;
        if battles.len() != STAGES.len() {
            return Err(format!("schedule {name}: {} battles, want {}", battles.len(), STAGES.len()));
        }
        Ok(Schedule { name: name.to_string(), battles })
    }

    fn roll(&self, k: usize, rng: &mut Wrand) -> Vec<BuffLv> {
        let mut out: Vec<BuffLv> = Vec::new();
        for &(spec, p) in &self.battles[k] {
            if p < 1.0 && rng.next() >= p {
                continue;
            }
            match spec {
                BuffSpec::Fixed(b) => out.push(b),
                BuffSpec::Random(level) => {
                    let left: Vec<Buff> = normal_pool(level).iter().copied().filter(|b| out.iter().all(|o| o.buff != *b)).collect();
                    if !left.is_empty() {
                        out.push(BuffLv { buff: left[rng.pick(left.len())], level });
                    }
                }
            }
        }
        out
    }
}

/// How the player picks among offered opponents.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OppPick {
    Random,
    /// Lowest summed buff severity ([`severity`]), then the lowest team stat total.
    Sensible,
}

impl OppPick {
    pub fn parse(s: &str) -> Option<OppPick> {
        match s {
            "random" => Some(OppPick::Random),
            "sensible" => Some(OppPick::Sensible),
            _ => None,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            OppPick::Random => "random",
            OppPick::Sensible => "sensible",
        }
    }
}

/// Win-rate points a buff costs a skilled player in one 3v3 or 4v4 battle (measured paired against
/// unbuffed): the sensible pick's ranking.
pub fn severity(b: BuffLv) -> f64 {
    match (b.buff, b.level) {
        (Buff::Stamina, 1) => 6.0,
        (Buff::Stamina, _) => 11.0,
        (Buff::Speed, 1) => 7.0,
        (Buff::Speed, _) => 10.0,
        (Buff::Hp, 1) => 20.0,
        (Buff::Hp, _) => 28.0,
        (Buff::Zap, 1) => 13.0,
        (Buff::Zap, _) => 28.5,
        // Scaled from stamina and speed by their run-level battle-4 costs in the same runs.
        (Buff::Damage, 1) => 9.0,
        (Buff::Damage, _) => 16.5,
    }
}

/// The boon after battle 3's win, on top of the heal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Boon {
    /// BlessedStatus on the fittest live mon without a status: absorbs the next hit, then heals 1/16.
    Bless,
    /// +1 max stamina for every live mon, for the rest of the run.
    Stamina,
    /// critBonus +3 (+18% crit chance at rate 5) for every live mon, stacking.
    Crit,
}

impl Boon {
    pub fn parse(s: &str) -> Option<Option<Boon>> {
        match s {
            "none" => Some(None),
            "bless" => Some(Some(Boon::Bless)),
            "stamina" => Some(Some(Boon::Stamina)),
            "crit" => Some(Some(Boon::Crit)),
            _ => None,
        }
    }
}

/// The run's rules that stay open for tuning; the default is the decided run.
#[derive(Clone, Copy, Debug)]
pub struct Rules {
    /// Opposing team size per battle.
    pub opp_sizes: [usize; 5],
    /// Each win revives the KO'd mons at this percent of max HP (rounded up) and 3 stamina; 0: none.
    pub revive_hp: i64,
    pub boon: Option<Boon>,
}

impl Default for Rules {
    fn default() -> Rules {
        Rules { opp_sizes: [2, 3, 3, 4, 4], revive_hp: 1, boon: Some(Boon::Bless) }
    }
}

pub struct RunCfg<'a> {
    pub roster: &'a Roster,
    pub book: &'a HashMap<String, Address>,
    pub player: Tier,
    /// The opponents' tier per battle.
    pub tiers: [Tier; 5],
    pub rules: Rules,
    pub schedule: &'a Schedule,
    pub pick: OppPick,
}

/// What happened in one battle of a run.
#[derive(Clone, Debug)]
pub struct BattleLog {
    pub mode: BattleMode,
    pub opp: &'static str,
    pub buffs: Vec<BuffLv>,
    pub won: bool,
}

/// A run's battles, in order; it stops at the first loss.
#[derive(Clone, Debug, Default)]
pub struct RunLog {
    pub battles: Vec<BattleLog>,
}

impl RunLog {
    pub fn cleared(&self) -> usize {
        self.battles.iter().take_while(|b| b.won).count()
    }
}

fn boon_ops(boon: Boon, lanes: &mut [Lane], bless: Address) -> Vec<U256> {
    if boon == Boon::Bless {
        let target = fittest(lanes, (0..lanes.len()).filter(|&i| !lanes[i].ko && lanes[i].clean));
        return target.map_or(Vec::new(), |t| add_effect(0, t as u8, bless).to_vec());
    }
    for l in lanes.iter_mut().filter(|l| !l.ko) {
        match boon {
            Boon::Stamina => l.unit.mon.stats.stamina += 1,
            _ => l.unit.mon.stats.critBonus += 3,
        }
    }
    Vec::new()
}

/// The heal of the plan's three worth the most HP fraction (a stamina point counts 0.1).
fn heal_ops(lanes: &mut [Lane]) -> Vec<U256> {
    let half = |l: &Lane| l.max_hp() - l.max_hp() / 2;
    let team_hp: f64 = lanes.iter().filter(|l| !l.ko).map(|l| (half(l) - l.hp).max(0) as f64 / l.max_hp() as f64).sum();
    let team_st: f64 = lanes.iter().filter(|l| !l.ko).map(|l| (3 - l.stamina).max(0) as f64 * 0.1).sum();
    let one = |l: &Lane| (1.0 - l.frac()) + (l.max_stamina() - if l.ko { 0 } else { l.stamina }).max(0) as f64 * 0.1;
    let best = (0..lanes.len()).max_by(|&a, &b| one(&lanes[a]).total_cmp(&one(&lanes[b]))).unwrap();
    if one(&lanes[best]) >= team_hp.max(team_st) {
        let l = &mut lanes[best];
        let (hp, st) = (l.max_hp(), l.max_stamina());
        return vec![l.set(best, Some(hp), Some(st))];
    }
    let mut ops = Vec::new();
    for (i, l) in lanes.iter_mut().enumerate().filter(|(_, l)| !l.ko) {
        if team_hp >= team_st && l.hp < half(l) {
            ops.push(l.set(i, Some(half(l)), None));
        } else if team_hp < team_st && l.stamina < 3 {
            ops.push(l.set(i, None, Some(3)));
        }
    }
    ops
}

/// Play one run. Streams: `roll` draws mons, facets and modes; `brng` the offers' buffs; `crng`
/// the random pick and personas. Battle `k` of run `i` plays at game seed `seed + 8i + k`.
pub fn play_run(cfg: &RunCfg, run_seed: u32, index: usize) -> RunLog {
    let key = run_seed ^ (index as u32).wrapping_add(1).wrapping_mul(0x9e37_79b9);
    let mut roll = Wrand::new(key | 1);
    let mut brng = Wrand::new((key ^ 0x5bd1_e995) | 1);
    let mut crng = Wrand::new((key ^ 0x2545_f491) | 1);
    let player = [cfg.player.pilot(BattleMode::Singles, &mut crng), cfg.player.pilot(BattleMode::Doubles, &mut crng)];
    let (zap, bless) = (book_addr(cfg.book, "ZapStatus"), book_addr(cfg.book, "BlessedStatus"));

    // Start: one more offered than kept, the best stat totals kept.
    let mut offered = starters(cfg.roster, START + 1, &mut roll);
    offered.sort_by_key(|u| std::cmp::Reverse(bst(&u.mon.stats)));
    let mut lanes: Vec<Lane> = offered.into_iter().take(START).map(Lane::fresh).collect();
    let mut ops: Vec<U256> = lanes.iter().enumerate().flat_map(|(i, l)| set_mon(0, i, &l.unit.mon)).collect();
    let mut sim = Sim::new_run(cfg.book);
    let mut log = RunLog::default();

    for (k, stage) in STAGES.iter().enumerate() {
        let mut offers: Vec<Opp> = stage
            .modes
            .iter()
            .enumerate()
            .map(|(o, mode)| {
                let mode = mode.unwrap_or_else(|| if roll.next() < 0.5 { BattleMode::Singles } else { BattleMode::Doubles });
                let pilot = cfg.tiers[k].pilot(mode, &mut crng);
                let mut opp = Opp::draw(cfg.roster, pilot, mode, cfg.rules.opp_sizes[k], &mut roll, key, k * 4 + o);
                opp.buffs = cfg.schedule.roll(k, &mut brng);
                opp
            })
            .collect();
        let chosen = match cfg.pick {
            OppPick::Random => crng.pick(offers.len()),
            OppPick::Sensible => {
                let score = |o: &Opp| (o.buffs.iter().map(|b| severity(*b)).sum::<f64>(), o.bst());
                (0..offers.len()).min_by(|&a, &b| score(&offers[a]).partial_cmp(&score(&offers[b])).unwrap()).unwrap()
            }
        };
        let opp = offers.swap_remove(chosen);

        // Field the fittest: the weakest fielded lane trades with the fittest bench lane while that
        // is an upgrade.
        while lanes.len() > stage.size {
            let w = weakest(&lanes, 0..stage.size).unwrap();
            let b = fittest(&lanes, stage.size..lanes.len()).unwrap();
            if lanes[b].fitness() <= lanes[w].fitness() {
                break;
            }
            ops.push(swap_lanes(w, b));
            lanes.swap(w, b);
        }

        let pilot = player[(opp.mode == BattleMode::Doubles) as usize];
        let seed = run_seed.wrapping_add((index as u32).wrapping_mul(8)).wrapping_add(k as u32);
        let winner = play_battle(&mut sim, zap, pilot, &lanes, stage.size, &opp, std::mem::take(&mut ops), k == 0, seed);
        let won = winner == Some(0);
        log.battles.push(BattleLog { mode: opp.mode, opp: opp.pilot.name, buffs: opp.buffs.clone(), won });
        if !won || k + 1 == STAGES.len() {
            break;
        }

        // Recruit the beaten team's best stat total: a new lane while under the cap, else in place of
        // the weakest lane if worth more (the plan's battle-4 pick swapped in before battle 5).
        read_lanes(&mut sim, &mut lanes);
        let best = opp.team.iter().min_by_key(|u| std::cmp::Reverse(bst(&u.mon.stats))).unwrap();
        let fresh = Lane::fresh(best.clone());
        if lanes.len() < ROSTER_CAP {
            ops.extend(set_mon(0, lanes.len(), &best.mon));
            lanes.push(fresh);
        } else {
            let w = weakest(&lanes, 0..lanes.len()).unwrap();
            if fresh.fitness() > lanes[w].fitness() {
                ops.extend(set_mon(0, w, &best.mon));
                lanes[w] = fresh;
            }
        }
        // Then the revive, the heal and, after battle 3, the boon.
        if cfg.rules.revive_hp > 0 {
            for (i, l) in lanes.iter_mut().enumerate().filter(|(_, l)| l.ko) {
                let hp = (l.max_hp() * cfg.rules.revive_hp + 99) / 100;
                ops.push(l.set(i, Some(hp), Some(3)));
            }
        }
        ops.extend(heal_ops(&mut lanes));
        if let (Some(b), true) = (cfg.rules.boon, k + 1 == BOON_AFTER) {
            ops.extend(boon_ops(b, &mut lanes, bless));
        }
    }
    log
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Stat buffs land in the opponent's stored stats, a SET_STATE in the player's state, the Zap and
    /// Bless ops as statuses, and a stats-only change keeps the status.
    #[test]
    fn patches_reach_the_engine() {
        let (roster, book) = (crate::testutil::roster(), crate::testutil::book());
        let mut rng = Wrand::new(7);
        let mut lanes: Vec<Lane> = starters(roster, 2, &mut rng).into_iter().map(Lane::fresh).collect();
        let mut opp = Opp::draw(roster, Pilot::named("search-shipped"), BattleMode::Singles, 2, &mut rng, 7, 0);
        opp.buffs = ["hp2", "damage1", "stamina1", "speed1"].map(|b| BuffLv::parse(b).unwrap()).to_vec();
        let mut patch: Vec<U256> = lanes.iter().enumerate().flat_map(|(i, l)| set_mon(0, i, &l.unit.mon)).collect();
        let half = lanes[1].max_hp() - lanes[1].max_hp() / 2;
        patch.push(lanes[1].set(1, Some(half), Some(3)));
        let (opp_ops, opp_team) = opp.patch();
        patch.extend(opp_ops);
        let mut sim = Sim::new_run(book);
        let teams = [lanes.iter().map(|l| l.unit.mon.clone()).collect(), opp_team];
        sim.start_sub_game(header(BattleMode::Singles, true, 2, 2), patch, &teams, [vec![0; 2], vec![0; 2]]);

        let key = sim.battle_key;
        let base = &opp.team[0].mon.stats;
        let got = sim.world.Engine.battleConfig.get_mut(&key).p1Team[0].stats.clone();
        assert_eq!((got.hp, got.attack, got.stamina, got.speed), (base.hp * 150 / 100, base.attack * 115 / 100, base.stamina + 1, base.speed * 133 / 100));
        let mut read = lanes.clone();
        read_lanes(&mut sim, &mut read);
        assert_eq!((read[1].hp, read[1].stamina, read[1].ko), (half, 3, false));

        assert!(read.iter().all(|l| l.clean));
        sim.apply_ops(add_effect(0, 1, book["ZapStatus"]).to_vec());
        sim.apply_ops(add_effect(0, 0, book["BlessedStatus"]).to_vec());
        read_lanes(&mut sim, &mut read);
        assert!(!read[0].clean && !read[1].clean, "Bless and Zap are statuses");
        lanes[0].unit.mon.stats.critBonus += 3;
        sync_stats(&mut sim, &lanes);
        read_lanes(&mut sim, &mut read);
        assert!(!read[0].clean, "a stats-only change keeps the status");
        assert_eq!(sim.world.Engine.battleConfig.get_mut(&key).p0Team[0].stats.critBonus, lanes[0].unit.mon.stats.critBonus);
    }
}
