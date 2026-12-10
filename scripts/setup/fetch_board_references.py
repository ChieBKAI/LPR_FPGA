#!/usr/bin/env python3
"""Fetch the board reference repositories at the commits used for this release."""
import json
from pathlib import Path
import subprocess


def git(*args):
    subprocess.run(["git", *args], check=True)


def main():
    root = Path(__file__).resolve().parents[2]
    config = json.loads((root / "config/catapult_v3_pcie_ddr4.json").read_text())
    for ref in config["sources"]:
        checkout = root / ref["path"]
        if checkout.exists():
            head = subprocess.check_output(
                ["git", "-C", checkout, "rev-parse", "HEAD"], text=True
            ).strip()
            if head != ref["commit"]:
                raise SystemExit(f"{checkout} is at {head}. Expected {ref['commit']}.")
        else:
            git("clone", "--no-checkout", ref["url"], checkout)
            git("-C", checkout, "checkout", "--detach", ref["commit"])


if __name__ == "__main__":
    main()
