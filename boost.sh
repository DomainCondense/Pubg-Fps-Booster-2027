#!/usr/bin/env bash
# boost.sh - PUBG FPS Booster system report for Linux.
#
# Reads profiles.json, measures the kernel settings that move PUBG's frame
# time under Proton, and prints a drift table. Report only: nothing is
# written to the system or to the game.
#
#   ./boost.sh
#   ./boost.sh --preset esports
#   ./boost.sh --json
#
# Exit codes: 0 = no drift, 1 = drift found, 2 = bad input.

set -u

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROFILES="$HERE/profiles.json"
PRESET=""
AS_JSON=0

while [ $# -gt 0 ]; do
  case "$1" in
    --preset)  PRESET="${2:-}"; shift 2 ;;
    --profiles) PROFILES="${2:-}"; shift 2 ;;
    --json)    AS_JSON=1; shift ;;
    -h|--help)
      sed -n '2,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      exit 2 ;;
  esac
done

if [ ! -f "$PROFILES" ]; then
  printf 'profiles.json not found: %s\n' "$PROFILES" >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  printf 'python3 is required to read profiles.json\n' >&2
  exit 2
fi

read_preset() {
  python3 - "$PROFILES" "$PRESET" <<'PY'
import json, sys

path, wanted = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)

presets = data.get("presets") or {}
if not presets:
    sys.exit("presets section missing or empty")

key = wanted or data.get("default_preset") or next(iter(presets))
if key not in presets:
    sys.exit(f"unknown preset {key!r}; available: {', '.join(presets)}")

p = presets[key]
print(f"{key}\t{p.get('priority','normal')}\t{1 if p.get('frame_pacing') else 0}\t{p.get('target_hz',60)}")
PY
}

line="$(read_preset)" || exit 2
IFS=$'\t' read -r PRESET_NAME WANT_PRIORITY WANT_PACING WANT_HZ <<< "$line"

row() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"; }

ROWS=""
DRIFT=0

# --- CPU governor -----------------------------------------------------------
GOV_FILE=""
for candidate in /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor; do
  [ -r "$candidate" ] && GOV_FILE="$candidate" && break
done

if [ -n "$GOV_FILE" ]; then
  GOV="$(cat "$GOV_FILE" 2>/dev/null || printf 'unknown')"
  if [ "$GOV" = "performance" ]; then
    ROWS+="$(row 'CPU governor' "$GOV" 'performance' 'ok')"$'\n'
  else
    ROWS+="$(row 'CPU governor' "$GOV" 'performance' 'change')"$'\n'
    DRIFT=$((DRIFT + 1))
  fi
else
  ROWS+="$(row 'CPU governor' 'unavailable' 'performance' 'n/a')"$'\n'
fi

# --- vm.swappiness ----------------------------------------------------------
if [ -r /proc/sys/vm/swappiness ]; then
  SWAP="$(cat /proc/sys/vm/swappiness 2>/dev/null || printf 'unknown')"
  if [ "$SWAP" -le 10 ] 2>/dev/null; then
    ROWS+="$(row 'vm.swappiness' "$SWAP" '<= 10' 'ok')"$'\n'
  else
    ROWS+="$(row 'vm.swappiness' "$SWAP" '<= 10' 'change')"$'\n'
    DRIFT=$((DRIFT + 1))
  fi
else
  ROWS+="$(row 'vm.swappiness' 'unavailable' '<= 10' 'n/a')"$'\n'
fi

# --- GameMode ---------------------------------------------------------------
if command -v gamemoderun >/dev/null 2>&1; then
  ROWS+="$(row 'GameMode' 'installed' 'installed' 'ok')"$'\n'
else
  ROWS+="$(row 'GameMode' 'missing' 'installed' 'manual')"$'\n'
fi

# --- compositor -------------------------------------------------------------
if pgrep -x picom >/dev/null 2>&1 || pgrep -x compton >/dev/null 2>&1; then
  ROWS+="$(row 'Compositor' 'running' 'off while gaming' 'manual')"$'\n'
else
  ROWS+="$(row 'Compositor' 'not running' 'off while gaming' 'ok')"$'\n'
fi

# --- game process -----------------------------------------------------------
if pgrep -f -i 'TslGame' >/dev/null 2>&1; then
  ROWS+="$(row 'PUBG running' 'yes' 'yes' 'manual')"$'\n'
else
  ROWS+="$(row 'PUBG running' 'no' 'yes' 'manual')"$'\n'
fi

ROWS+="$(row 'Priority preset' 'applied by booster' "$WANT_PRIORITY" 'manual')"$'\n'

if [ "$WANT_PACING" = "1" ]; then PACING='on'; else PACING='off'; fi
ROWS+="$(row 'Frame pacing' 'applied by booster' "$PACING" 'manual')"$'\n'
ROWS+="$(row 'Target refresh' 'match your monitor' "${WANT_HZ} Hz" 'manual')"$'\n'

if [ "$AS_JSON" = "1" ]; then
  printf '{\n  "preset": "%s",\n  "platform": "Linux",\n  "rows": [\n' "$PRESET_NAME"
  first=1
  while IFS=$'\t' read -r name current target status; do
    [ -z "$name" ] && continue
    if [ "$first" = "1" ]; then first=0; else printf ',\n'; fi
    printf '    {"name": "%s", "current": "%s", "target": "%s", "status": "%s"}' \
      "$name" "$current" "$target" "$status"
  done <<< "$ROWS"
  printf '\n  ]\n}\n'
  [ "$DRIFT" -eq 0 ] && exit 0 || exit 1
fi

printf 'preset: %s   platform: Linux\n' "$PRESET_NAME"
printf '%-16s %-20s %-18s %s\n' 'PARAMETER' 'CURRENT' 'TARGET' 'STATUS'
printf '%s\n' '--------------------------------------------------------------'
while IFS=$'\t' read -r name current target status; do
  [ -z "$name" ] && continue
  printf '%-16s %-20s %-18s %s\n' "$name" "$current" "$target" "$status"
done <<< "$ROWS"

if [ "$DRIFT" -eq 0 ]; then
  printf 'no drift: system settings match this preset\n'
  exit 0
fi
printf '%s setting(s) differ from preset %s\n' "$DRIFT" "$PRESET_NAME"
exit 1
