//! Standalone roster loader for the pure-Rust arena — replaces the TS team-builder the FFI arena
//! fed in. Reads `drool/*.csv` + the per-move inline JSONs and resolves each mon's move catalog to
//! the packed engine words, mirroring `sims/src/util/mon-builder.ts` +
//! `processing/packMoves.py`. Addresses are a deterministic name→address map (the arena only needs
//! deploy_all and the move/ability words to agree; the specific values are irrelevant).

use std::fs;
use std::path::Path;
use std::sync::OnceLock;
use chomp_rt::{Address, U256};
use chomp_engine::Structs::MonStats;
use chomp_engine::Enums::Type;
use serde::Deserialize;

// The deployed-contract universe (the ContractId set deploy_all registers) is emitted by the
// transpiler as `world::CONTRACT_NAMES` from the same `dispatchable_contracts()` list, so it can't
// drift from the Solidity — adding/removing a mon/move/effect updates it on the next `--target rust`.
use chomp_engine::world::{CONTRACT_NAMES, DEPLOYED_MOVE_META};

// A move whose contract name is a transpiled contract resolves to its address; otherwise it falls to
// an inline JSON. Matches the TS `isImplemented` check against CONTRACT_REGISTRY.
fn is_deployed(contract: &str) -> bool {
    CONTRACT_NAMES.contains(&contract)
}

/// The address book Sim::new consumes: every deploy_all name → its deterministic address.
pub fn address_book() -> std::collections::HashMap<String, Address> {
    CONTRACT_NAMES.iter().map(|&n| (n.to_string(), addr_of(n))).collect()
}

/// "Bull Rush" / "Hit-And-Dip" / "King's Respite" → "BullRush" / "HitAndDip" / "KingsRespite":
/// split on space/hyphen, capitalize each word's first char, drop remaining punctuation, join.
/// Mirrors mon-builder.ts:moveNameToContract and the deploy generator's `\W+` strip.
fn move_name_to_contract(name: &str) -> String {
    let mut out = String::new();
    for word in name.split(|c: char| c.is_whitespace() || c == '-').filter(|w| !w.is_empty()) {
        let cleaned: String = word.chars().filter(|c| c.is_alphanumeric()).collect();
        let mut chars = cleaned.chars();
        if let Some(first) = chars.next() {
            out.extend(first.to_uppercase());
            out.push_str(chars.as_str());
        }
    }
    out
}

/// Deterministic name→address (FNV-1a-64 in the low 8 bytes). Unique for the ~70 distinct contract
/// names; never zero. deploy_all and team-building both resolve through this, so they agree.
pub fn addr_of(name: &str) -> Address {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in name.bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    let mut bytes = [0u8; 20];
    bytes[12..20].copy_from_slice(&h.to_be_bytes());
    Address::from(bytes)
}

fn type_from_name(name: &str) -> Type {
    match name {
        "Yin" => Type::Yin, "Yang" => Type::Yang, "Earth" => Type::Earth, "Liquid" => Type::Liquid,
        "Fire" => Type::Fire, "Metal" => Type::Metal, "Ice" => Type::Ice, "Nature" => Type::Nature,
        "Lightning" => Type::Lightning, "Faith" => Type::Faith, "Air" => Type::Air, "Math" => Type::Math,
        "Cyber" => Type::Cyber, "Cosmic" => Type::Cosmic, "NA" | "" | "None" => Type::None,
        other => panic!("unknown type {other:?}"),
    }
}

fn class_from_name(name: &str) -> u64 {
    match name { "Physical" => 0, "Special" => 1, "Self" => 2, "Other" => 3, o => panic!("class {o:?}") }
}

/// An inline move's .json holds only its effect; every packed value comes from moves.csv.
#[derive(Deserialize)]
struct InlineMoveJson {
    effect: Option<String>,
}

/// Inline-move packing params, read off the move's moves.csv row.
#[derive(Clone)]
struct InlineParams {
    base_power: u64,
    stamina_cost: u64,
    move_type: String,
    move_class: String,
    priority: u64,
    effect_accuracy: u64,
}

/// packMoves.py layout: [basePower:8|moveClass:2|priority:2|moveType:4|stamina:4|effectAccuracy:8|_:68|effect:160].
fn pack_inline_move(p: &InlineParams, effect: Option<&str>) -> U256 {
    let effect_addr = match effect {
        Some(e) if !e.is_empty() => U256::from_be_bytes::<32>({
            let mut b = [0u8; 32];
            b[12..].copy_from_slice(addr_of(&move_name_to_contract(e)).as_slice());
            b
        }),
        _ => U256::ZERO,
    };
    pack_word(p.base_power, class_from_name(&p.move_class) as u64, p.priority, type_from_name(&p.move_type) as u64, p.stamina_cost, p.effect_accuracy, effect_addr)
}

/// An inline move word from its fields (the packMoves.py layout above).
pub fn pack_word(power: u64, class: u64, priority: u64, mtype: u64, stamina: u64, eff_acc: u64, effect: U256) -> U256 {
    (U256::from(power) << 248)
        | (U256::from(class) << 246)
        | (U256::from(priority) << 244)
        | (U256::from(mtype) << 240)
        | (U256::from(stamina) << 236)
        | (U256::from(eff_acc) << 228)
        | effect
}

/// Value of a `NAME=VAL;…` entry in the moves.csv Constants column.
fn csv_constant(raw: &str, name: &str) -> Option<u64> {
    raw.split(';')
        .filter_map(|p| p.trim().split_once('='))
        .find(|(k, _)| k.trim() == name)
        .and_then(|(_, v)| v.trim().parse().ok())
}

pub fn addr_to_word(a: Address) -> U256 {
    let mut b = [0u8; 32];
    b[12..].copy_from_slice(a.as_slice());
    U256::from_be_bytes::<32>(b)
}

/// Deployed move word, exactly as the deploy generator packs it: address | the contract's
/// metadata mask (tag, capability bits such as status lanes / resolver, static stamina/priority
/// nibbles). The mask is emitted by the transpiler as `world::DEPLOYED_MOVE_META` from the same
/// rules processing/generateSolidity.py uses (processing/moveMeta.py), so nothing here re-reads
/// Solidity. Without a capability bit the Engine never takes that path — e.g. no status lanes in
/// the move context means `TargetLib.hookStatusClass` reads 0 and Heat Beacon's burn spread can't fire.
fn deployed_word(contract: &str) -> U256 {
    let mask = DEPLOYED_MOVE_META
        .iter()
        .find(|(n, _)| *n == contract)
        .map(|(_, m)| *m)
        .unwrap_or(U256::ZERO);
    addr_to_word(addr_of(contract)) | mask
}

#[derive(Clone)]
pub struct CatalogMove {
    pub word: U256,
    pub name: String,
}

pub struct RosterMon {
    pub id: u32,
    pub name: String,
    pub stats: MonStats,
    pub ability: U256,
    pub catalog: Vec<CatalogMove>,
}

pub struct Roster {
    pub mons: Vec<RosterMon>,
}

impl Roster {
    pub fn mon_by_id(&self, id: u32) -> Option<&RosterMon> {
        self.mons.iter().find(|m| m.id == id)
    }

    pub fn mon_name(&self, id: u32) -> String {
        self.mon_by_id(id).map(|m| m.name.clone()).unwrap_or_else(|| format!("#{id}"))
    }

    /// Move name for a default-loadout lane (first-≤4 catalog, padded to the last like build_team_mon).
    pub fn move_name(&self, id: u32, lane: u8) -> String {
        self.mon_by_id(id)
            .and_then(|m| {
                let cap = m.catalog.len().min(4);
                if cap == 0 { None } else { m.catalog.get((lane as usize).min(cap - 1)) }
            })
            .map(|c| c.name.clone())
            .unwrap_or_else(|| format!("move{lane}"))
    }
}

/// A move's target-input kind, from moves.csv's InputType column — the off-chain replacement for the
/// dropped on-chain ExtraDataType (none → None, self-mon → SelfMon, opponent-mon → OpponentMon). The
/// CPU consults this to pick a self-switch / opponent-mon target for a move's extraData.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum InputType {
    None,
    SelfMon,
    OpponentMon,
}

fn parse_input_type(s: &str) -> InputType {
    match s.trim() {
        "self-mon" => InputType::SelfMon,
        "opponent-mon" => InputType::OpponentMon,
        _ => InputType::None,
    }
}

// Deployed-move address → its InputType, filled once by load_roster (before any game runs, so the
// arena threads only ever read it). Only the ~3 targeted moves are non-None; everything else defaults.
static INPUT_TYPE_BY_ADDR: OnceLock<std::collections::HashMap<Address, InputType>> = OnceLock::new();

/// The target-input kind for a deployed move's address (defaults to None for inline / unknown moves).
pub fn input_type_of(addr: Address) -> InputType {
    INPUT_TYPE_BY_ADDR
        .get()
        .and_then(|m| m.get(&addr).copied())
        .unwrap_or(InputType::None)
}

/// A move's client-facing target domain, from moves.csv's TargetSpec column (blank defaults to
/// any-other-slot per the data contract). SelfOnly/NoTarget moves ignore the target nibble.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum TargetSpec {
    OpponentSlot,
    SelfOnly,
    NoTarget,
    AnyOtherSlot,
}

fn parse_target_spec(s: &str) -> TargetSpec {
    match s.trim() {
        "opponent-slot" => TargetSpec::OpponentSlot,
        "self-only" => TargetSpec::SelfOnly,
        "none" => TargetSpec::NoTarget,
        _ => TargetSpec::AnyOtherSlot,
    }
}

// Catalog word → move name, filled once by load_roster (plan CPUs identify their pieces by name).
static MOVE_NAME_BY_WORD: OnceLock<std::collections::HashMap<U256, String>> = OnceLock::new();

/// The move name for an equipped move word (None for words outside the loaded roster).
pub fn move_name_of(word: U256) -> Option<&'static str> {
    MOVE_NAME_BY_WORD.get().and_then(|m| m.get(&word)).map(|s| s.as_str())
}

// Move name → move class (0 Physical, 1 Special, 2 Self, 3 Other), filled once by load_roster.
static MOVE_CLASS_BY_NAME: OnceLock<std::collections::HashMap<String, u8>> = OnceLock::new();

/// The move class of a move by name (moves.csv's Class; None for names outside the roster).
pub fn move_class_of(name: &str) -> Option<u8> {
    MOVE_CLASS_BY_NAME.get().and_then(|m| m.get(name)).copied()
}

static TARGET_SPEC_BY_ADDR: OnceLock<std::collections::HashMap<Address, TargetSpec>> = OnceLock::new();

/// The target domain for a deployed move's address (defaults to AnyOtherSlot for unknown moves —
/// callers that need nibble-free targeting should require SelfOnly/NoTarget explicitly).
pub fn target_spec_of(addr: Address) -> TargetSpec {
    TARGET_SPEC_BY_ADDR
        .get()
        .and_then(|m| m.get(&addr).copied())
        .unwrap_or(TargetSpec::AnyOtherSlot)
}

// CSV field split with quoted-field support ("a, b" is one field, "" is an escaped quote) — moves.csv
// has commas inside quoted description columns, so a naive split misaligns later columns.
fn parse_csv_line(line: &str) -> Vec<String> {
    let mut fields = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '"' if in_quotes && chars.peek() == Some(&'"') => { cur.push('"'); chars.next(); }
            '"' => in_quotes = !in_quotes,
            ',' if !in_quotes => { fields.push(cur.trim().to_string()); cur.clear(); }
            _ => cur.push(c),
        }
    }
    fields.push(cur.trim().to_string());
    fields
}

fn read_csv(path: &Path) -> (Vec<String>, Vec<Vec<String>>) {
    let text = fs::read_to_string(path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let mut lines = text.lines().filter(|l| !l.trim().is_empty());
    let header = parse_csv_line(lines.next().unwrap());
    let rows = lines.map(parse_csv_line).collect();
    (header, rows)
}

fn col(header: &[String], name: &str) -> usize {
    header.iter().position(|h| h == name).unwrap_or_else(|| panic!("no column {name}"))
}

/// Load the full roster from `chomp_root` (the repo root holding `drool/` and `src/`).
pub fn load_roster(chomp_root: &Path) -> Roster {
    let drool = chomp_root.join("drool");
    let src_mons = chomp_root.join("src").join("mons");

    // moves.csv → per-mon ordered (name, inline params) list, plus the deployed-move →
    // InputType map. The inline params are unused for deployed moves (their row may carry '?').
    let (mh, mrows) = read_csv(&drool.join("moves.csv"));
    let (m_name, m_mon) = (col(&mh, "Name"), col(&mh, "Mon"));
    let m_input = col(&mh, "InputType");
    let m_tspec = col(&mh, "TargetSpec");
    let (m_power, m_stamina) = (col(&mh, "Power"), col(&mh, "Stamina"));
    let (m_type, m_class, m_prio) = (col(&mh, "Type"), col(&mh, "Class"), col(&mh, "Priority"));
    let m_consts = col(&mh, "Constants");
    let mut moves_by_mon: Vec<(String, Vec<(String, InlineParams)>)> = Vec::new();
    let mut input_by_addr: std::collections::HashMap<Address, InputType> = std::collections::HashMap::new();
    let mut tspec_by_addr: std::collections::HashMap<Address, TargetSpec> = std::collections::HashMap::new();
    let mut class_by_name: std::collections::HashMap<String, u8> = std::collections::HashMap::new();
    for r in &mrows {
        class_by_name.insert(r[m_name].clone(), class_from_name(&r[m_class]) as u8);
        let mon = &r[m_mon];
        let entry = match moves_by_mon.iter_mut().find(|(m, _)| m == mon) {
            Some(e) => e,
            None => { moves_by_mon.push((mon.clone(), Vec::new())); moves_by_mon.last_mut().unwrap() }
        };
        entry.1.push((
            r[m_name].clone(),
            InlineParams {
                base_power: r[m_power].parse().unwrap_or(0),
                stamina_cost: r[m_stamina].parse().unwrap_or(0),
                move_type: r[m_type].clone(),
                move_class: r[m_class].clone(),
                priority: r[m_prio].parse().unwrap_or(0),
                effect_accuracy: csv_constant(&r[m_consts], "EFFECT_ACCURACY").unwrap_or(0),
            },
        ));

        let contract = move_name_to_contract(&r[m_name]);
        if is_deployed(&contract) {
            input_by_addr.insert(addr_of(&contract), parse_input_type(&r[m_input]));
            tspec_by_addr.insert(addr_of(&contract), parse_target_spec(&r[m_tspec]));
        }
    }
    let _ = INPUT_TYPE_BY_ADDR.set(input_by_addr); // first load wins; deterministic, so re-loads are no-ops
    let _ = TARGET_SPEC_BY_ADDR.set(tspec_by_addr);
    let _ = MOVE_CLASS_BY_NAME.set(class_by_name);
    let moves_for = |mon: &str| moves_by_mon.iter().find(|(m, _)| m == mon).map(|(_, v)| v.clone()).unwrap_or_default();

    // abilities.csv → per-mon ability name.
    let (ah, arows) = read_csv(&drool.join("abilities.csv"));
    let (a_name, a_mon) = (col(&ah, "Name"), col(&ah, "Mon"));
    let ability_for = |mon: &str| arows.iter().find(|r| &r[a_mon] == mon).map(|r| r[a_name].clone());

    // mons.csv → the mons, resolving each move to its catalog word.
    let (h, rows) = read_csv(&drool.join("mons.csv"));
    let (c_id, c_name) = (col(&h, "Id"), col(&h, "Name"));
    let (c_hp, c_atk, c_def) = (col(&h, "HP"), col(&h, "Attack"), col(&h, "Defense"));
    let (c_spa, c_spd, c_spe) = (col(&h, "SpecialAttack"), col(&h, "SpecialDefense"), col(&h, "Speed"));
    let (c_t1, c_t2) = (col(&h, "Type1"), col(&h, "Type2"));

    let mut mons = Vec::new();
    // A dropped move silently shortens a mon's catalog (build_team_mon then pads by repeating the
    // last lane), which quietly changes the mon being measured — report them rather than hide them.
    let mut dropped: Vec<String> = Vec::new();
    for r in &rows {
        let name = r[c_name].clone();
        let mon_dir = name.to_lowercase();

        let mut catalog = Vec::new();
        for (mv_name, params) in moves_for(&name) {
            let contract = move_name_to_contract(&mv_name);
            let word = if is_deployed(&contract) {
                deployed_word(&contract)
            } else {
                let json_path = src_mons.join(&mon_dir).join(format!("{contract}.json"));
                match fs::read_to_string(&json_path) {
                    Ok(text) => {
                        let j: InlineMoveJson = serde_json::from_str(&text).unwrap();
                        pack_inline_move(&params, j.effect.as_deref())
                    }
                    Err(_) => {
                        // unimplemented move — skip (mirrors monCatalog)
                        dropped.push(format!("{name}/{mv_name}"));
                        continue;
                    }
                }
            };
            catalog.push(CatalogMove { word, name: mv_name });
        }
        if catalog.is_empty() {
            panic!("mon {name} has no resolvable moves");
        }

        let ability = match ability_for(&name) {
            Some(a) => {
                let contract = move_name_to_contract(&a);
                if is_deployed(&contract) {
                    addr_to_word(addr_of(&contract))
                } else {
                    // Silently losing an ability changes the mon being measured just as a dropped
                    // move does.
                    dropped.push(format!("{name}/{a} (ability)"));
                    U256::ZERO
                }
            }
            None => U256::ZERO,
        };

        mons.push(RosterMon {
            id: r[c_id].parse().unwrap(),
            name,
            stats: MonStats {
                hp: r[c_hp].parse().unwrap(),
                stamina: 5, // DEFAULT_STAMINA — not a mons.csv column
                speed: r[c_spe].parse().unwrap(),
                attack: r[c_atk].parse().unwrap(),
                defense: r[c_def].parse().unwrap(),
                specialAttack: r[c_spa].parse().unwrap(),
                specialDefense: r[c_spd].parse().unwrap(),
                type1: type_from_name(&r[c_t1]),
                type2: type_from_name(&r[c_t2]),
                ..Default::default()
            },
            ability,
            catalog,
        });
    }
    if !dropped.is_empty() {
        eprintln!(
            "roster: {} move(s) had no contract or inline json and were dropped: {}",
            dropped.len(),
            dropped.join(", ")
        );
    }
    mons.sort_by_key(|m| m.id);
    let _ = MOVE_NAME_BY_WORD.set(mons.iter().flat_map(|m| m.catalog.iter().map(|c| (c.word, c.name.clone()))).collect());
    Roster { mons }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chomp_root() -> std::path::PathBuf {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    }

    #[test]
    fn loads_every_mon_with_a_catalog() {
        let r = load_roster(&chomp_root());
        assert!(r.mons.len() >= 13, "expected the full roster, got {}", r.mons.len());
        for m in &r.mons {
            assert!(!m.catalog.is_empty(), "{} resolved no moves", m.name);
            // Every catalog word is non-zero.
            for mv in &m.catalog {
                assert!(mv.word != U256::ZERO, "{} / {} packed to zero", m.name, mv.name);
            }
        }
        // Spot-check a known deployed move + a known inline move resolve to the right shape.
        let ghouliath = r.mons.iter().find(|m| m.name == "Ghouliath").expect("Ghouliath");
        let inferno = ghouliath.catalog.iter().find(|c| c.name == "Infernal Flame").expect("Infernal Flame");
        use chomp_engine::Constants::{MOVE_CONTEXT_STATUS_LANES, MOVE_META_TAG, MOVE_RESOLVER_TAG};
        let low160 = (U256::from(1u64) << 160) - U256::from(1u64);
        assert!(inferno.word & low160 == addr_to_word(addr_of("InfernalFlame")), "deployed word carries the address");
        assert!(inferno.word & MOVE_META_TAG != U256::ZERO, "deployed word carries the deploy-time meta tag");
        // Capability bits come from the generated metadata, not a .sol re-read.
        let word = |mon: &str, mv: &str| {
            r.mons.iter().find(|m| m.name == mon).and_then(|m| m.catalog.iter().find(|c| c.name == mv)).map(|c| c.word)
        };
        let beacon = word("Embursa", "Heat Beacon").expect("Heat Beacon");
        assert!(beacon & MOVE_CONTEXT_STATUS_LANES != U256::ZERO, "Heat Beacon opts into status lanes");
        let dip = word("Inutia", "Hit And Dip").expect("Hit And Dip");
        assert!(dip & MOVE_RESOLVER_TAG != U256::ZERO, "Hit And Dip is a resolver move");
        assert!(inferno.word & (MOVE_CONTEXT_STATUS_LANES | MOVE_RESOLVER_TAG) == U256::ZERO);
        let osteo = ghouliath.catalog.iter().find(|c| c.name == "Osteoporosis").expect("Osteoporosis (inline)");
        assert!(osteo.word >> 160 != U256::ZERO, "inline move should carry packed params");
        println!("roster: {} mons, sample catalog {} = {}", r.mons.len(), ghouliath.name, ghouliath.catalog.len());
    }

    /// Stand up a singles battle with the given roster ids, after the turn-0 lead switch.
    fn battle(r: &Roster, p0: &[u32], p1: &[u32], patch: impl Fn(&mut chomp_engine::Structs::Mon)) -> crate::sim::Sim {
        use crate::draft::build_team_mon;
        let team = |ids: &[u32]| ids.iter().map(|&id| build_team_mon(r.mon_by_id(id).unwrap())).collect::<Vec<_>>();
        let mut t0 = team(p0);
        patch(&mut t0[0]);
        let mut sim = crate::sim::Sim::new(crate::bot::BattleMode::Singles, [t0, team(p1)], [p0.to_vec(), p1.to_vec()], crate::testutil::book(), crate::sim::Field::None);
        sim.execute_turn(125, 1, 0, 125, 2, 0);
        sim
    }

    fn id_of(r: &Roster, name: &str) -> u32 {
        r.mons.iter().find(|m| m.name == name).unwrap_or_else(|| panic!("{name}")).id
    }

    /// Heat Beacon's burn spread reads the status lanes its word's capability bit asks for: cast by
    /// a self-burning Embursa (Tinderclaws) against a resting Inutia, it burns Inutia within a few
    /// turns — and never does with the bit stripped (the pre-fix roster word).
    #[test]
    fn heat_beacon_spreads_burn_only_with_status_lanes() {
        use chomp_engine::effects::status::BurnStatus::STATUS_CLASS;
        use chomp_engine::Constants::MOVE_CONTEXT_STATUS_LANES;
        use chomp_engine::Engine;
        let r = load_roster(&chomp_root());
        let (emb, inu) = (id_of(&r, "Embursa"), id_of(&r, "Inutia"));
        let lane = r.mon_by_id(emb).unwrap().catalog.iter().position(|c| c.name == "Heat Beacon").unwrap() as u8;
        let others: Vec<u32> = r.mons.iter().map(|m| m.id).filter(|&i| i != emb && i != inu).take(3).collect();
        let p0 = [emb, others[0], others[1], others[2]];
        let p1 = [inu, others[0], others[1], others[2]];
        let burned_within = |strip: bool| -> bool {
            let mut sim = battle(&r, &p0, &p1, |m| {
                if strip {
                    m.moves[lane as usize] &= !MOVE_CONTEXT_STATUS_LANES;
                }
            });
            for t in 0..30u128 {
                if sim.winner_index() != 2 {
                    break;
                }
                sim.execute_turn(lane, 10 + t, 0, 126, 50 + t, 0);
                let bk = sim.battle_key;
                if Engine::getMonStatusClass(&mut sim.world, bk, U256::from(1u64), U256::ZERO) == STATUS_CLASS {
                    return true;
                }
            }
            false
        };
        assert!(burned_within(false), "Heat Beacon never spread burn with the status-lanes bit");
        assert!(!burned_within(true), "control: without the bit the spread can't fire");
    }

    /// Hit And Dip runs through the resolver path its tag selects: it damages, then swaps the
    /// caster out to the chosen teammate.
    #[test]
    fn hit_and_dip_resolves_and_switches() {
        use crate::view::{active_mon_indices, Seat};
        let r = load_roster(&chomp_root());
        let inu = id_of(&r, "Inutia");
        let lane = r.mon_by_id(inu).unwrap().catalog.iter().position(|c| c.name == "Hit And Dip").unwrap() as u8;
        let others: Vec<u32> = r.mons.iter().map(|m| m.id).filter(|&i| i != inu).take(6).collect();
        let p0 = [inu, others[0], others[1], others[2]];
        let p1 = [others[3], others[4], others[5], others[0]];
        let mut sim = battle(&r, &p0, &p1, |_| {});
        let bk = sim.battle_key;
        let hp_before = crate::view::mon_current_hp(&mut sim, Seat { cpu: 1 }, bk, crate::view::VCPU, 0);
        sim.execute_turn(lane, 7, 2, 126, 9, 0);
        let bk = sim.battle_key;
        let obs = Seat { cpu: 1 };
        let (p0_active, _) = active_mon_indices(&mut sim, obs, bk);
        assert_eq!(p0_active, 2, "Hit And Dip should swap Inutia out to the chosen teammate");
        let hp_after = crate::view::mon_current_hp(&mut sim, Seat { cpu: 1 }, bk, crate::view::VCPU, 0);
        assert!(hp_after < hp_before, "Hit And Dip should damage the opponent ({hp_before} -> {hp_after})");
    }
}
