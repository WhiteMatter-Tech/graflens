#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -module-cache-path "$TEST_DIR/module-cache" \
    GrafLens/Models/GrafanaModels.swift GrafLens/Models/Native*.swift \
    GrafLens/Services/KeychainManager.swift GrafLens/Services/SharedDataManager.swift \
    Tests/ConnectionMigrationTests.swift -o "$TEST_DIR/migration"
"$TEST_DIR/migration"
