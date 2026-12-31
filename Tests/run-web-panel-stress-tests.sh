#!/bin/sh
# Build the Debug simulator app first. Exercises 76 viewport-sensitive embeds.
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
python3 Tests/web_panel_stress_fixture.py > "$TEST_DIR/fixture.log" 2>&1 &
FIXTURE_PID=$!
xcrun simctl terminate "$SIMULATOR_ID" "$bundle" >/dev/null 2>&1 || true
xcrun simctl install "$SIMULATOR_ID" "$APP_PATH"
kill -0 "$FIXTURE_PID" || { cat "$TEST_DIR/fixture.log"; exit 1; }
# Exercise the default refresh setting on the disposable simulator.
xcrun simctl launch "$SIMULATOR_ID" "$bundle" --fixture-server http://127.0.0.1:18767 \
    --fixture-dashboard --fixture-scroll -nativePanelsOnly NO --check-dashboard-load
python3 - <<'PY'
import json, time
from urllib.request import urlopen

def read(path):
    with urlopen('http://127.0.0.1:18767/' + path, timeout=5) as response:
        return json.load(response)
def wait_for(panel, attempts):
    for _ in range(attempts):
        if any(r['painted'] for r in read('measurements').get(panel, [])):
            return
        time.sleep(0.25)
    raise AssertionError(f'Panel {panel} did not paint: {read("page-counts")}')

wait_for('1', 18)
initial = read('page-counts')
assert '76' not in initial and len(initial) < 15, f'Expected lazy startup: {initial}'
wait_for('76', 32)
# The debug fixture returns to the first row after five more seconds.
time.sleep(6)
settled = read('page-counts')
assert len(settled) < 30 and '38' not in settled, f'Unexpected intermediate pages: {settled}'
measurements = read('measurements')
assert all(all(r['width'] > 0 and r['height'] > 0 and r['painted'] for r in reports) for reports in measurements.values()), 'An embed started without a usable viewport'
assert all(all(r['innerWidth'] > 0 and r['innerHeight'] > 0 for r in reports) for reports in measurements.values()), 'An embed has an empty browser viewport'
assert all(n == 1 for n in settled.values()), f'Unexpected duplicate navigations: {settled}'
# Wait beyond the readiness timeout to catch unnecessary recovery.
time.sleep(32)
assert read('page-counts') == settled, 'A rendered panel unnecessarily retried'
print(f'PASS: Lazy startup requested {len(initial)} of 76 pages before the scroll.')
print('PASS: The final panel painted and every visited viewport had positive dimensions.')
print('PASS: No duplicate requests after returning or waiting beyond the readiness timeout.')
PY

report="$(xcrun simctl get_app_container "$SIMULATOR_ID" "$bundle" data)/tmp/dashboard-status.txt"
grep -q '^6s total=76 .*peak=2 .*last=true' "$report"
grep -q '^12s total=76 .*errors=0 retries=0 .*first=true last=false' "$report"
echo 'PASS: Debug viewport confirmed both scroll destinations and at most two active loads.'
