//! Find a "typical-world" search salt: one whose turn roll lands every high-impact random check on
//! its most likely outcome for both attacker indices (`search::is_typical_rng` lists the checks).
//! Rerun after changing a roll derivation, and update `search::TYPICAL_SALT`.
//!
//!   cargo run --release -p chomp-strategies --bin saltfind [N]     first N typical salts
//!   cargo run --release -p chomp-strategies --bin saltfind --show S  the rolls salt S produces

use chomp_engine::moves::AttackCalculator;
use chomp_rt::U256;
use chomp_strategies::search::{is_typical_rng, turn_rng};

fn show(s: u128) {
    let rng = turn_rng(s);
    for idx in 0..2u64 {
        let i = U256::from(idx);
        let h: U256 = AttackCalculator::mixRngForAttacker(rng, i);
        let eff = (0..=100u32).find(|&a| AttackCalculator::shouldApplyEffect(rng, i, 50, 1, a)).unwrap_or(101);
        println!(
            "salt {s} attacker {idx}: accuracy roll {} | scaling roll mod 11 = {} | crit roll {} | effect fires at >= {}% | gachachacha {}",
            h.wrapping_to::<u64>() % 100,
            (h >> 64usize).wrapping_to::<u64>() % 11,
            (h >> 128usize) % U256::from(100u64),
            eff,
            h % U256::from(210u64)
        );
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if let Some(i) = args.iter().position(|a| a == "--show") {
        show(args[i + 1].parse().unwrap());
        return;
    }
    let want: usize = args.get(1).map(|v| v.parse().unwrap()).unwrap_or(1);
    let mut found = 0;
    for s in 1u128.. {
        if is_typical_rng(turn_rng(s)) {
            println!("salt {s} (0x{s:x})");
            found += 1;
            if found >= want {
                break;
            }
        }
    }
}
