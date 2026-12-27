#!/usr/bin/env python3
"""Collect public CPU batch call traces for a gas audit (no keys or transactions sent).

Example:
  python3 processing/sample_engine_gas.py --from-block 25182695 --to-block 25787495 \
      --cache /tmp/chomp-mainnet-gas

Requires cast and compiled Foundry artifacts. Cached receipts/transactions/traces are
kept outside the repository. Inclusive call costs overlap and must not be summed as
disjoint gas buckets. These are deployed-code observations, not current-source A/Bs.
"""

import argparse
import json
import pathlib
import subprocess
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
EVENTS = {
    "0xb1ca73a76b212b2ee50534a4db61a339f3718472e6486eaecc9100ab6d939e0a": ("singles", 19),
    "0xdd2c1f92ab42857630352ae73cfa77742d3f61867ee041df1de33d8f1ef26dfb": ("doubles", 25),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--from-block", type=int, required=True)
    parser.add_argument("--to-block", type=int, required=True)
    parser.add_argument("--cache", type=pathlib.Path, required=True)
    parser.add_argument("--rpc", default="https://mainnet.megaeth.com/rpc")
    parser.add_argument("--engine")
    args = parser.parse_args()
    deployments = json.loads((ROOT / "deployments.json").read_text())["MAINNET"]
    engine = (args.engine or deployments["ENGINE"]).lower()
    names = {"0x" + address[-40:].lower(): name for name, address in deployments.items()}
    names[engine] = "ENGINE"
    selectors = {}
    for path in (ROOT / "out").glob("*.sol/*.json"):
        artifact = json.loads(path.read_text())
        for signature, selector in artifact.get("methodIdentifiers", {}).items():
            selectors["0x" + selector] = signature.split("(")[0]
    if not selectors:
        parser.error("No method identifiers found; run forge build first")
    if args.from_block > args.to_block:
        parser.error("from-block must not exceed to-block")
    args.cache.mkdir(parents=True, exist_ok=True)

    def cast(*command):
        for attempt in range(5):
            result = subprocess.run(
                ["cast", *command, "--rpc-url", args.rpc],
                capture_output=True, text=True, timeout=120,
            )
            if result.returncode == 0:
                return json.loads(result.stdout)
            if "429" not in result.stderr and "Rate limit" not in result.stderr:
                raise RuntimeError(result.stderr.strip())
            time.sleep(2 ** attempt)
        raise RuntimeError("Public RPC remained rate limited after retries")

    # Verify the network on every run; do not accidentally reuse another chain's cache.
    chain_id = int(cast("rpc", "eth_chainId"), 16)
    scope = args.cache / f"{chain_id}-{engine}-{args.from_block}-{args.to_block}"
    scope.mkdir(exist_ok=True)
    log_path = scope / "logs.json"
    if not log_path.exists():
        logs = cast("logs", "--address", engine, "--from-block", str(args.from_block),
                    "--to-block", str(args.to_block), "--json")
        log_path.write_text(json.dumps(logs))
    logs = json.loads(log_path.read_text())
    samples = [log for log in logs if log["topics"][0] in EVENTS]
    rows = []
    for index, log in enumerate(samples):
        tx = log["transactionHash"]
        cached = scope / f"{tx}.json"
        record = json.loads(cached.read_text()) if cached.exists() else {}
        for kind, command in [
            ("receipt", ("receipt", tx, "--json")),
            ("tx", ("tx", tx, "--json")),
            ("trace", ("rpc", "debug_traceTransaction", tx, '{"tracer":"callTracer"}')),
        ]:
            if kind not in record:
                record[kind] = cast(*command)
                cached.write_text(json.dumps(record))
                time.sleep(0.5)
        mode, stride = EVENTS[log["topics"][0]]
        data = bytes.fromhex(log["data"][2:])
        offset = int.from_bytes(data[:32], "big")
        size = int.from_bytes(data[offset:offset + 32], "big")
        payload = data[offset + 32:offset + 32 + size]
        if len(payload) != size or size < 20 or (size - 20) % stride:
            raise ValueError(f"Unexpected batch event layout in {tx}")
        row = {
            "tx": tx, "block": int(log["blockNumber"], 16),
            "battleKey": log["topics"][1], "mode": mode,
            "turns": (size - 20) // stride,
            "receiptGas": int(record["receipt"]["gasUsed"], 16),
            "engineGas": 0, "calls": {}, "mechanics": {},
            "payload": "0x" + payload.hex(), "calldata": record["tx"]["input"],
        }

        def add(bucket, label, gas):
            value = bucket.setdefault(label, {"calls": 0, "inclusiveGas": 0})
            value["calls"] += 1
            value["inclusiveGas"] += gas

        def visit(call):
            to, sender = call.get("to", "").lower(), call.get("from", "").lower()
            selector = call.get("input", "")[:10]
            method = selectors.get(selector, selector)
            gas = int(call.get("gasUsed", "0x0"), 16)
            if to == engine and method in ("executeBatchedTurns", "executeBatchedSlotTurns"):
                row["engineGas"] += gas
            if to == engine and sender != engine:
                add(row["calls"], method, gas)
            if sender == engine and to != engine:
                add(row["mechanics"], f"{names.get(to, to)}::{method}", gas)
            for child in call.get("calls", []):
                visit(child)

        visit(record["trace"])
        rows.append(row)
        print(f"{index + 1}/{len(samples)} {mode} {row['turns']} turns {tx}", flush=True)
    output = {
        "chainId": chain_id, "engine": engine,
        "fromBlock": args.from_block, "toBlock": args.to_block,
        "scope": "Completed CPU batches only; inclusive costs overlap; deployed-code census",
        "samples": rows,
    }
    summary = scope / "summary.json"
    summary.write_text(json.dumps(output, indent=2) + "\n")
    print(f"Saved {len(rows)} samples to {summary}")


if __name__ == "__main__":
    main()
