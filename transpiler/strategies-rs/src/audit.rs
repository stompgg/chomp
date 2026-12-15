//! Turn-outcome signatures for counterfactual audits: two forks of the same turn that differ only
//! in one side's action can be compared to tell whether that action changed anything.

use chomp_engine::Engine;
use chomp_engine::Enums::MonStateIndexName as S;
use chomp_rt::{B256, U256};

use crate::sim::Sim;
use crate::view::{active_mon_indices, mon_skip_turn, mon_state, team_size, Seat, VCPU, VOPP};

const OBS: Seat = Seat { cpu: 1 };

/// Everything a turn can change, minus the mover's active stamina: actives, KOs, every mon's
/// state deltas, every effect (address + data) on both sides and the battlefield, stat-boost
/// source words, and the battle's globalKV entries.
pub fn signature(sim: &mut Sim, bk: B256, skip: Option<(u8, usize)>) -> Vec<u8> {
    let mut v: Vec<u8> = Vec::with_capacity(4096);
    let (a0, a1) = active_mon_indices(sim, OBS, bk);
    v.extend_from_slice(&(a0 as u64).to_le_bytes());
    v.extend_from_slice(&(a1 as u64).to_le_bytes());
    for (side, vp) in [(0u64, VOPP), (1u64, VCPU)] {
        let n = team_size(sim, OBS, vp);
        for i in 0..n {
            for ix in [S::Hp, S::Stamina, S::Speed, S::Attack, S::Defense, S::SpecialAttack, S::SpecialDefense] {
                if ix == S::Stamina && skip == Some((vp, i)) {
                    continue;
                }
                v.extend_from_slice(&mon_state(sim, OBS, bk, vp, i, ix).to_le_bytes());
            }
            v.push(mon_skip_turn(sim, OBS, bk, vp, i) as u8);
            let (effs, _) = Engine::getEffects(&mut sim.world, bk, U256::from(side), U256::from(i as u64));
            for e in &effs {
                v.extend_from_slice(e.effect.as_slice());
                v.extend_from_slice(e.data.as_slice());
            }
            v.push(0xEF);
        }
    }
    let (g, _) = Engine::getEffects(&mut sim.world, bk, U256::from(2u64), U256::ZERO);
    for e in &g {
        v.extend_from_slice(e.effect.as_slice());
        v.extend_from_slice(e.data.as_slice());
    }
    // globalKV: enumerate exactly as Engine.getBattle does (count + packed key-slot buffer).
    let kv_count = sim.world.Engine.battleConfig.read(&bk, |c| c.globalKVCount) as usize;
    let mut kv: Vec<(u64, B256)> = Vec::new();
    for slot in 0..(kv_count + 3) / 4 {
        let packed: U256 = sim.world.Engine.globalKVKeySlots.read(&bk, |m| m.get(&U256::from(slot as u64)));
        for j in 0..(kv_count - slot * 4).min(4) {
            let k = u64::try_from((packed >> (j * 64)) & U256::from(u64::MAX)).unwrap_or(0);
            let val: B256 = sim.world.Engine.globalKV.read(&bk, |m| m.get(&k));
            kv.push((k, val));
        }
    }
    kv.sort_by_key(|x| x.0);
    for (k, val) in kv {
        v.extend_from_slice(&k.to_le_bytes());
        v.extend_from_slice(val.as_slice());
    }
    for side in 0..2u64 {
        v.extend_from_slice(
            &u64::try_from(Engine::getKOBitmap(&mut sim.world, bk, U256::from(side))).unwrap_or(0).to_le_bytes(),
        );
        let _ = team_size(sim, OBS, if side == 0 { VOPP } else { VCPU });
    }
    v
}

