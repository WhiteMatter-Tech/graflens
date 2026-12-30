<p align="center">
  <img src=".github/logo.png" alt="GrafLens" width="150" height="150">
</p>

<h1 align="center">GrafLens 2.1</h1>

<p align="center">
  A native iOS, iPadOS, and macOS app for viewing Grafana dashboards.<br>
  Browse Grafana dashboards by folder, view panels natively, and sign in with OIDC/OAuth for embedded panels.
</p>

## Try the Beta

Test the latest GrafLens builds via TestFlight:

**[Join the beta on TestFlight →](https://testflight.apple.com/join/ZnHaWNhT)**

## Features

- **Multi-server support** - Connect to Grafana using a service account token or anonymous access
- **Subpaths and organizations** - Paste a dashboard URL or a server address such as `https://example.org/grafana`. GrafLens discovers the base path and resolves the service account's organization.
- **Self-signed certificates** - Review the certificate and verify its SHA-256 fingerprint before accepting it for a connection.
- **Dashboard browser** - Browse all dashboards organized by folder with search
- **Native panels** - Time series, stats, gauges, timelines, tables, bar charts, Markdown and logs for supported configurations
- **Native panels only** - Prevent embedded browser views on dashboards and in expanded panels
- **Adaptive dashboards** - Refined chart cards, compact metric tiles, and layouts for iPhone, iPad, and Mac
- **iPhone Duo layouts** - Adaptive tabs/sidebar preserve navigation across size changes; book-pose panel rows leave room for the hinge
- **Reliable refresh** - Time-range and appearance updates, manual refresh, and optional foreground auto-refresh
- **Panel viewer** - View complex panels through embedded Grafana views with loading, retry, and browser sign-in support
- **Chart inspection** - Crosshair selection, accessible reading controls, series toggles, and built-in annotations
- **Safe dashboard edits** - Preserve graph configuration and version checks when editing metadata
- **OIDC/OAuth login** - Sign in via Authentik, Okta, or any OIDC provider for panel rendering
- **Template variables** - Pick custom, interval, and textbox variable values from a bar above the dashboard
- **Synthetic Monitoring** - Browse Grafana Synthetic Monitoring checks with live status, uptime, and latency
- **Time range picker** - Switch between 5m, 1h, 6h, 24h, 7d, 30d ranges
- **Data sources view** - See all configured data sources at a glance
- **Full-screen panels** - Tap any panel to expand it
- **Connection persistence** - Saved connections for quick reconnect
- **Universal app** - Runs on iPhone, iPad, and Mac (Catalyst)

See [the 2.1 release notes](V2_RELEASE_NOTES.md) for supported native configurations, upgrade notes, and validation.

## Requirements

- iOS 17.0+ / iPadOS 17.0+ / macOS 14.0+ (Catalyst)
- Xcode 27.1+ (iOS 27.1 SDK for Duo reserved-region support)
- A Grafana instance with a service account token or anonymous access. Use HTTPS whenever possible. An explicit HTTP address is supported, but HTTP sends credentials and readings without encryption.

## Getting Started

1. Clone the repo
   ```bash
   git clone https://github.com/whitematter-tech/graflens.git
   ```
2. Open `GrafLens.xcodeproj` in Xcode
3. Select your development team under Signing & Capabilities and configure the shared groups described below
4. Build and run

### Creating a Service Account Token

1. Go to your Grafana instance
2. Navigate to **Administration > Service Accounts**
3. Create a new Service Account with **Viewer** role
4. Generate a token and use it in the app

### Viewing dashboards without WebViews

GrafLens checks each panel's settings and data before drawing it natively.
By default, panels it cannot reproduce use Grafana's embedded view.
To prevent that fallback, turn on **Settings → Panel Rendering → Native panels only**.
Unsupported panels show an explanation. You can refresh the panel or choose
**Open in browser** from its menu. See [supported configurations and tests](NATIVE_PANELS.md).

### Browser sign-in

When an embedded panel needs a session, tap **Sign in** and use a Grafana
account with access to the same organization as the service account.
You can also open **Dashboard actions → Sign in to Grafana**. Each saved
connection has a separate browser session. The app verifies the login with
Grafana before retrying blocked panels. Native panels use the API connection.

## Project Structure

```
GrafLens/
├── GrafLensApp.swift              # App entry point
├── GrafLensShortcuts.swift        # App Intents / Shortcuts
├── Info.plist
├── PrivacyInfo.xcprivacy          # App Store privacy manifest
├── GrafLensProducts.storekit      # StoreKit config for tip jar testing
├── Assets.xcassets/
├── Models/
│   └── GrafanaModels.swift        # API response models + ServerConnection
├── Services/
│   ├── GrafanaAPIClient.swift     # Async/await Grafana REST API client
│   ├── ConnectionManager.swift    # Server connection state & persistence
│   ├── ServerTrust.swift          # Per-connection certificate acceptance
│   ├── KeychainManager.swift      # API token storage in Keychain
│   ├── WebAuthManager.swift       # Per-connection browser sign-in
│   ├── PanelSessionCache.swift    # Native results and bounded browser fallback
│   ├── StoreManager.swift         # StoreKit 2 tip jar
│   ├── AppearanceManager.swift    # Light/dark/system theme
│   ├── FavoritesManager.swift     # Pinned dashboards
│   ├── HapticManager.swift        # Haptic feedback
│   ├── PanelCacheManager.swift    # Panel image cache
│   ├── SharedDataManager.swift    # App Group bridge to widget
│   └── SpotlightManager.swift     # Spotlight indexing for dashboards
├── ViewModels/
│   ├── DashboardListViewModel.swift
│   ├── DashboardDetailViewModel.swift
│   └── AlertsViewModel.swift
└── Views/
    ├── RootView.swift
    ├── CertificateTrustView.swift # Review and accept a server certificate
    ├── ConnectView.swift          # Server connection screen
    ├── ServerSwitcherView.swift   # Switch between saved servers
    ├── MainTabView.swift          # Tab bar navigation
    ├── DashboardListView.swift    # Dashboard list grouped by folder
    ├── DashboardDetailView.swift  # Dashboard with panel cards
    ├── DashboardEditView.swift    # Edit dashboard metadata
    ├── PanelCardView.swift        # Native rendering and optional Grafana fallback
    ├── NativeCharts/              # Native SwiftUI Charts panels
    │   ├── NativeStatPanel.swift
    │   ├── NativeGaugePanel.swift
    │   ├── NativeTimeSeriesPanel.swift
    │   └── NativeBarChartPanel.swift
    ├── DataSourcesView.swift      # Data source list
    ├── AlertsView.swift           # Alert rules list
    ├── SilencesView.swift         # Alert silences list
    ├── CreateSilenceView.swift
    ├── CreateAnnotationView.swift
    ├── SnapshotsView.swift        # Dashboard snapshots
    ├── PlaylistsView.swift        # Dashboard playlists
    ├── FolderManagementView.swift
    ├── GrafanaLoginView.swift     # OIDC login web view
    ├── SettingsView.swift         # Settings, tip jar, GitHub link
    └── BannerAdView.swift         # Tip jar UI

GrafLensWidget/
├── GrafLensWidget.swift           # Home screen widget extension
└── Info.plist
```

### Signing and widget setup

Configure both targets with the same App Group (`group.tech.whitematter.graflens`)
for panel metadata and snapshots and the same Keychain Sharing group
(`$(AppIdentifierPrefix)tech.whitematter.graflens.shared`) for device-only API tokens.
Use identifiers registered to your team. If you change the App Group, also update
`SharedDataManager.appGroupID`. The [widget guide](NATIVE_PANELS.md#widgets)
describes the standard panel widget and two optional widgets for custom builds.

## Tests

See the [verification guide](NATIVE_PANELS.md#verification) for the standalone
Swift tests, localhost server setup suite and iOS simulator checks.

## Contributing

Contributions are welcome! Please open an issue or submit a pull request.

## Support

GrafLens is free and open source with no ads. If you find it useful, you can leave a tip via the in-app tip jar or [sponsor on GitHub](https://github.com/sponsors/whitematter-tech).

## License

[MIT](LICENSE)
