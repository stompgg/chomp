#!/usr/bin/env python3
"""
Meta-script to orchestrate the full deployment pipeline:
1. Validate move contracts against CSV data
2. Generate Solidity deploy scripts (script/mons/Setup<Mon>.s.sol)
3. Run the forge scripts -> parse output -> update .env (raw addresses)
4. Record the addresses in deployments.json and rebuild munch's and belch's files (sync.py)

To rebuild the client files without deploying, run sync.py by itself.

Usage:
    python processing/deploy.py [--rpc-url <RPC_URL>] --testnet|--mainnet
"""

import argparse
import getpass
import json
import os
import re
import subprocess
import sys
from pathlib import Path

# Add processing directory to path for local imports
sys.path.insert(0, str(Path(__file__).parent))

from addressBook import add_deploy
from sync import sync


# Constants
SENDER = "0x4206957609f2936D166aF8E5d0870a11496302AD"
ACCOUNT = "defaultKey"

# Default RPC URLs
DEFAULT_RPC_MAINNET = "https://mainnet.megaeth.com/rpc"
DEFAULT_RPC_TESTNET = "https://carrot.megaeth.com/rpc"

def build_script_list(chomp_dir: Path) -> list[str]:
    """forge targets to broadcast, in order: periphery, one script per mon, then the mon page.

    Mon order comes from mons.csv (ascending id) because createMon rejects non-sequential ids.
    """
    from generateSolidity import mon_script_targets

    return [
        "script/EngineAndPeriphery.s.sol",
        *mon_script_targets(str(chomp_dir)),
        "script/PublishMonPage.s.sol",
    ]


def get_chomp_dir() -> Path:
    """Get the chomp directory (parent of processing/)."""
    return Path(__file__).parent.parent


def print_banner(text: str) -> None:
    """Print a section banner."""
    print(f"\n{'='*60}")
    print(text)
    print(f"{'='*60}")


def parse_deploy_data(output: str) -> list[tuple[str, str]]:
    """Parse DeployData output from forge script."""
    pattern = r'DeployData\(\{\s*name:\s*"([^"]+)",\s*contractAddress:\s*(0x[a-fA-F0-9]+)\s*\}\)'
    return re.findall(pattern, output)


def update_env_file(matches: list[tuple[str, str]], env_path: Path):
    """Update .env file with new addresses, merging with existing."""
    # Read existing .env
    existing = {}
    if env_path.exists():
        with open(env_path, 'r') as f:
            for line in f:
                line = line.strip()
                if line and '=' in line and not line.startswith('#'):
                    key, value = line.split('=', 1)
                    existing[key] = value

    # Add new addresses
    for name, address in matches:
        # Drop characters that are invalid in an env var name (e.g. "King's Leisure").
        key = re.sub(r'[^A-Z0-9_]', '', name.upper().replace(" ", "_").replace("-", "_"))
        existing[key] = address

    # Write back sorted
    with open(env_path, 'w') as f:
        for key in sorted(existing.keys()):
            f.write(f"{key}={existing[key]}\n")


def get_prev_gacha_registry(network: str, chomp_dir: Path) -> str | None:
    """Read the currently-deployed GachaTeamRegistry address from deployments.json.

    The newly-deployed registry takes this as its PREVIOUS_REGISTRY so players can
    self-migrate their progression. deployments.json is chomp's own canonical record
    (network-specific), so we read whichever of MAINNET/TESTNET matches this deploy.

    Returns None (→ migration disabled, address(0)) if the record or the key is missing.
    """
    deployments_file = chomp_dir / "deployments.json"
    if not deployments_file.exists():
        print(f"⚠️  {deployments_file} not found; "
              "PREVIOUS_REGISTRY defaults to address(0) (migration disabled)")
        return None

    record = json.loads(deployments_file.read_text())
    addr = record.get(network.upper(), {}).get("GACHA_TEAM_REGISTRY")
    if not addr:
        print(f"⚠️  GACHA_TEAM_REGISTRY not found for {network.upper()} in deployments.json; "
              "PREVIOUS_REGISTRY defaults to address(0) (migration disabled)")
        return None
    return addr


def run_forge_script(
    script_path: str,
    rpc_url: str,
    password: str,
    chomp_dir: Path,
    dry_run: bool = False,
    extra_env: dict | None = None,
) -> str:
    """Run a forge script and return the output. Raises RuntimeError on failure."""
    cmd = [
        "forge", "script", script_path,
        "--rpc-url", rpc_url,
        "--account", ACCOUNT,
        "--sender", SENDER,
        "--broadcast",
        "--skip-simulation",
        "--legacy",
        "--non-interactive",
        "-g", "100",
        "--slow",
    ]
    # password is None on dry runs (never prompted); only pass it when present.
    if password is not None:
        cmd += ["--password", password]

    print_banner(f"Running: {script_path}")

    if dry_run:
        if extra_env:
            print(f"[DRY RUN] With env: {extra_env}")
        print(f"[DRY RUN] Would execute: {' '.join(cmd)}")
        return ""

    # Forge reads PREV_GACHA_TEAM_REGISTRY (and friends) via vm.envOr; merge over the
    # inherited environment so explicitly-passed values win over any .env entry.
    env = {**os.environ, **extra_env} if extra_env else None

    result = subprocess.run(
        cmd,
        cwd=chomp_dir,
        capture_output=True,
        text=True,
        env=env,
    )

    # Print stdout for visibility
    if result.stdout:
        print(result.stdout)

    # Print stderr (forge often outputs here too)
    if result.stderr:
        print(result.stderr, file=sys.stderr)

    if result.returncode != 0:
        raise RuntimeError(f"Script {script_path} failed with return code {result.returncode}")

    # Return combined output for parsing
    return result.stdout + result.stderr


def run_deploy(args, network, rpc_url, password, chomp_dir, env_path):
    """Run the full deploy pipeline. Raises RuntimeError on any step failure."""
    # Run validation and Solidity generation.
    if not args.skip_build:
        # validateMoves / generateSolidity resolve CSV + src paths relative to CWD.
        os.chdir(chomp_dir)

        print_banner("Validating move contracts against CSV data")
        from validateMoves import run as run_validate
        if not run_validate():
            raise RuntimeError("Move validation failed. Fix issues before deploying.")

        print_banner("Validating effect getStepsBitmap() ALWAYS_APPLIES_BIT usage")
        from validateEffectBitmaps import run as run_validate_effect_bitmaps
        if not run_validate_effect_bitmaps():
            raise RuntimeError("Effect bitmap validation failed. Fix issues before deploying.")

        print_banner("Generating per-mon Solidity deployment scripts (script/mons/)")
        from generateSolidity import run as run_solidity
        if not run_solidity():
            raise RuntimeError("Solidity generation failed.")

    # Collect all addresses across forge scripts.
    all_addresses: list[tuple[str, str]] = []

    # Run forge scripts and update .env after each.
    for script_path in build_script_list(chomp_dir):
        # EngineAndPeriphery deploys a new GachaTeamRegistry; point it at the prior
        # one (from the canonical deployments record for this network) so players can migrate.
        extra_env = None
        if "EngineAndPeriphery" in script_path:
            prev_gacha = get_prev_gacha_registry(network, chomp_dir)
            if prev_gacha:
                extra_env = {"PREV_GACHA_TEAM_REGISTRY": prev_gacha}
                print(f"PREVIOUS_REGISTRY for new GachaTeamRegistry = {prev_gacha} ({network})")

        output = run_forge_script(
            script_path,
            rpc_url,
            password,
            chomp_dir,
            dry_run=args.dry_run,
            extra_env=extra_env,
        )

        # Parse and update .env.
        matches = parse_deploy_data(output)
        if matches:
            print(f"\nParsed {len(matches)} contract addresses")
            all_addresses.extend(matches)
            if not args.dry_run:
                update_env_file(matches, env_path)
                print(f"Updated .env with {len(matches)} addresses")
        else:
            print("No DeployData found in output")

    if args.dry_run:
        print("[DRY RUN] Would record the addresses in deployments.json and sync munch and belch")
        return
    add_deploy(chomp_dir, network.upper(), all_addresses)
    print_banner("Syncing munch and belch")
    sync()


def main():
    parser = argparse.ArgumentParser(
        description='Orchestrate full deployment pipeline'
    )
    parser.add_argument(
        '--rpc-url',
        help='RPC URL for the target network (defaults to MegaETH RPC based on network)'
    )

    network_group = parser.add_mutually_exclusive_group(required=True)
    network_group.add_argument(
        '-m', '--mainnet',
        action='store_true',
        help='Deploy to mainnet'
    )
    network_group.add_argument(
        '-t', '--testnet',
        action='store_true',
        help='Deploy to testnet'
    )

    parser.add_argument(
        '--dry-run',
        action='store_true',
        help='Print commands without executing'
    )
    parser.add_argument(
        '--skip-build',
        action='store_true',
        help='Skip validation and Solidity generation (assume already up to date)'
    )

    args = parser.parse_args()
    network = "mainnet" if args.mainnet else "testnet"

    # Use default RPC URL if not provided
    rpc_url = args.rpc_url or (DEFAULT_RPC_MAINNET if args.mainnet else DEFAULT_RPC_TESTNET)

    chomp_dir = get_chomp_dir()
    env_path = chomp_dir / ".env"

    print(f"Deploying to {network.upper()}")
    print(f"RPC URL: {rpc_url}")
    print(f"Sender: {SENDER}")
    print(f"Chomp directory: {chomp_dir}")

    # Prompt for password once 
    password = None
    if not args.dry_run:
        password = getpass.getpass("Enter keystore password: ")

    try:
        run_deploy(args, network, rpc_url, password, chomp_dir, env_path)
    except (RuntimeError, subprocess.CalledProcessError) as e:
        print(f"\nERROR: {e}", file=sys.stderr)
        sys.exit(1)

    print_banner("DEPLOYMENT COMPLETE!")


if __name__ == "__main__":
    main()
