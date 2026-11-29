#!/usr/bin/env python3
"""Print the UDID of the iPhone simulator CI runs the unit tests on.

The newest runtime the selected Xcode can run (no newer than its simulator SDK) wins. The
iPhone Duo boots folded, so a conventional iPhone is preferred whenever one is available.
"""

from __future__ import annotations

import json
import re
import subprocess
import sys
from typing import Any, Optional


def version_from_runtime(runtime: str) -> tuple[int, ...]:
    match = re.search(r"iOS[- ](\d+(?:[-.]\d+)*)$", runtime)
    if not match:
        return ()
    return tuple(int(part) for part in re.split(r"[-.]", match.group(1)))


def parse_version(text: str) -> tuple[int, ...]:
    return tuple(int(part) for part in text.strip().split("."))


def choose(devices: dict[str, list[dict[str, Any]]], sdk: tuple[int, ...]) -> Optional[tuple[tuple[int, ...], str, str]]:
    """The (runtime version, name, UDID) to test on, or None."""
    candidates = []
    for runtime, entries in devices.items():
        version = version_from_runtime(runtime)
        if not version or version > sdk:
            continue
        for device in entries:
            name = str(device.get("name", ""))
            udid = str(device.get("udid", ""))
            if name.startswith("iPhone") and udid and device.get("isAvailable", True):
                candidates.append((version, name, udid))
    conventional = [candidate for candidate in candidates if "Duo" not in candidate[1]]
    pool = conventional or candidates
    if not pool:
        return None
    # Prefer the newest runtime, then a deterministic device name.
    return max(pool, key=lambda item: (item[0], item[1]))


def main() -> int:
    try:
        sdk = parse_version(subprocess.run(
            ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"],
            check=True, capture_output=True, text=True,
        ).stdout)
        result = subprocess.run(
            ["xcrun", "simctl", "list", "devices", "available", "-j"],
            check=True,
            capture_output=True,
            text=True,
        )
        payload: dict[str, Any] = json.loads(result.stdout)
    except (subprocess.CalledProcessError, json.JSONDecodeError, ValueError) as exc:
        print(f"Could not read available simulators: {exc}", file=sys.stderr)
        return 1

    chosen = choose(payload.get("devices", {}), sdk)
    if chosen is None:
        print(f"No available iPhone simulator runs on the iOS {'.'.join(map(str, sdk))} SDK.", file=sys.stderr)
        return 1
    version, name, udid = chosen
    print(f"Selected {name} on iOS {'.'.join(map(str, version))}", file=sys.stderr)
    print(udid)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
