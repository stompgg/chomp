//! Turn-outcome signatures: two forks of the same turn that differ only in one side's action can
//! be compared to tell whether that action changed anything (search's dominance veto, pilotaudit).

use chomp_engine::Engine;
use chomp_engine::Enums::MonStateIndexName as S;
use chomp_rt::{B256, U256};

use crate::sim::Sim;
use crate::view::{active_mon_indices, mon_skip_turn, mon_state, team_size, Seat, VCPU, VOPP};

const OBS: Seat = Seat { cpu: 1 };

/// Every effect (address + data) on one mon, or on the battlefield with `target = 2`.
fn push_effects(sim: &mut Sim, bk: B256, target: u64, mon: u64, v: &mut Vec<u8>) {
    let (effs, _) = Engine::getEffects(&mut sim.world, bk, U256::from(target), U256::from(mon));
    for e in &effs {
        v.extend_from_slice(e.effect.as_slice());
        v.extend_from_slice(e.data.as_slice());
    }
    v.push(0xEF);
}

/// Everything a turn can change: actives, KOs, every mon's state deltas and skip flag, every effect
/// on both sides and the battlefield, and the battle's globalKV entries. `skip` = (physical side,
/// mon) whose stamina is left out — the acting mon, whose stamina is the quantity being compared.
pub fn signature(sim: &mut Sim, bk: B256, skip: Option<(u8, usize)>) -> Vec<u8> {
    let mut v: Vec<u8> = Vec::with_capacity(4096);
    let (a0, a1) = active_mon_indices(sim, OBS, bk);
    v.extend_from_slice(&(a0 as u64).to_le_bytes());
    v.extend_from_slice(&(a1 as u64).to_le_bytes());
    // Under OBS (cpu = 1) the virtual side equals the physical side: VOPP = 0, VCPU = 1.
    for vp in [VOPP, VCPU] {
        for i in 0..team_size(sim, OBS, vp) {
            for ix in [S::Hp, S::Stamina, S::Speed, S::Attack, S::Defense, S::SpecialAttack, S::SpecialDefense] {
                if ix != S::Stamina || skip != Some((vp, i)) {
                    v.extend_from_slice(&mon_state(sim, OBS, bk, vp, i, ix).to_le_bytes());
                }
            }
            v.push(mon_skip_turn(sim, OBS, bk, vp, i) as u8);
            push_effects(sim, bk, vp as u64, i as u64, &mut v);
        }
        let ko = u64::try_from(Engine::getKOBitmap(&mut sim.world, bk, U256::from(vp as u64))).unwrap_or(0);
        v.extend_from_slice(&ko.to_le_bytes());
    }
    push_effects(sim, bk, 2, 0, &mut v);
    // globalKV has no getter outside getBattle (which clones the whole config, too heavy per fork):
    // enumerate it the way getBattle does, from the per-battle count + packed key-slot buffer.
    let kv_count = sim.world.Engine.battleConfig.read(&bk, |c| c.globalKVCount) as usize;
    let mut kv: Vec<(u64, B256)> = Vec::with_capacity(kv_count);
    for slot in 0..kv_count.div_ceil(4) {
        let packed: U256 = sim.world.Engine.globalKVKeySlots.read(&bk, |m| m.get(&U256::from(slot as u64)));
        for j in 0..(kv_count - slot * 4).min(4) {
            let k = u64::try_from((packed >> (j * 64)) & U256::from(u64::MAX)).unwrap_or(0);
            kv.push((k, sim.world.Engine.globalKV.read(&bk, |m| m.get(&k))));
        }
    }
    kv.sort_by_key(|x| x.0);
    for (k, val) in kv {
        v.extend_from_slice(&k.to_le_bytes());
        v.extend_from_slice(val.as_slice());
    }
    v
}
