"""deployments.json: every contract address and packed move or ability word, per network.

A word is stored as it was deployed. Later CSV edits don't change what is on chain, so only a deploy
may rewrite one.
"""

import csv
import hashlib
import json
import re
from pathlib import Path
from typing import Callable

from generateSolidity import contract_name_from_move_or_ability, get_mon_directory_name, is_json_move, json_move_effect
from packMoves import detect_inline_ability, inline_params_from_csv, pack_ability, pack_move

NETWORKS = ("MAINNET", "TESTNET")
Record = dict[str, dict[str, str]]


def address_key(name: str) -> str:
    """'King's Leisure', 'KING'S LEISURE' or 'KingsLeisure' -> KINGS_LEISURE."""
    name = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", name)
    name = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", name)
    name = re.sub(r"[^A-Z0-9_]", "", re.sub(r"[ -]", "_", name).upper())
    return re.sub(r"_+", "_", name)


def load(chomp: Path) -> Record:
    data = json.loads((chomp / "deployments.json").read_text())
    return {network: data[network] for network in NETWORKS}


def save(chomp: Path, record: Record) -> None:
    text = json.dumps({n: dict(sorted(record[n].items())) for n in NETWORKS}, indent=2)
    (chomp / "deployments.json").write_text(text + "\n")


def placeholder(key: str) -> int:
    """A distinct stand-in address (0xdeaddead...) for a contract with none yet: clients look contracts up by address."""
    return int("deaddead" + hashlib.sha256(key.encode()).hexdigest()[:32], 16)


def catalog_words(chomp: Path, address_of: Callable[[str], int]) -> dict[str, str]:
    """{key: word} for every move and ability in the CSVs, given each contract's address."""
    words: dict[str, str] = {}
    with open(chomp / "drool" / "moves.csv", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            name, mon = row["Name"].strip(), row["Mon"].strip()
            if is_json_move(mon, name, str(chomp)):
                effect = json_move_effect(mon, name, str(chomp))
                word = pack_move(inline_params_from_csv(row), address_of(address_key(effect)) if effect else 0)
                words[address_key(name)] = f"0x{word:064x}"
            else:
                words[address_key(name)] = f"0x{address_of(address_key(name)):040x}"
    with open(chomp / "drool" / "abilities.csv", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            name = row["Name"].strip()
            contract = f"{contract_name_from_move_or_ability(name)}.sol"
            source = chomp / "src" / "mons" / get_mon_directory_name(row["Mon"].strip()) / contract
            address, kind = address_of(address_key(name)), detect_inline_ability(str(source))
            words[address_key(name)] = f"0x{address:040x}" if kind is None else f"0x{pack_ability(kind, address):064x}"
    return words


def add_deploy(chomp: Path, network: str, deployed: list[tuple[str, str]], calldata: str) -> None:
    """Record a full deploy's (name, address) pairs, with the words its createMon calls registered."""
    addresses = {address_key(name): address.lower() for name, address in deployed}
    words = catalog_words(chomp, lambda key: int(addresses[key], 16))
    # Packed words come from the CSVs as they are now, which a resumed deploy may predate.
    changed = [key for key, word in words.items() if len(word) == 66 and word[2:] not in calldata]
    if changed:
        raise RuntimeError(f"the CSVs no longer match what was deployed: {', '.join(changed)}")
    record = load(chomp)
    record[network].update(addresses)
    record[network].update(words)
    save(chomp, record)


def with_placeholders(chomp: Path, record: Record) -> Record:
    """The record plus a stand-in for every move and ability a network doesn't have yet."""
    filled = {}
    for network, words in record.items():
        def address_of(key: str) -> int:
            return int(words[key], 16) & ((1 << 160) - 1) if key in words else placeholder(key)

        filled[network] = {**catalog_words(chomp, address_of), **words}
    return filled
