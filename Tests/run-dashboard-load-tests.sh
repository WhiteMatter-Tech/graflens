#!/bin/sh
# Verify the actual app loads fixture panels progressively and reuses them on return.
# Build the Debug simulator app first; optionally set APP_PATH and SIMULATOR_ID.
set -eu
cd "$(dirname "$0")/.."
APP_PATH=${APP_PATH:-build/V2Derived/Build/Products/Debug-iphonesimulator/GrafLens.app}
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist")
SIMULATOR_ID=${SIMULATOR_ID:-$(xcrun simctl list devices booted -j | python3 -c 'import json,sys; print(next(d["udid"] for ds in json.load(sys.stdin)["devices"].values() for d in ds if d["state"] == "Booted"))')}
TEST_DIR=$(mktemp -d)
FIXTURE_PID=""
cleanup() {
    if [ -n "$FIXTURE_PID" ]; then
        kill "$FIXTURE_PID" 2>/dev/null || true
        wait "$FIXTURE_PID" 2>/dev/null || true
    fi
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT
python3 Tests/panel_cache_fixture.py > "$TEST_DIR/fixture.log" 2>&1 &
FIXTURE_PID=$!
xcrun simctl terminate "$SIMULATOR_ID" "$bundle" >/dev/null 2>&1 || true
xcrun simctl install "$SIMULATOR_ID" "$APP_PATH"
kill -0 "$FIXTURE_PID" || { cat "$TEST_DIR/fixture.log"; exit 1; }
data=$(xcrun simctl get_app_container "$SIMULATOR_ID" "$bundle" data)
report="$data/tmp/dashboard-status.txt"
touch "$TEST_DIR/start"
# Use a launch-domain override so this exercise leaves saved intervals alone.
xcrun simctl launch "$SIMULATOR_ID" "$bundle" --fixture-server http://127.0.0.1:18765 \
    --fixture-dashboard --fixture-scroll -nativePanelsOnly NO --check-dashboard-load \
    -dashboardRefresh.00000000-0000-0000-0000-000000000002.preview 30
python3 - <<'PY'
import json, sys, time
from urllib.request import urlopen
sys.path.insert(0, 'Tests')
from fixture_server import PANELS
native = sum(p['type'] in ('timeseries', 'stat', 'gauge') for p in PANELS)
web = sum(p['type'] not in ('timeseries', 'stat', 'gauge', 'row') for p in PANELS)
def counts():
    with urlopen('http://127.0.0.1:18765/cache-counts', timeout=5) as response:
        return json.load(response)
for _ in range(16):
    initial = counts()
    if initial['queries'] > 0:
        break
    time.sleep(0.25)
assert 0 < initial['queries'] <= native and initial['pages'] == 0, f'Unexpected startup: {initial}'
for _ in range(60):
    actual = counts()
    if actual['queries'] >= native and actual['pages'] >= web and actual['activeQueries'] == 0:
        break
    time.sleep(0.5)
assert actual['queries'] == native, f'Expected {native} native panels after scrolling: {actual}'
assert actual['pages'] == web, f'Expected {web} embedded panels after scrolling: {actual}'
assert actual['peakQueries'] > 1, f'Expected concurrent native requests: {actual}'
time.sleep(6)
assert counts() == actual, f'Panels unexpectedly reloaded: {actual} -> {counts()}'
print(f'PASS: All {native} native panels and {web} embedded panel loaded across the scroll.')
print(f'PASS: Native requests overlapped ({actual["peakQueries"]} active at once).')
print('PASS: No duplicate requests after the dashboard settled.')
PY

for attempt in $(seq 1 36); do
    if [ "$report" -nt "$TEST_DIR/start" ] && grep -q '^35s ' "$report"; then
        awk '
            /^12s / { split($4, a, "="); initial = a[2] }
            /^25s / { split($4, a, "="); settled = a[2] }
            /^35s / { split($4, a, "="); refreshed = a[2] }
            END { exit !(initial > 0 && settled == initial && refreshed > settled) }
        ' "$report" || { cat "$report"; exit 1; }
        grep -q '^35s .*errors=0 retries=0' "$report"
        python3 - <<'PY'
import json
from urllib.request import urlopen
with urlopen('http://127.0.0.1:18765/cache-counts', timeout=5) as response:
    counts = json.load(response)
assert counts['pages'] == 1, f'Timer reloaded the web panel: {counts}'
PY
        echo 'PASS: Visible native panels refreshed at the selected interval while the web panel stayed loaded.'
        exit 0
    fi
    sleep 1
done
echo 'No fresh dashboard timer report'
exit 1
