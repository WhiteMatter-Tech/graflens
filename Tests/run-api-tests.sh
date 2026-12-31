#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
python3 Tests/fixture_server.py > "$work/server.log" 2>&1 &
fixture=$!
cleanup() {
    kill "$fixture" 2>/dev/null || true
    wait "$fixture" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
swiftc -D DEBUG -module-cache-path "$work/cache" GrafLens/Models/GrafanaModels.swift \
    GrafLens/Models/Native*.swift GrafLens/Services/ServerTrust.swift GrafLens/Services/GrafanaAPIClient.swift \
    Tests/APIIntegrationTests.swift -o "$work/api-tests"
kill -0 "$fixture" || { cat "$work/server.log"; exit 1; }
"$work/api-tests"
