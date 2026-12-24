#!/usr/bin/env python3
"""Rebuild every file munch and belch take from chomp. Needs no chain, keystore or network choice.

    python3 processing/sync.py           # rebuild and copy what changed
    python3 processing/sync.py --check   # change nothing; exit 1 if a client is out of date

Everything is built in a temporary directory first, so a failed step leaves both clients as they were.
"""

import argparse
import filecmp
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import addressBook
import clientFiles
import generateMonsTypeScript

CHOMP = Path(__file__).resolve().parent.parent
GAME = CHOMP.parent
MUNCH = Path("munch/src/app/generated")
BELCH = Path("belch/src/generated")
# Directories sync owns outright: a file it didn't build is removed.
MIRRORED = [MUNCH / "sim"]

# (source file, contract, client file, exported name, clients)
ABIS = [
    ("src/Engine.sol", "Engine", "engine.ts", "EngineABI", (MUNCH, BELCH)),
    ("src/matchmaker/SignedMatchmaker.sol", "SignedMatchmaker", "signed-matchmaker.ts", "SignedMatchmakerABI", (MUNCH, BELCH)),
    ("src/hooks/SimplePM.sol", "SimplePM", "simple-pm.ts", "SimplePMABI", (MUNCH, BELCH)),
    ("src/game-layer/GachaTeamRegistry.sol", "GachaTeamRegistry", "gachaTeamRegistry.ts", "GachaTeamRegistryABI", (MUNCH, BELCH)),
    ("src/cpu/CPU.sol", "CPU", "cpu.ts", "CPUABI", (MUNCH,)),
]
MUNCH_HEX = "import { LowercaseHex } from '../types/structs';"
BELCH_HEX = "import { Hex } from 'viem';\ntype LowercaseHex = Lowercase<Hex>;"


def run_all(commands: dict[str, list[str]]) -> None:
    """Run the commands side by side. Output is shown only for the ones that fail."""
    running = {
        name: subprocess.Popen(cmd, cwd=CHOMP, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                               env={**os.environ, "FOUNDRY_PROFILE": "fast"})
        for name, cmd in commands.items()
    }
    failed = []
    for name, process in running.items():
        output, _ = process.communicate()
        if process.returncode:
            print(output, file=sys.stderr)
            failed.append(name)
    if failed:
        raise RuntimeError(f"failed: {', '.join(failed)}")


def build(stage: Path, rust: Path) -> None:
    """Fill `stage` with both clients' files, at the paths they have beside chomp."""
    transpile = [sys.executable, "-m", "transpiler", "src"]
    run_all({
        "ABI build": ["forge", "build", *(source for source, *_ in ABIS)],
        "TypeScript engine": [*transpile, "-o", str(stage / MUNCH / "sim"), "-d", "src", "--emit-metadata"],
        "Rust engine": [*transpile, "--target", "rust", "-o", str(rust)],
    })

    def write(path: Path, text: str) -> None:
        (stage / path).parent.mkdir(parents=True, exist_ok=True)
        (stage / path).write_text(text, encoding="utf-8")

    for source, contract, file, name, clients in ABIS:
        text = clientFiles.render_abi(CHOMP / "out-fast" / Path(source).name / f"{contract}.json", name)
        for client in clients:
            write(client / "abi" / file, text)

    record = addressBook.with_placeholders(CHOMP, addressBook.load(CHOMP))
    for client, type_import in ((MUNCH, MUNCH_HEX), (BELCH, BELCH_HEX)):
        write(client / "address.ts", clientFiles.render_addresses(record, type_import))
        write(client / "eip712Meta.ts", clientFiles.eip712_meta(CHOMP))
        write(client / "eventLayouts.ts", clientFiles.event_layouts(CHOMP))
    write(MUNCH / "type-chart.ts", clientFiles.type_chart(CHOMP))
    write(MUNCH / "type-metadata.ts", clientFiles.type_metadata(CHOMP))
    for file, text in generateMonsTypeScript.generate(CHOMP).items():
        write(MUNCH / file, text)


def cpu_module(stage: Path, rust: Path, check: bool) -> bool:
    """Build munch's compiled CPUs into `stage` if their inputs changed. True if they did."""
    script = GAME / "munch" / "cpu-wasm" / "build.sh"
    env = {**os.environ, "CHOMP_ROOT": str(CHOMP), "CHOMP_RS_OUTPUT": str(rust), "CPU_WASM_OUT_ROOT": str(stage / "munch")}
    if subprocess.run(["bash", str(script), "--check"], env=env, stdout=subprocess.DEVNULL).returncode == 0:
        return False
    if not check:
        print("Building the CPU module...", flush=True)
        subprocess.run(["bash", str(script)], env=env, check=True)
    return True


def differences(stage: Path, clients: list[str]) -> tuple[list[Path], list[Path]]:
    """(files to write, files to remove), as paths beside chomp."""
    built = [p.relative_to(stage) for p in stage.rglob("*") if p.is_file()]
    built = sorted(p for p in built if p.parts[0] in clients)
    write = [p for p in built if not (GAME / p).exists() or not filecmp.cmp(stage / p, GAME / p, shallow=False)]
    remove = [
        path.relative_to(GAME)
        for root in MIRRORED if root.parts[0] in clients
        for path in sorted((GAME / root).rglob("*"))
        if path.is_file() and not (stage / path.relative_to(GAME)).exists()
    ]
    return write, remove


def sync(check: bool = False) -> bool:
    """Bring the clients up to date, or with `check` only report. True if they already were."""
    clients = [name for name in ("munch", "belch") if (GAME / name).is_dir()]
    if not clients:
        raise RuntimeError(f"neither munch nor belch is checked out in {GAME}")
    print(f"Syncing {' and '.join(clients)}")

    with tempfile.TemporaryDirectory() as tmp:
        stage, rust = Path(tmp) / "stage", Path(tmp) / "rust"
        build(stage, rust)
        stale_module = "munch" in clients and cpu_module(stage, rust, check)
        write, remove = differences(stage, clients)
        for path in write:
            print(f"  {'stale' if check else 'wrote'}   {path}")
            if not check:
                (GAME / path).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(stage / path, GAME / path)
        for path in remove:
            print(f"  {'extra' if check else 'removed'} {path}")
            if not check:
                (GAME / path).unlink()
        if check and stale_module:
            print("  stale   munch's CPU module")

    current = not (write or remove or stale_module)
    if current:
        print("Everything is up to date")
    return current


def main() -> None:
    parser = argparse.ArgumentParser(description="Rebuild every file munch and belch take from chomp")
    parser.add_argument("--check", action="store_true", help="change nothing; exit 1 if a client is out of date")
    args = parser.parse_args()
    try:
        current = sync(args.check)
    except (RuntimeError, subprocess.CalledProcessError) as e:
        sys.exit(f"ERROR: {e}")
    sys.exit(1 if args.check and not current else 0)


if __name__ == "__main__":
    main()
