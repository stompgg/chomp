//! Engine-behaviour digest: a fixed set of seeded singles and doubles games, every pre-turn battle
//! state folded into one 64-bit hash. The pinned value in the test is the guard for changes that must
//! not alter behaviour (transpiler codegen, the Rust runtime, engine-facing refactors): any change in
//! a state, a decision or an rng draw moves it.
//!
//! The state is a canonical snapshot of the battle's storage, formatted with `Debug`: `BattleData`,
//! every non-mapping `BattleConfig` field (teams, mon states, counts, salts, move decisions), and the
//! mapping-backed parts read through the engine's own views (`getEffects` per mon and for the global
//! list, `_boostWordsView`, engine hooks and global KV entries by index). Mapping fields are never
//! formatted, so the digest does not depend on runtime storage internals (slot order, cache state, or
//! which mapping type backs a field).
//! (`getBattle` would be the obvious snapshot, but it reads levels from the team registry, which the
//! arena does not deploy.) Each game also contributes its winner and turn count, which covers the
//! final turn's outcome.
//!
//! If a change is meant to alter behaviour, re-pin the digest in the same commit and say why.

use std::collections::HashMap;
use std::fmt::{self, Write};

use chomp_engine::Engine;
use chomp_rt::{Address, U256};

use crate::arena::{build_doubles_specs, build_specs_full};
use crate::bots;
use crate::doubles::play_doubles_game_hooked;
use crate::game::{play_game_hooked, BotName};
use crate::roster::{address_book, Roster};
use crate::sim::{Field, Sim};

/// FNV-1a over the formatted bytes; `fmt::Write` so states hash without building a string.
struct Fnv(u64);

impl Fnv {
    fn new() -> Fnv {
        Fnv(0xcbf2_9ce4_8422_2325)
    }
    fn bytes(&mut self, b: &[u8]) {
        for &x in b {
            self.0 = (self.0 ^ x as u64).wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
}

impl Write for Fnv {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        self.bytes(s.as_bytes());
        Ok(())
    }
}

fn fold_state(h: &mut Fnv, sim: &mut Sim, turn: u32) {
    let bk = sim.battle_key;
    let sk = Engine::getStorageKey(&mut sim.world, bk);
    let data = sim.world.Engine.battleData.get(&bk);
    let mut cfg = sim.world.Engine.battleConfig.get(&sk);
    write!(h, "t{turn}{data:?}").unwrap();

    // Mapping-backed state through engine views, by index.
    write!(h, "{:?}", Engine::getEffects(&mut sim.world, bk, U256::from(2u8), U256::ZERO)).unwrap();
    let sizes = [cfg.teamSizes & 15, cfg.teamSizes >> 4];
    for side in 0..2u8 {
        for mon in 0..sizes[side as usize] {
            let fx = Engine::getEffects(&mut sim.world, bk, U256::from(side), U256::from(mon));
            write!(h, "{fx:?}").unwrap();
        }
        write!(h, "{:?}", Engine::_boostWordsView(&mut cfg, U256::from(side))).unwrap();
    }
    for i in 0..cfg.engineHooksLength {
        write!(h, "{:?}", cfg.engineHooks.get(&U256::from(i))).unwrap();
    }
    let kv_count = cfg.globalKVCount as usize;
    for s in 0..kv_count.div_ceil(4) {
        let packed = sim.world.Engine.globalKVKeySlots.read(&sk, |m| m.get(&U256::from(s)));
        for j in 0..(kv_count - 4 * s).min(4) {
            let k = (packed >> (64 * j)).wrapping_to::<u64>();
            let v = sim.world.Engine.globalKV.read(&sk, |m| m.get(&k));
            write!(h, "kv{k}={v:?}").unwrap();
        }
    }

    // Every other config field (the mappings were read above).
    write_without_mappings(h, &format!("{cfg:#?}"));
}

/// Hash a pretty-printed struct minus its top-level mapping fields, so the digest never depends on
/// how a mapping type stores or prints itself (an empty `Mapping` and an empty `DenseMapping`
/// format differently).
fn write_without_mappings(h: &mut Fnv, pretty: &str) {
    let mut skipping = false;
    for line in pretty.lines() {
        if skipping {
            skipping = line != "    },";
            continue;
        }
        let top_field = line.starts_with("    ") && !line.starts_with("     ");
        if top_field {
            if let Some((_, value)) = line.split_once(": ") {
                if value.starts_with("Mapping {") || value.starts_with("DenseMapping {") {
                    skipping = !value.ends_with("},");
                    continue;
                }
            }
        }
        h.write_str(line).unwrap();
    }
}

/// Singles: `(p0, p1, games, field, peek_seat)` per block; teams are drafted with loadout rotation.
const SINGLES: &[(BotName, BotName, usize, Field, Option<u8>)] = &[
    (bots::RANDOM, bots::RANDOM, 80, Field::None, None),
    (bots::GREEDY, bots::HEURISTIC, 16, Field::None, Some(1)),
    (bots::RANDOM, bots::OVERRIDE, 12, Field::Flux, None),
    (bots::NOPEEK, bots::RANDOM, 12, Field::Elemental, None),
    (bots::RANDOM, bots::HEURISTIC, 12, Field::Unstable, Some(0)),
    (bots::SEARCH_SHIPPED, bots::HEURISTIC, 4, Field::None, None),
    (bots::SEARCH_D1, bots::SEARCH_SHIPPED, 2, Field::None, Some(1)),
];

/// Doubles: `(p0, p1, games)` per block.
const DOUBLES: &[(&str, &str, usize)] = &[
    (bots::DOUBLES_EASY, bots::DOUBLES_EASY, 40),
    (bots::DOUBLES_MEDIUM, bots::DOUBLES_HARD, 16),
    (bots::DOUBLES_SEARCH_D1, bots::DOUBLES_EASY, 2),
    (bots::DOUBLES_HARD, bots::DOUBLES_SPARSE_SHIPPED, 2),
];

/// Play every digest game and return the folded hash.
pub fn engine_digest(roster: &Roster) -> u64 {
    let book: HashMap<String, Address> = address_book();
    let mut h = Fnv::new();
    for (bi, &(p0, p1, games, field, peek)) in SINGLES.iter().enumerate() {
        let pairs = [(p1, p0)];
        let (mut specs, _) =
            build_specs_full(roster, games, 0xd16e_0000 + bi as u32, 50_000 + 100 * bi as u32, &pairs, true, field);
        for spec in &mut specs {
            spec.peek_seat = peek;
            let out = play_game_hooked(spec, &book, false, |sim, t, _, _| fold_state(&mut h, sim, t));
            write!(h, "s{bi}:{}:{:?}:{}|", spec.seed, out.winner_seat, out.turns).unwrap();
        }
    }
    for (bi, &(p0, p1, games)) in DOUBLES.iter().enumerate() {
        let (mut specs, _) = build_doubles_specs(roster, games, 0xd16e_1000 + bi as u32, 60_000 + 100 * bi as u32, true, 0);
        for spec in &mut specs {
            spec.p0_bot = p0;
            spec.p1_bot = p1;
            let out = play_doubles_game_hooked(spec, &book, |sim, t| fold_state(&mut h, sim, t));
            write!(h, "d{bi}:{}:{:?}:{}|", spec.seed, out.winner_side, out.turns).unwrap();
        }
    }
    h.0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::roster::load_roster;

    /// Pinned from the behaviour at the commit that introduced this test. A behaviour-preserving
    /// change must leave it unchanged.
    const PINNED: u64 = 0x6048_64dc_c38d_875f;

    fn chomp_root() -> std::path::PathBuf {
        std::env::var("CHOMP_ROOT").map(std::path::PathBuf::from).unwrap_or_else(|_| {
            std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
        })
    }

    #[test]
    fn engine_digest_is_pinned() {
        let roster = load_roster(&chomp_root());
        let d = engine_digest(&roster);
        assert_eq!(d, PINNED, "engine digest moved: got {d:#018x}, pinned {PINNED:#018x}");
    }
}
