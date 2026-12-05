#!/usr/bin/env bash
set -euo pipefail

DATA=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --data=*) DATA="${1#*=}"; shift ;;
    --data) DATA="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done

if [ -z "$DATA" ]; then
  DATA="$(cd "$(dirname "$0")/.." && pwd)"
fi

mkdir -p "$DATA/save" "$DATA/temp"
export DM_ROOT="$DATA"
export DM_SAVE="$DATA/save"
export DM_TEMP="$DATA/temp"
export DM_LAUNCHER=0

exec "$DATA/MLB® The Show™ 24.app/Contents/MacOS/nxnative" --no-launcher
