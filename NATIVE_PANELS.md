# Native dashboard panels

Open a dashboard and choose **Panel details** on a card to see which renderer
it used. In automatic mode, GrafLens tries the native renderer first. Use
**Use Grafana rendering** to compare a supported card with Grafana.

To keep embedded pages out of dashboards and expanded panels, enable
**Settings → Panel Rendering → Native panels only**. This also discards
offscreen browser sessions. An unsupported panel or a failed request shows
an error. **Refresh panel** retries it. **Open in browser** opens the
original panel outside the app.

<p>
  <img src="Screenshots/native-overview.png" width="300" alt="A gradient stat with a sparkline above a horizontal bar gauge and state timeline">
  <img src="Screenshots/native-details.png" width="300" alt="A stacked bar chart, Markdown link and solid status colors that distinguish offline from missing readings">
</p>

These iPhone simulator views use the synthetic dashboard in `Tests/fixture_server.py`.

## What renders natively

GrafLens checks both the saved panel configuration and the returned data.
The table lists supported combinations. A panel type alone cannot guarantee
that a particular query, transformation or display option will work.

| Panel | Supported examples |
| --- | --- |
| Stats and gauges | Prometheus instant and range queries, multiple labeled readings, gradient and solid stat backgrounds, value and range mappings, fixed limits and horizontal bar gauges with thresholds |
| Time series | Gaps and isolated samples, stepped lines, overrides, left and right axes, built-in annotations and series inspection. Expand to page through up to 1,024 series in groups of 16. |
| State timeline | Explicit state mappings with gaps based on the reported sample step, instant states and paged histories |
| Tables and bar charts | Instant vectors, label columns, field organization, sorting and grouped or stacked bars with a zero-filled `groupingToMatrix` transformation |
| Text | Markdown headings, paragraphs, inline formatting and relative links. Supported external HTTPS links require confirmation. Static HTML badges use their text and image description without executing HTML or fetching the image. |
| Logs and measurements | Recent Loki messages with labels, and a single filtered Grafana Live text column. Live opens a secure WebSocket for a snapshot on each refresh, then closes it. |

Supported Prometheus expressions can use whole regex selectors with simple
label values and selected time macros. Unresolved templates, custom annotation
queries, unsupported transforms and ambiguous frames need Grafana. A missing
sample stays distinct from a zero reading. Automatic mode can fall back to
Grafana when a response cannot be represented faithfully.

## Loading and refresh

Rows load as they approach the viewport. Each dashboard or expanded viewer
keeps native results and starts one browser navigation on a cold server.
Once Grafana has loaded, up to two pages can navigate concurrently.
It retains up to four inactive browser pages. Memory pressure releases those
pages, and returning to an evicted card recreates its browser state.

The initial range uses the dashboard's relative start when it matches the
time picker. Other starts use six hours. The window ends at the current time.
The dashboard action menu offers **Auto-refresh** intervals of 30 seconds,
one minute and five minutes, plus **Off**. The choice is saved per dashboard
and connection. **Off** is the default, including on dashboards opened from widgets.

The timer pauses in the background. An expanded viewer takes over while it
covers the dashboard. Closing a sheet or returning to the app resumes the timer
without forcing a refresh. A periodic tick keeps the previous native reading
visible while the next query runs and leaves healthy web panels in place.
Use **Refresh dashboard** or **Refresh panel** to reload a web panel.

## Connections and upgrades

Enter the server address or paste a dashboard link. GrafLens checks the
supplied path and its parents to find Grafana, then keeps the verified
prefix for the API, WebKit sign-in, embeds, Grafana Live and widgets.
Queries, fragments and embedded credentials are excluded from saved URLs.
Use HTTPS. Explicit HTTP addresses still work, but traffic is unencrypted.

If the system rejects a self-signed certificate, verify its SHA-256 fingerprint
through a trusted channel before accepting it. The exception applies only to
that certificate on the configured HTTPS host and port. Other hosts, including
external sign-in providers, use system trust.

On upgrade, the app moves saved service tokens to the device-only Keychain
shared with the widget. It replaces the old preferences after all required
writes succeed. Unlock the device and retry if Keychain is unavailable.
The 2.1 base path and accepted certificate fingerprint survive migration.
Older builds can still decode the connection list, but their token field is
empty. If you roll back, re-enter your tokens. A 2.0 build also lacks
subpath and certificate support.

Previous variable selections lacked a server identifier. Choose them again
on each connection to avoid applying one server's values to another.

Native queries use the API connection. Browser sessions have a separate
WebKit store for each saved connection. A service account connection resolves
its organization through `/api/org` when a panel needs a browser. On a
permission denial GrafLens tries `/api/user`. Use a browser account in the
same organization. If a proxy redirects to another host, choose **Sign in**
to continue in the separate login sheet. Clearing a browser session removes its local data. Removing the connection also deletes
the saved API token. Revoke tokens or end sessions in Grafana to invalidate
them on the server.

## Widgets

The panel widget tries a single native reading, then a matching recent
snapshot from the app, then Grafana's image renderer. Snapshots are scoped
to the connection, panel, range and theme and expire after 15 minutes.

Custom builds can also enable either of two monitoring widgets. Add the
corresponding flag to the widget extension's **Active Compilation Conditions**.
Set the listed build settings for both targets, for example in an ignored
`Local.xcconfig` passed to `xcodebuild -xcconfig`. These settings are
visible in the built app. Never put tokens or credentials in them.

| Widget and flag | Build settings | Grafana panel requirements |
| --- | --- | --- |
| Power · `GRAFLENS_ENABLE_POWER_WIDGET` | `FLEET_DASHBOARD` UID, `FLEET_STAT` and `FLEET_HISTORY` panel IDs | One instant stat and a matching time series, both in watts |
| Bandwidth · `GRAFLENS_ENABLE_BANDWIDTH_WIDGET` | `BANDWIDTH_DASHBOARD` UID, `BANDWIDTH_PANEL` ID, optional `BANDWIDTH_LABEL` | One time series in bits per second with two targets labeled `Receive` and `Transmit` |

Both use the active connection, show 24 hours of history and open their
configured dashboard when tapped. They request an update after five minutes.
WidgetKit controls delivery. A failed refresh or a reading older than ten
minutes shows **Cached**. Readings expire after 24 hours.

## Verification

Run the standalone Swift checks and local HTTP fixtures from the repository root.
The HTTP scripts and simulator harnesses use Python 3 for synthetic servers.

```sh
sh Tests/run-regressions.sh
sh Tests/run-connection-migration-tests.sh
sh Tests/run-server-setup-tests.sh
sh Tests/run-auth-error-tests.sh
sh Tests/run-api-tests.sh
```

Use a disposable, booted iPhone simulator. Set `SIMULATOR_ID` to its UDID.
Run the suites one at a time because they install apps and share fixture ports.

```sh
export SIMULATOR_ID="${SIMULATOR_ID:?Set SIMULATOR_ID to a booted iPhone simulator UDID}"
export APP_PATH="$PWD/build/V2Derived/Build/Products/Debug-iphonesimulator/GrafLens.app"
xcodebuild build -project GrafLens.xcodeproj -scheme GrafLens -configuration Debug \
  -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath build/V2Derived CODE_SIGNING_ALLOWED=NO
sh Tests/run-panel-cache-tests.sh
sh Tests/run-native-panel-tests.sh
sh Tests/run-dashboard-load-tests.sh
sh Tests/run-web-panel-stress-tests.sh
```

The native fixture scrolls through seven supported panels in automatic mode.
It then adds an unsupported map in native-only mode. Both cases require
zero cumulative panel WebView creations, including pages later evicted.
The mixed dashboard checks reuse and refresh. The 76-panel fixture checks
deferred loading, viewport sizes and navigation limits. The cache suite
exercises proxy sign-in, session isolation, cold starts, retries and memory pressure.

For a separate Debug audit of your own dashboards, launch with
`--check-dashboard-load UID --check-rows -nativePanelsOnly YES`. Save each fresh
`tmp/row-status.json` from the app container as `UID.json` in a new private
directory. Provide an inventory such as `[{"uid":"example","revision":4,"ids":[1,2]}]`
using the saved revision and all panel IDs except row headers. Run
`swift Tests/VerifyNativeAudit.swift inventory.json reports`. To audit
automatic mode, launch with `-nativePanelsOnly NO` and pass `--automatic`
after the report directory. Keep selected ranges and variables consistent.
The verifier checks coverage and WebView creation. Visual fidelity, real
identity providers and signed device access need separate checks.
