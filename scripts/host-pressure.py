#!/usr/bin/env python3
"""Check this Mac's memory pressure before a heavy build."""

import argparse
import re
import subprocess
import sys

PRESSURE_LEVELS = {1: "normal", 2: "warn", 4: "critical"}


def swap_used_mb() -> float:
    usage = subprocess.check_output(["sysctl", "-n", "vm.swapusage"], text=True)
    used = re.search(r"\bused = ([0-9]+(?:\.[0-9]+)?)M\b", usage)
    if used is None:
        raise RuntimeError(f"Unrecognized vm.swapusage: {usage.strip()}")
    return float(used[1])


def free_memory_percent() -> int:
    return int(subprocess.check_output(["sysctl", "-n", "kern.memorystatus_level"], text=True))


def pressure() -> str:
    level = subprocess.check_output(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"], text=True).strip()
    if not level.isdigit() or int(level) not in PRESSURE_LEVELS:
        raise RuntimeError(f"Unrecognized kern.memorystatus_vm_pressure_level: {level}")
    return PRESSURE_LEVELS[int(level)]


def check() -> None:
    level = pressure()
    if level != "normal":
        raise SystemExit(
            f"Memory pressure is {level}. Stop stale processes before a heavy build (largest compressed first: "
            "top -l 1 -o cmprs -n 10), then re-run."
        )
    print(f"Memory pressure is normal: {free_memory_percent()}% free, {swap_used_mb() / 1024:.1f} GB swap in use.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    operations = parser.add_subparsers(dest="operation", required=True)
    operations.add_parser("check", help="fail unless memory pressure is normal")
    parser.parse_args()
    check()


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
