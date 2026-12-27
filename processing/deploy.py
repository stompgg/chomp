#!/usr/bin/env python3
"""
Deploy the whole game:
1. Validate move contracts against CSV data
2. Generate the Solidity deploy scripts (script/Deploy.s.sol and script/mons/)
3. Broadcast script/Deploy.s.sol
4. Record the addresses in deployments.json and rebuild munch's and belch's files (sync.py)

If a broadcast stops partway, --resume sends the rest of it and then does step 4, unless a
transaction reverted on chain. Nothing is recorded until every transaction has succeeded.

To rebuild the client files without deploying, run sync.py by itself.

Usage:
    python processing/deploy.py --testnet|--mainnet [--dry-run | --resume] [--rpc-url <RPC_URL>]
"""

import argparse
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

# Add processing directory to path for local imports
sys.path.insert(0, str(Path(__file__).parent))

from addressBook import add_deploy
from sync import sync


@dataclass(frozen=True)
class Network:
    name: str
    chain_id: int
    rpc_url: str


MAINNET = Network("MAINNET", 4326, "https://mainnet.megaeth.com/rpc")
TESTNET = Network("TESTNET", 6343, "https://carrot.megaeth.com/rpc")

CHOMP = Path(__file__).resolve().parent.parent
SCRIPT = "script/Deploy.s.sol"
SENDER = "0x4206957609f2936D166aF8E5d0870a11496302AD"
# forge asks for the keystore password itself.
SIGNER = ["--account", "defaultKey"]


def print_banner(text: str) -> None:
    """Print a section banner."""
    print(f"\n{'='*60}\n{text}\n{'='*60}", flush=True)


def build() -> None:
    """Validate the contracts and regenerate the deploy scripts."""
    from generateSolidity import run as generate
    from validateEffectBitmaps import run as validate_effect_bitmaps
    from validateMoves import run as validate_moves

    # These resolve CSV and src paths relative to the working directory.
    os.chdir(CHOMP)
    print_banner("Validating move contracts against CSV data")
    if not validate_moves():
        raise RuntimeError("Move validation failed. Fix issues before deploying.")
    print_banner("Validating effect getStepsBitmap() ALWAYS_APPLIES_BIT usage")
    if not validate_effect_bitmaps():
        raise RuntimeError("Effect bitmap validation failed. Fix issues before deploying.")
    print_banner("Generating the Solidity deploy scripts")
    if not generate():
        raise RuntimeError("Solidity generation failed.")


def check_chain(network: Network, rpc_url: str) -> None:
    """A wrong RPC would deploy to one network and record it as another."""
    result = subprocess.run(["cast", "chain-id", "--rpc-url", rpc_url], capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(f"can't reach {rpc_url}: {result.stderr.strip()}")
    if int(result.stdout) != network.chain_id:
        raise RuntimeError(f"{rpc_url} is chain {result.stdout.strip()}, not {network.name} ({network.chain_id})")


def run_forge(rpc_url: str, *flags: str) -> None:
    """Run the deploy script, with forge attached to the terminal."""
    cmd = ["forge", "script", f"{SCRIPT}:Deploy", "--rpc-url", rpc_url, "--sender", SENDER, "--non-interactive", *flags]
    if subprocess.run(cmd, cwd=CHOMP).returncode:
        raise RuntimeError("forge script failed")


def read_broadcast(network: Network) -> tuple[list[tuple[str, str]], str]:
    """(name, address) of every contract in the last broadcast, and all its calldata."""
    path = CHOMP / "broadcast" / Path(SCRIPT).name / str(network.chain_id) / "run-latest.json"
    run = json.loads(path.read_text())
    done = sum(receipt["status"] == "0x1" for receipt in run["receipts"])
    if run["pending"] or done != len(run["transactions"]):
        raise RuntimeError(f"only {done} of {len(run['transactions'])} transactions succeeded. One reverted on "
                           "chain, which --resume can't retry: run a new deploy")
    deployed = re.findall(r"\(([^(),]+), (0x[0-9a-fA-F]{40})\)", run["returns"]["0"]["value"])
    return deployed, "".join(tx["transaction"]["input"] for tx in run["transactions"])


def deploy(network: Network, rpc_url: str, *, dry_run: bool, resume: bool, skip_build: bool) -> None:
    """Run the pipeline. Raises RuntimeError on any step failure."""
    check_chain(network, rpc_url)
    if not (skip_build or resume):
        build()

    if dry_run:
        print_banner("Simulating the deploy")
        run_forge(rpc_url)
        return

    print_banner("Resuming the last deploy" if resume else "Deploying")
    flags = ["--broadcast", "--skip-simulation", "--legacy", "-g", "100", "--slow", *SIGNER]
    try:
        run_forge(rpc_url, *flags, *(["--resume"] if resume else []))
    except RuntimeError as e:
        raise RuntimeError(f"{e}. If transactions were sent, --resume continues from there; "
                           "without it the next run deploys everything again.") from e
    deployed, calldata = read_broadcast(network)
    add_deploy(CHOMP, network.name, deployed, calldata)
    print(f"Recorded {len(deployed)} contracts in deployments.json")

    print_banner("Syncing munch and belch")
    sync()


def main() -> None:
    parser = argparse.ArgumentParser(description="Deploy the whole game")
    parser.add_argument("--rpc-url", help="RPC URL for the target network (defaults to MegaETH's)")

    network_group = parser.add_mutually_exclusive_group(required=True)
    network_group.add_argument("-m", "--mainnet", dest="network", action="store_const", const=MAINNET,
                               help="Deploy to mainnet")
    network_group.add_argument("-t", "--testnet", dest="network", action="store_const", const=TESTNET,
                               help="Deploy to testnet")

    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument("--dry-run", action="store_true",
                            help="Simulate the deploy against the network without sending anything")
    mode_group.add_argument("--resume", action="store_true",
                            help="Send the rest of a deploy that stopped partway")
    parser.add_argument("--skip-build", action="store_true",
                        help="Skip validation and Solidity generation (assume already up to date)")
    args = parser.parse_args()

    rpc_url = args.rpc_url or args.network.rpc_url
    print(f"Network: {args.network.name}\nRPC URL: {rpc_url}\nSender: {SENDER}")
    try:
        deploy(args.network, rpc_url, dry_run=args.dry_run, resume=args.resume, skip_build=args.skip_build)
    except (RuntimeError, subprocess.CalledProcessError) as e:
        sys.exit(f"\nERROR: {e}")
    print_banner("DRY RUN COMPLETE" if args.dry_run else "DEPLOYMENT COMPLETE!")


if __name__ == "__main__":
    main()
