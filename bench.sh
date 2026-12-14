#!/usr/bin/env bash
# chomp bot benchmark — setup and scoring.
#
#   ./bench.sh setup              generate the engine and build (first time, slow)
#   ./bench.sh run --bot greedy   score a bot against the ladder
#   ./bench.sh test               run the bot smoke tests
#   ./bench.sh pgo                build profile-guided binaries (optional; needs llvm-profdata)
#
# See BENCH.md for how to write a bot.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$ROOT/transpiler/rs-output"
export CHOMP_ROOT="$ROOT"

need() {
  command -v "$1" >/dev/null 2>&1 || { echo "bench.sh: '$1' is required but not on PATH" >&2; exit 1; }
}

setup() {
  need python3
  need cargo
  echo "==> generating the Rust engine from the Solidity source"
  python3 -m transpiler src/ --target rust
  echo "==> building (first run compiles the engine and its deps; ~35s on 8 cores, plus crate downloads)"
  cargo build --release --manifest-path "$OUT/Cargo.toml" -p chomp-strategies
  echo "==> ready. Try: ./bench.sh run --bot greedy"
}

# The engine is generated, not committed, so a fresh checkout has to build once.
require_build() {
  if [ ! -x "$OUT/target/release/bench" ]; then
    echo "bench.sh: not built yet — running setup first." >&2
    setup
  fi
}

# The llvm-profdata whose LLVM major matches rustc's, or exit with how to get one.
find_profdata() {
  local want cand have
  want="$(rustc -vV | sed -n 's/^LLVM version: \([0-9]*\).*/\1/p')"
  for cand in "${LLVM_PROFDATA:-}" \
              "$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin/llvm-profdata" \
              "$(command -v llvm-profdata || true)" \
              "$(brew --prefix llvm 2>/dev/null || true)/bin/llvm-profdata" \
              "$(brew --prefix "llvm@$want" 2>/dev/null || true)/bin/llvm-profdata"; do
    [ -n "$cand" ] && [ -x "$cand" ] || continue
    have="$("$cand" --version | sed -n 's/.*LLVM version \([0-9]*\).*/\1/p' | head -1)"
    [ "$have" = "$want" ] && { echo "$cand"; return; }
  done
  echo "bench.sh: no llvm-profdata for LLVM $want (rustc's). Install one with" >&2
  echo "  rustup component add llvm-tools   (rustup toolchains)" >&2
  echo "  brew install llvm                 (Homebrew rust)" >&2
  echo "or point LLVM_PROFDATA at it." >&2
  exit 1
}

# Profile-guided build: instrument, train on a mixed arena workload, rebuild with the profile.
pgo() {
  need python3
  need cargo
  local profdata dir bin jobs
  profdata="$(find_profdata)"
  dir="${PGO_DIR:-$OUT/target-pgo}"
  jobs="${PGO_THREADS:-$(getconf _NPROCESSORS_ONLN)}"
  [ -f "$OUT/Cargo.toml" ] || python3 -m transpiler src/ --target rust
  rm -rf "$dir/profraw" "$dir/merged.profdata"
  mkdir -p "$dir/profraw"

  echo "==> building instrumented binaries"
  RUSTFLAGS="-Cprofile-generate=$dir/profraw -Cllvm-args=-vp-counters-per-site=8" \
    cargo build --release --manifest-path "$OUT/Cargo.toml" -p chomp-strategies --target-dir "$dir/gen"

  echo "==> training (seeds differ from the published ladder's)"
  bin="$dir/gen/release"
  "$bin/bench" --bot search-shipped --games 40 --seed 0x5eed1 --threads "$jobs" >/dev/null
  "$bin/bench" --bot doubles-sparse-shipped --mode doubles --games 40 --seed 0x5eed2 --threads "$jobs" >/dev/null
  "$bin/bench" --bot greedy --games 200 --seed 0x5eed3 --threads "$jobs" >/dev/null
  "$bin/bench" --bot heuristic --games 200 --seed 0x5eed4 --threads "$jobs" >/dev/null
  "$bin/analyze" --games 400 --seed 0x5eed5 --threads "$jobs" >/dev/null
  "$bin/analyze" --games 100 --mode doubles --seed 0x5eed6 --threads "$jobs" >/dev/null
  "$profdata" merge -o "$dir/merged.profdata" "$dir/profraw"

  echo "==> building profile-optimized binaries"
  RUSTFLAGS="-Cprofile-use=$dir/merged.profdata" \
    cargo build --release --manifest-path "$OUT/Cargo.toml" -p chomp-strategies --target-dir "$dir/use"
  echo "==> PGO binaries: $dir/use/release (e.g. $dir/use/release/bench --bot greedy)"
}

cmd="${1:-}"
shift || true

case "$cmd" in
  setup) setup ;;
  pgo) pgo ;;
  run)
    require_build
    exec "$OUT/target/release/bench" "$@"
    ;;
  arena)
    require_build
    exec "$OUT/target/release/arena" "$@"
    ;;
  test)
    need cargo
    exec cargo test --release --manifest-path "$OUT/Cargo.toml" -p chomp-strategies "$@"
    ;;
  *)
    sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
