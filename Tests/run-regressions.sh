#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -module-cache-path "$TEST_DIR/module-cache" GrafLens/Models/DashboardLayout.swift GrafLens/Models/GrafanaModels.swift GrafLens/Models/Native*.swift GrafLens/Models/FleetPower.swift GrafLens/Models/Bandwidth.swift GrafLens/Services/ServerTrust.swift GrafLens/Services/GrafanaAPIClient.swift Tests/RegressionTests.swift -o "$TEST_DIR/regressions"
"$TEST_DIR/regressions"
swiftc -module-cache-path "$TEST_DIR/module-cache" GrafLens/Models/GrafanaModels.swift GrafLens/Models/Native*.swift GrafLens/Models/FleetPower.swift GrafLens/Models/Bandwidth.swift GrafLens/Services/ServerTrust.swift GrafLens/Services/GrafanaAPIClient.swift Tests/WidgetFreshnessTests.swift -o "$TEST_DIR/widget-freshness"
"$TEST_DIR/widget-freshness"
swiftc -module-cache-path "$TEST_DIR/module-cache" GrafLens/Models/GrafanaModels.swift GrafLens/Models/Native*.swift Tests/ChartPreviewTests.swift -o "$TEST_DIR/chart-preview"
"$TEST_DIR/chart-preview"
for suite in Markdown Timeline Table Matrix StatCoverage SeriesCoverage Events; do
    swiftc -module-cache-path "$TEST_DIR/module-cache" GrafLens/Models/GrafanaModels.swift \
        GrafLens/Models/Native*.swift "Tests/${suite}Tests.swift" -o "$TEST_DIR/$suite"
    "$TEST_DIR/$suite"
done
