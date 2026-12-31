# GrafLens 2.1 beta

## Interface and charts

- iPhone Duo preparation: iOS 18+ uses a single adaptive tab/sidebar container so changing size classes does not replace the browsing tree. Dashboard rows measure their current safe viewport; iOS 27.1 book-pose layouts query the active division region and its margins, place cards on either side of the hinge, and constrain wide panels and headings to the trailing region. Accessibility sizes retain one card per row. System navigation, sheets, and scroll containers handle their own adaptive presentation. Build with Xcode 27.1+; the deployment minimum remains iOS 17.

- Redesigned panel cards with restrained borders, clearer readings, wrapping titles, accessible action controls, and explicit expansion.
- Native Swift Charts for supported Prometheus time-series and stat panels, plus native gauges with configured bounds. Time-series charts offer stable series colors, solid/dashed lines, legend toggles, a crosshair, an accessible reading slider, and annotation details.
- Null samples break chart paths instead of becoming zeros or connecting across missing observations. Isolated readings remain visible.
- Built-in Grafana dashboard annotations appear as markers or time regions on supported native time-series charts.
- Adaptive rows use compact metric tiles and wider charts on iPad/Mac. Dashboard section headings and text panels are retained.
- Stat cards support value colors, gradient backgrounds and solid backgrounds. Text and sparklines adjust for contrast. Mapped values and missing samples keep their distinct labels.
- Supported native gauges use 130-point overview tiles with a value, thin bounded progress bar, and minimum/maximum labels; expanded views retain the dial. Unsupported gauge configurations keep Grafana rendering.
- Tables and logs use 180-point previews with explicit View all rows / View logs actions. Time-series previews retain a 200-point native plot, tighter spacing, and up to two legend entries, with access to all series, annotations, and the reading inspector in the expanded view. Maps, heatmaps, and complex panels keep larger rendering areas.
- Grafana panels retain their own title without a second title above it. Their web content can scroll; full-screen views have previous/next navigation and time-range controls.
- Dashboard search includes folders and tags, with a useful no-results state. Favorites have larger controls; favorites are excluded from recents. Alert views distinguish missing rules from no firing alerts and show the last successful check.

## Correctness and reliability

- The dashboard loads rows as they approach the viewport. The active dashboard or expanded panel controls refresh. Each connection saves its own interval per dashboard.
- Embedded pages receive the full card viewport, without a second safe-area inset. A dedicated host protects cached pages when card layouts change. Loading stays visible until the page contains visible content; an empty page or terminated web process gets at most one automatic recovery per request, followed by a retry action if needed. Scrolling does not reset the retry limit.
- Native results survive scrolling. Each viewer limits concurrent browser navigations to two and keeps up to four inactive pages. Memory pressure releases inactive pages. A retained page can preserve interactive state, while an evicted one reloads on return.
- API authentication errors distinguish HTTP 401/403 failures, browser sign-in pages, and unexpected HTML responses. They explain that either Grafana or a sign-in proxy can reject a request and that browser sessions do not currently authenticate native API requests. Connection help specifies Grafana service-account tokens; token-prefix and version-based warnings have been removed. Diagnostics do not display response bodies or redirect query values.
- Metadata edits retain the complete dashboard document, including graph settings, query fields, variables, transformations, and version information. Saves use version protection instead of forced overwrites.
- Panel requests respond to time range, appearance, authentication, and manual refresh changes. Auto-refresh defaults to Off. Optional 30-second, one-minute and five-minute timers refresh native readings while preserving active web panels. Closing a sheet no longer forces a reload.
- Obsolete loads cannot replace a more recent load. Switching servers recreates the browsing/navigation state. Favorites, recents, authentication indicators, and widget caches are scoped to the connection.
- Sharing captures the current panel on demand, displays preparation state, and rejects images from obsolete requests. Native panels export high-resolution images.
- The panel widget shows a native reading for stats and gauges, with the time it was measured. Charts keep their recent snapshot or Grafana-rendered image, and show the latest value when neither is available. Two additional widgets are available for custom builds.
- The iOS widget is excluded from Mac Catalyst embedding, fixing a pre-existing Mac packaging failure.

## Native rendering and upgrades

See [Native dashboard panels](NATIVE_PANELS.md) for supported configurations,
refresh behavior, widget options and reproducible test commands.

- Automatic mode retains Grafana for unsupported configurations and failed
  native requests. **Settings → Panel Rendering → Native panels only** disables
  embedded panel browsers, including on expanded cards.
- **Page loaded** means WebKit found visible page content. Native panels show
  when their query completed. Check the sample timestamps for data freshness.
- Grafana subpaths, accepted self-signed certificates and explicit HTTP
  addresses remain supported. Prefer HTTPS because HTTP exposes credentials.
- Existing service account tokens migrate from preferences to the shared
  device-only Keychain. Both targets require Keychain Sharing and App Groups.
  Saved 2.1 paths and certificate fingerprints are retained.
- **Rolling back** keeps the saved connection list readable. Earlier builds
  require you to re-enter service tokens because their preference field is
  now empty. Version 2.0 cannot use 2.1 subpaths or certificate exceptions.
- Browser sign-in and variable selections are scoped to a saved connection.
  An existing 2.1 browser session moves to its connection on the first launch.
  Signing in again later may ask for your identity provider's password, because
  its own session isn't copied. Variables need to be reselected once.
- Browser sign-in works without an API token for servers that let anonymous
  viewers list dashboards, and for embedded panels on every server. Panels
  drawn for anonymous viewers don't ask for a login. When a session belongs to
  another organization, Grafana switches it to the token's if the user is a member.
- Older unscoped widget identifiers require reselecting the dashboard and panel.

## Validation

The [test guide](NATIVE_PANELS.md#verification) covers model checks, credential
migration, HTTP fixtures, native-only rendering, refresh and browser recovery.
For manual compact layout checks, run `python3 Tests/compact_panel_fixture.py`
and launch a Debug simulator build with
`--fixture-server http://127.0.0.1:18766 --fixture-dashboard`.

Layout tests use synthetic viewports and hinge frames. Physical folding,
horizontal table poses, camera activation and transitions with menus or sheets
open still need device acceptance testing.
