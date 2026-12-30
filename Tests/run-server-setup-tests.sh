#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")/.."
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
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=graflens-fixture" \
    -keyout "$TEST_DIR/key.pem" -out "$TEST_DIR/cert.pem" 2>/dev/null
FINGERPRINT=$(openssl x509 -in "$TEST_DIR/cert.pem" -noout -fingerprint -sha256 | cut -d= -f2)
python3 Tests/server_setup_fixture.py "$TEST_DIR/cert.pem" "$TEST_DIR/key.pem" > "$TEST_DIR/fixture.log" 2>&1 &
FIXTURE_PID=$!
swiftc GrafLens/Models/GrafanaModels.swift GrafLens/Models/Native*.swift \
    GrafLens/Services/ServerTrust.swift GrafLens/Services/GrafanaAPIClient.swift \
    Tests/ServerSetupIntegrationTests.swift -o "$TEST_DIR/server-setup"
kill -0 "$FIXTURE_PID" || { cat "$TEST_DIR/fixture.log"; exit 1; }
"$TEST_DIR/server-setup" "$FINGERPRINT"
