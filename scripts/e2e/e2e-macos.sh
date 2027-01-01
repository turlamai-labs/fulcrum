#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
output="$repo/.rivet/acceptance/macos"
app="${1:-$repo/dist/fulcrum.app/Contents/MacOS/fulcrum}"
mode="${2:---full}"
driver="$output/macos-ax"
home="${FULCRUM_TEST_PROFILE:-$output/run-$$}/home"
data="${FULCRUM_TEST_PROFILE:-$output/run-$$}/data"
mkdir -p "$output" "$home/Downloads" "$data"
for i in {000..320}; do printf 'sample\n' > "$home/Downloads/fcnavprobe-$i.txt"; done
printf '%s\n' fixture > "$home/Downloads/fulcrumcatalogprobe 雷达.txt"
[[ -x "$app" ]]
rm -f "$data/v3-hit"
swiftc "$repo/scripts/e2e/macos-ax.swift" -o "$driver" -framework AppKit -framework ApplicationServices
HOME="$home" FULCRUM_V3_EVIDENCE=1 FULCRUM_DATA_DIR="$data" FULCRUM_INSTANCE_ID="site.jrtx.fulcrum.acceptance.$$" FULCRUM_ACCEPTANCE=1 "$app" >"$output/application.log" 2>&1 &
app_pid=$!
stop_bounded() { local pid="$1"; kill -TERM "$pid" 2>/dev/null || true; for _ in $(seq 1 200); do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.05; done; kill -KILL "$pid" 2>/dev/null || true; return 1; }
cleanup() { local status=$?; trap - EXIT; if kill -0 "$app_pid" 2>/dev/null; then stop_bounded "$app_pid" || true; wait "$app_pid" 2>/dev/null || true; fi; exit "$status"; }
trap cleanup EXIT
FULCRUM_NAV_DATA="$data" FULCRUM_NAV_SCRIPT="$repo/scripts/e2e/navigation.py" "$driver" --pid "$app_pid" --output "$output" --downloads "$home/Downloads" "$mode"
if [[ "$mode" != --baseline ]]; then
  [[ "$(cat "$data/v3-hit")" == V3 ]]
  sed 's/^/file-nav /' "$data/navigation.tsv"
  echo "e2e: SwiftUI query returned a resident V3 candidate"
fi
for _ in $(seq 1 200); do kill -0 "$app_pid" 2>/dev/null || break; sleep 0.05; done
if kill -0 "$app_pid" 2>/dev/null; then echo "Fulcrum did not exit after native termination" >&2; exit 1; fi
wait "$app_pid"
trap - EXIT
