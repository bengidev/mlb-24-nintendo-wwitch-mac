#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BASE=""
UPDATE=""
DLC=""
KEYS=""
DATA=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --game=*|--base=*) BASE="${1#*=}"; shift ;;
    --game|--base) BASE="${2:-}"; shift 2 ;;
    --update=*) UPDATE="${1#*=}"; shift ;;
    --update) UPDATE="${2:-}"; shift 2 ;;
    --dlc=*) DLC="${1#*=}"; shift ;;
    --dlc) DLC="${2:-}"; shift 2 ;;
    --keys=*) KEYS="${1#*=}"; shift ;;
    --keys) KEYS="${2:-}"; shift 2 ;;
    --data=*) DATA="${1#*=}"; shift ;;
    --data) DATA="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done

if [ -z "$BASE" ] || [ ! -f "$BASE" ]; then
  echo "wrong-input game Please select your MLB The Show 24 base NSP file."
  exit 1
fi
if [ -z "$UPDATE" ] || [ ! -f "$UPDATE" ]; then
  echo "wrong-input update Please select your MLB The Show 24 update 1.0.21 (v1310720) NSP file."
  exit 1
fi
if [ -z "$KEYS" ] || [ ! -f "$KEYS" ]; then
  echo "wrong-input keys Please select your Nintendo Switch prod.keys file."
  exit 1
fi
if [ -n "$DLC" ] && [ ! -f "$DLC" ]; then
  echo "wrong-input dlc Selected DLC NSP file was not found."
  exit 1
fi
if [ -z "$DATA" ]; then
  echo "Missing --data directory argument."
  exit 1
fi

mkdir -p "$DATA" "$DATA/save" "$DATA/temp"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/mlb24_stage.XXXXXX")"
cleanup() { rm -rf "$STAGE"; }
trap cleanup EXIT

ln -s "$BASE" "$STAGE/$(basename "$BASE")"
if [ "$(basename "$UPDATE")" != "$(basename "$BASE")" ]; then
  ln -s "$UPDATE" "$STAGE/$(basename "$UPDATE")"
else
  ln -s "$UPDATE" "$STAGE/update.nsp"
fi
if [ -n "$DLC" ]; then
  ln -s "$DLC" "$STAGE/dlc_$(basename "$DLC")"
fi

echo "progress 0.1 Building MLB The Show 24 for Apple Silicon..."
cd "$REPO_ROOT"
python3 "$REPO_ROOT/scripts/build_ipa_from_nsp.py" "$STAGE" \
  -k "$KEYS" \
  --platform mac-app \
  --show-fps \
  --progress lines \
  --no-keep-extracted \
  --allow-other-metal \
  -o "$DATA/MLB® The Show™ 24.app"

echo "progress 1.0 Ready"
