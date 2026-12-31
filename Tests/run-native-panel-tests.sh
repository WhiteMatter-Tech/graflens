#!/bin/sh
# Render synthetic dashboard data in a Debug iPhone simulator build.
set -eu
cd "$(dirname "$0")/.."
: "${SIMULATOR_ID:?Set SIMULATOR_ID to a booted iPhone simulator}"
APP_PATH=${APP_PATH:-build/V2Derived/Build/Products/Debug-iphonesimulator/GrafLens.app}
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist")
work=$(mktemp -d)
python3 Tests/fixture_server.py --native-panels > "$work/server.log" 2>&1 &
fixture=$!
cleanup() {
    kill "$fixture" 2>/dev/null || true
    wait "$fixture" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
xcrun simctl terminate "$SIMULATOR_ID" "$bundle" >/dev/null 2>&1 || true
xcrun simctl install "$SIMULATOR_ID" "$APP_PATH"
kill -0 "$fixture" || { cat "$work/server.log"; exit 1; }
data=$(xcrun simctl get_app_container "$SIMULATOR_ID" "$bundle" data)
report="$data/tmp/dashboard-status.txt"

check_dashboard() {
    uid=$1
    mode=$2
    expected=$3
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" >/dev/null 2>&1 || true
    touch "$work/start"
    xcrun simctl launch "$SIMULATOR_ID" "$bundle" --fixture-server http://127.0.0.1:18764 \
        --fixture-dashboard --fixture-scroll -nativePanelsOnly "$mode" --check-dashboard-load "$uid"
    for attempt in $(seq 1 25); do
        sleep 1
        if [ "$report" -nt "$work/start" ] && grep -q '^12s ' "$report"; then
            cat "$report"
            grep -q '^6s .*last=true' "$report"
            grep -q "$expected" "$report"
            return
        fi
    done
    cat "$work/server.log"
    echo "No fresh dashboard report for $uid. Check the Debug build and simulator."
    return 1
}

check_dashboard preview NO '^12s total=7 visited=7 loads=7 native=7 .*web=0 errors=0 retries=0 live=0 .*first=true .*nativeOnly=false unsupported=0 creations=0$'
echo 'PASS: Automatic mode rendered seven native panels, including background stats, with zero WebView creations.'
check_dashboard preview-native-only YES '^12s total=8 visited=8 loads=8 native=7 .*web=0 errors=1 retries=0 live=0 .*first=true .*nativeOnly=true unsupported=1 creations=0$'
echo 'PASS: Strict native mode rendered seven native panels and reported one unsupported panel with zero WebView creations.'
