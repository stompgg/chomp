//! Play an exact list of games: the engine room of `scripts/mon_value.py`.
//!
//!   matches --bot search-shipped [--threads T] < games > results
//!
//! One game per stdin line: `SEED P0 P1`, a side being `mon:lanes` joined by commas (mon ids are
//! mons.csv's, lanes catalog digits), e.g. `7 0:0123,3:0123,9:1234,2:0123 5:0123,...`. One result per
//! stdout line, in order: the winning side (0 / 1), `-` for the turn cap, `!` for a panicked game.

use std::io::Read;

use chomp_strategies::cli::{arg, chomp_root, threads};
use chomp_strategies::config::Pilot;
use chomp_strategies::draft::{equip_lanes, Draft};
use chomp_strategies::game::{play, run_batch, Match};
use chomp_strategies::roster::{address_book, load_roster, Roster};

fn side(roster: &Roster, text: &str) -> (Vec<u32>, Vec<chomp_engine::Structs::Mon>) {
    text.split(',')
        .map(|m| {
            let (id, lanes) = m.split_once(':').unwrap_or_else(|| panic!("bad mon {m:?}"));
            let id: u32 = id.parse().unwrap_or_else(|_| panic!("bad mon id {m:?}"));
            let rm = roster.mon_by_id(id).unwrap_or_else(|| panic!("no mon {id}"));
            let lanes: Vec<usize> = lanes.chars().map(|c| c.to_digit(10).unwrap_or_else(|| panic!("bad lane {m:?}")) as usize).collect();
            assert!(!lanes.is_empty() && lanes.len() <= 4 && lanes.iter().all(|&l| l < rm.catalog.len()), "bad lanes {m:?}");
            (id, equip_lanes(rm, &lanes))
        })
        .unzip()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let pilot = Pilot::named(&arg(&args, "--bot").expect("--bot NAME"));
    let roster = load_roster(&chomp_root());
    let book = address_book();
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text).expect("stdin");
    let games: Vec<Match> = text
        .lines()
        .map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            assert_eq!(f.len(), 3, "bad game {l:?}");
            let ((i0, t0), (i1, t1)) = (side(&roster, f[1]), side(&roster, f[2]));
            Match::new(f[0].parse().expect("seed"), pilot.mode(), Draft { ids: [i0, i1], teams: [t0, t1] }, [pilot; 2])
        })
        .collect();
    let out: Vec<&str> = run_batch(&games, threads(&args), |m| play(m, &book, &mut ()))
        .iter()
        .map(|r| match r {
            Ok(o) => match o.winner { Some(0) => "0", Some(_) => "1", None => "-" },
            Err(_) => "!",
        })
        .collect();
    println!("{}", out.join("\n"));
}
