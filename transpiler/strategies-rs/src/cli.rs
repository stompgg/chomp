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

/// `flag`'s comma-separated values, each through `parse` (`def` when absent); panics on a bad value.
pub fn list<T>(args: &[String], flag: &str, def: &str, parse: impl Fn(&str) -> Option<T>) -> Vec<T> {
    arg(args, flag).unwrap_or(def.to_string()).split(',').map(|s| parse(s.trim()).unwrap_or_else(|| panic!("{flag}: bad value {s:?}"))).collect()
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

