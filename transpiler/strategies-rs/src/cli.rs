//! Command-line helpers shared by the `src/bin` tools.

use std::path::PathBuf;

/// The value following `flag` in `args`, if the flag is present.
pub fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}

/// `flag`'s value as an unsigned integer (decimal, or hex with a `0x` prefix); `def` when the
/// flag is absent or its value does not parse.
pub fn arg_u(args: &[String], flag: &str, def: u64) -> u64 {
    match arg(args, flag) {
        Some(v) if v.starts_with("0x") => u64::from_str_radix(&v[2..], 16).unwrap_or(def),
        Some(v) => v.parse().unwrap_or(def),
        None => def,
    }
}

/// Whether the bare `flag` is present.
pub fn has(args: &[String], flag: &str) -> bool {
    args.iter().any(|a| a == flag)
}

/// `--threads`, defaulting to every core.
pub fn threads(args: &[String]) -> usize {
    let cores = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
    arg_u(args, "--threads", cores as u64) as usize
}

/// The repo root the game data (drool/*.csv, src/mons/*.json) is read from: `CHOMP_ROOT`, else
/// the root inferred from this crate's location.
pub fn chomp_root() -> PathBuf {
    std::env::var("CHOMP_ROOT")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join(".."))
}

/// The pilot a flag names (a config name or override spec, see [`crate::config`]), else `default`;
/// exits with the config error on a bad spec.
pub fn pilot(args: &[String], flag: &str, default: &str) -> crate::config::Pilot {
    let spec = arg(args, flag).unwrap_or_else(|| default.to_string());
    crate::config::parse(&spec).unwrap_or_else(|e| {
        eprintln!("{flag}: {e}");
        std::process::exit(2)
    })
}

/// Print a mon × mon grid: labels cut to 6 characters, `·` on the diagonal, `cell(row, col)`
/// right-aligned in 7 columns elsewhere.
pub fn print_grid(labels: &[String], cell: impl Fn(usize, usize) -> String) {
    let short = |s: &str| s.chars().take(6).collect::<String>();
    print!("{:<9}", "");
    for l in labels {
        print!("{:>7}", short(l));
    }
    println!();
    for (i, l) in labels.iter().enumerate() {
        print!("{:<9}", short(l));
        for j in 0..labels.len() {
            print!("{:>7}", if i == j { "·".to_string() } else { cell(i, j) });
        }
        println!();
    }
}
