#!/usr/bin/env python3
"""boost.py - PUBG FPS Booster system report (Windows and Linux).

Reads profiles.json, measures the settings that actually move PUBG's frame
time, and prints a drift table. Report only: nothing is written to the
system or to the game.

    python boost.py
    python boost.py --preset esports
    python boost.py --json

Exit codes: 0 = no drift, 1 = drift found, 2 = bad input.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROFILES_PATH = HERE / "profiles.json"
SCHEMA = 1

OK, CHANGE, MANUAL, NA = "ok", "change", "manual", "n/a"
IS_WINDOWS = os.name == "nt"


# ---------------------------------------------------------------- profiles ---
def load_profiles(path: Path) -> dict:
    if not path.is_file():
        raise SystemExit(f"profiles.json not found: {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise SystemExit(f"profiles.json is not valid JSON: {exc}") from exc
    if data.get("schema") != SCHEMA:
        raise SystemExit(f"unsupported schema {data.get('schema')!r}, expected {SCHEMA}")
    if not isinstance(data.get("presets"), dict) or not data["presets"]:
        raise SystemExit("presets section missing or empty")
    return data


def pick_preset(data: dict, name: str | None) -> tuple[str, dict]:
    presets = data["presets"]
    key = name or data.get("default_preset") or next(iter(presets))
    if key not in presets:
        raise SystemExit(f"unknown preset {key!r}; available: {', '.join(presets)}")
    return key, presets[key]


# ------------------------------------------------------------------ probes ---
def read_reg(root: int, subkey: str, value: str):
    import winreg

    try:
        with winreg.OpenKey(root, subkey, 0, winreg.KEY_READ) as key:
            data, _kind = winreg.QueryValueEx(key, value)
    except FileNotFoundError:
        return None
    except OSError:
        return None
    return data


def win_probe() -> dict:
    import winreg

    hags = read_reg(
        winreg.HKEY_LOCAL_MACHINE,
        r"SYSTEM\CurrentControlSet\Control\GraphicsDrivers",
        "HwSchMode",
    )
    dvr = read_reg(winreg.HKEY_CURRENT_USER, r"System\GameConfigStore", "GameDVR_Enabled")
    gamebar = read_reg(
        winreg.HKEY_CURRENT_USER,
        r"Software\Microsoft\GameBar",
        "AutoGameModeEnabled",
    )
    return {
        "gpu_scheduling": None if hags is None else ("on" if int(hags) == 2 else "off"),
        "game_dvr": None if dvr is None else ("on" if int(dvr) else "off"),
        "game_mode": None if gamebar is None else ("on" if int(gamebar) else "off"),
    }


def linux_probe() -> dict:
    governor = None
    path = Path("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor")
    try:
        governor = path.read_text(encoding="utf-8").strip()
    except OSError:
        governor = None

    swappiness = None
    try:
        swappiness = int(Path("/proc/sys/vm/swappiness").read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        swappiness = None

    return {
        "cpu_governor": governor,
        "swappiness": swappiness,
        "gamemode": shutil.which("gamemoderun") is not None,
    }


def game_running(process: str) -> bool | None:
    if IS_WINDOWS:
        try:
            out = subprocess.run(
                ["tasklist", "/FI", f"IMAGENAME eq {process}", "/NH"],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            ).stdout
        except (OSError, subprocess.SubprocessError):
            return None
        return process.lower() in out.lower()
    try:
        out = subprocess.run(
            ["pgrep", "-f", "-i", process],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    return bool(out.strip())


# ------------------------------------------------------------------- table ---
def build_rows(preset: dict, profiles: dict, platform_name: str) -> list[dict]:
    rows: list[dict] = []

    if platform_name == "Windows":
        probe = win_probe()
        for name, key, target in (
            ("GameDVR", "game_dvr", "off"),
            ("Game Mode", "game_mode", "on"),
            ("GPU scheduling", "gpu_scheduling", "on"),
        ):
            value = probe.get(key)
            status = NA if value is None else (OK if value == target else CHANGE)
            rows.append({"name": name, "current": value or "unset", "target": target, "status": status})
    else:
        probe = linux_probe()
        gov = probe["cpu_governor"]
        rows.append(
            {
                "name": "CPU governor",
                "current": gov or "unavailable",
                "target": "performance",
                "status": NA if gov is None else (OK if gov == "performance" else CHANGE),
            }
        )
        swap = probe["swappiness"]
        rows.append(
            {
                "name": "vm.swappiness",
                "current": "unavailable" if swap is None else str(swap),
                "target": "<= 10",
                "status": NA if swap is None else (OK if swap <= 10 else CHANGE),
            }
        )
        rows.append(
            {
                "name": "GameMode",
                "current": "installed" if probe["gamemode"] else "missing",
                "target": "installed",
                "status": OK if probe["gamemode"] else MANUAL,
            }
        )

    running = game_running(profiles.get("process", "TslGame.exe"))
    rows.append(
        {
            "name": "PUBG running",
            "current": "unknown" if running is None else ("yes" if running else "no"),
            "target": "yes",
            "status": MANUAL,
        }
    )

    rows.append(
        {
            "name": "Priority preset",
            "current": "applied by booster",
            "target": str(preset.get("priority", "normal")),
            "status": MANUAL,
        }
    )
    rows.append(
        {
            "name": "Frame pacing",
            "current": "applied by booster",
            "target": "on" if preset.get("frame_pacing") else "off",
            "status": MANUAL,
        }
    )
    rows.append(
        {
            "name": "Target refresh",
            "current": "match your monitor",
            "target": f"{preset.get('target_hz', 60)} Hz",
            "status": MANUAL,
        }
    )
    return rows


def print_table(rows: list[dict], preset_name: str, platform_name: str) -> None:
    head = ("PARAMETER", "CURRENT", "TARGET", "STATUS")
    widths = [
        max(len(head[0]), *(len(r["name"]) for r in rows)),
        max(len(head[1]), *(len(r["current"]) for r in rows)),
        max(len(head[2]), *(len(r["target"]) for r in rows)),
        len(head[3]),
    ]

    def line(cells) -> str:
        return "  ".join(cell.ljust(width) for cell, width in zip(cells, widths))

    print(f"preset: {preset_name}   platform: {platform_name}")
    print(line(head))
    print("-" * (sum(widths) + 6))
    for row in rows:
        print(line((row["name"], row["current"], row["target"], row["status"])))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="PUBG FPS Booster system report.")
    parser.add_argument("--preset", help="preset key from profiles.json")
    parser.add_argument("--profiles", type=Path, default=PROFILES_PATH, help="path to profiles.json")
    parser.add_argument("--json", action="store_true", help="print the report as JSON")
    args = parser.parse_args(argv)

    data = load_profiles(args.profiles)
    preset_name, preset = pick_preset(data, args.preset)
    platform_name = platform.system() or "unknown"
    rows = build_rows(preset, data, platform_name)

    if args.json:
        print(
            json.dumps(
                {
                    "preset": preset_name,
                    "platform": platform_name,
                    "game": data.get("game"),
                    "rows": rows,
                },
                indent=2,
            )
        )
    else:
        print_table(rows, preset_name, platform_name)

    drift = [r for r in rows if r["status"] == CHANGE]
    if not drift:
        print("no drift: system settings match this preset")
        return 0
    print(f"{len(drift)} setting(s) differ from preset '{preset_name}'")
    return 1


if __name__ == "__main__":
    sys.exit(main())
