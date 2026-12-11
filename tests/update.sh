#!/usr/bin/env bash
# Tests for scripts/update-chart.sh. Run: tests/update.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
val() { sed -n "s/^$2=//p" <<< "$1"; }
expect() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails+1)); fi; }
chart() { printf 'apiVersion: v2\nname: mprime\nversion: %s\nappVersion: "%s"\n' "$1" "$2" > "$T/Chart.yaml"; }
run() { CHART=$T/Chart.yaml IMAGE_TAGS=$1 "$HERE/../scripts/update-chart.sh" "${@:2}"; }

chart 0.2.0 31.07b02-1
out=$(run $'v31.06b01-1\nv31.07b02-1');            expect "already newest" "$(val "$out" changed)" false
out=$(run $'v31.07b02-1\nv31.07b02-2');            expect "new revision" "$(val "$out" app)/$(val "$out" version)" 31.07b02-2/0.2.1
expect "Chart.yaml rewritten" "$(grep -c 'appVersion: "31.07b02-2"' "$T/Chart.yaml")/$(grep -c '^version: 0.2.1' "$T/Chart.yaml")" 1/1
chart 0.2.9 31.07b02-1
out=$(run $'v31.07b02-1\nv31.08b01-1\nv31.07b10-1'); expect "newer mprime build, patch rolls over" "$(val "$out" app)/$(val "$out" version)" 31.08b01-1/0.2.10
chart 0.2.0 31.07b02-1
out=$(run $'v31.07b02-1\nv31.07b10-1' --check);    expect "build 10 beats build 2" "$(val "$out" app)" 31.07b10-1
expect "--check leaves the file alone" "$(grep -c '31.07b02-1' "$T/Chart.yaml")" 1
chart 0.2.0 31.07b02-3
out=$(run $'v31.07b02-1\nv31.07b02-2');            expect "never downgrades" "$(val "$out" changed)" false
chart 0.2.0 31.07b09-1
out=$(run $'v31.07b09-1\nv31.07-1');               expect "final release beats its betas" "$(val "$out" app)" 31.07-1
if IMAGE_TAGS=$'junk\nlatest' CHART=$T/Chart.yaml "$HERE/../scripts/update-chart.sh" >/dev/null 2>&1; then expect "no valid tags fails" ok fail; else expect "no valid tags fails" ok ok; fi
if [ $fails = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
