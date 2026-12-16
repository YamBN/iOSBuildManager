<div align="center">

<img src="docs/brand/buildlume-icon.png" width="128" alt="Buildlume logo">

# Buildlume

### From code to app.

**A local TestFlight alternative for testing your own iOS apps.**<br>
I built Buildlume because I wanted to send an app I develop myself from my Mac to an iPhone I already own, without paying for a developer membership just to test it.

Build an IPA and save it to iCloud Drive for SideStore or AltStore, or install a properly signed build on a connected iPhone. Apple’s signing and Personal Team limits still apply.

**A free, open-source macOS workspace for iOS and Mac development.**<br>
Discover and manage Xcode projects and Swift packages. Inspect signing teams, identities and provisioning profiles. Set the app’s display name, choose supported icon appearances, and override the version or build number.<br>
Use Git from the app, manage GitHub repositories and releases, and export IPA, DMG or ZIP to local folders, iCloud Drive, external drives or mounted network shares.<br>
Run builds in the app, on a schedule, or through the same CLI from Claude Code, Codex, or any coding agent that can run shell commands on your Mac.

[![Download](https://img.shields.io/github/v/release/YamBN/Buildlume?style=flat-square&label=Download%20for%20macOS&color=1762bb)](https://github.com/YamBN/Buildlume/releases/latest)
[![License](https://img.shields.io/github/license/YamBN/Buildlume?style=flat-square&color=64748b)](LICENSE)
[![CI](https://github.com/YamBN/Buildlume/actions/workflows/ci.yml/badge.svg)](https://github.com/YamBN/Buildlume/actions/workflows/ci.yml)

[Website](https://yambn.github.io/Buildlume/) · [Download](https://github.com/YamBN/Buildlume/releases/latest) · [Quick start](#quick-start) · [CLI guide](docs/automation-queue.md) · [Changelog](CHANGELOG.md)

macOS 13+ · Full Xcode required · Free and open source

</div>

![Buildlume Dashboard showing a successful TrailNotes sample build and recent builds](docs/screenshots/dashboard.png)

## One workspace, from source to release

| Build & package | Customize | Distribute | Manage & automate |
| --- | --- | --- | --- |
| Xcode projects and Swift packages; IPA, DMG and ZIP exports | Set your built app’s icon and display name; re-sign where supported | Local folders, iCloud Drive or accessible mounted network shares; connected iPhone installation | GitHub commits, pushes, repository publishing, Actions and releases; scheduled builds and CLI automation |

Choose any writable output folder on your Mac, including external drives and mounted file-server shares. iCloud is optional. Remote services that are not mounted as folders require a separate transfer workflow.

## From Xcode to your iPhone — without TestFlight

1. **Build on your Mac:** choose your Xcode project and scheme in Buildlume.
2. **Sync to iCloud Drive:** select an iCloud Drive output folder. Buildlume packages the app as an IPA and saves it there automatically.
3. **Install on your iPhone:** once iCloud sync completes, open the IPA from Files and import it into a configured SideStore or AltStore installation workflow.
4. **Repeat:** build again whenever your code changes, or schedule rebuilds. Open the updated IPA on your phone to install the new version.

No TestFlight upload or beta review is required for this personal testing workflow. Buildlume is not a hosted beta distribution service and does not replace TestFlight's external tester management. Apple signing, device and account restrictions still apply; iCloud sync alone does not install or refresh an app.

## Why Buildlume?

When you develop apps for your own iPhone, building the project is only part of the job. You also need to manage signing, create an IPA, find the latest build and repeat the process as development continues.

Buildlume brings these steps together:

- **Build:** select an Xcode project and scheme, and follow the live build.
- **Package:** export an IPA for iOS, or a DMG or ZIP for a Mac app.
- **Deploy:** install an appropriately signed build on a connected device, or save an IPA to a folder accessible to your sideloading workflow.
- **Repeat:** queue builds from the GUI, CLI or a schedule.

Using an Apple Personal Team? Provisioning profiles expire after seven days. Scheduled rebuilds and installation can help you manage that cycle; they do not remove Apple's signing restrictions. SideStore, AltStore and Sideloadly remain separate tools.

## Quick start

1. [Download the latest release](https://github.com/YamBN/Buildlume/releases/latest), or [build from source](#build-it-yourself).
2. Install full Xcode and open the app.
3. In Settings → General, choose a project or workspace, then choose its scheme.
4. Select the build destination and output directory, then select **Create Build**.
5. Open the artifact in your build history or output folder. Installation depends on the target and signing configuration.

For target-specific appearance settings, multiple delivery destinations and retry receipts, use **GitHub & Distribution**. Read the [workspace guide](docs/workspaces.md).

## Built for people and coding agents

Submit jobs through the bundled Python CLI instead of automating clicks. Manual, scheduled and CLI jobs share one durable queue with per-request output folders and status receipts. The build engine runs jobs sequentially.

An agent can submit a build, wait for the result and report the exact artifact path. Retrying a submission with its original request ID prevents duplicate work. A successful receipt indicates that the local artifact was created; it does not establish that iCloud finished syncing or that an iPhone accepted the installation.

[CLI reference](docs/automation-queue.md) · [Tutorial: Verify the output of an agent-triggered build](docs/local-build-receipts.md)

## Capabilities

- **Dashboard** — latest build, live build status, quick actions, recent builds
- **One-click builds** of a configured `.xcodeproj` / `.xcworkspace`, with scheme
  detection (`xcodebuild -list`) and live log streaming
- **IPA packaging** — `Payload/App.app` → zip, versioned names
  (`MyApp-1.2.3-45.ipa`) plus a `latest.ipa` reference within the relevant output
- **iCloud Drive output** (default `~/Library/Mobile Documents/…/iOS Builds`)
  so an IPA can be accessible from your phone once iCloud has synced
- **Profiles & Projects** — discover projects in locations you authorize, inspect
  Xcode signing settings by target and configuration, and preview and roll back
  automatic-signing team edits. View current and legacy provisioning profiles
  and import `.mobileprovision` or `.provisionprofile` files.
- **Certificates** — lists keychain signing identities with real expiry dates,
  imports `.p12` / `.cer`
- **Signing-expiry banner** — warns on the dashboard when a profile or
  certificate is about to expire, with a quick rebuild action
- **Install on device** — pushes the freshly built app to a connected iPhone
  via `devicectl`
- **Scheduled builds** — a LaunchAgent rebuilds every N days (default 6),
  re-installs on a connected device, and posts a macOS notification
- **Build notifications** — success/failure notifications for manual builds too
- **Code signing** — checks the signature reported by Xcode’s product. When
  Buildlume customizes a signed bundle, it re-signs with the original identity
  and verifies the result, including nested signatures, before packaging.
- **Xcode Run Script helper** — package automatically after every Xcode build,
  with no build loops
- **macOS apps and Swift packages too** — the platform is detected from the
  scheme; Mac builds export as a drag-to-Applications `.dmg` or a zipped `.app`,
  and a folder with a `Package.swift` builds with `swift build`
- **GitHub & Distribution** — select a project, scheme, application target,
  configuration and destination. Set the display name, icon source and
  version, then package once and deliver to selected destinations. Each
  destination has its own result. [Workspace guide](docs/workspaces.md)
- **GitHub built in** — browse and clone repositories, associate an origin,
  switch local branches, fetch, pull with fast-forward only, inspect changes,
  commit and push, view Actions runs, and manage releases.
  [GitHub integration](docs/github-integration.md)
- **Dark / Light / System** themes

## Requirements

- macOS 13 (Ventura) or newer
- Full **Xcode** installed (the app shells out to `xcodebuild`):

  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  ```

- iCloud Drive enabled (optional — any output folder works)

## Install

**Download a release** from the [Releases page](https://github.com/YamBN/Buildlume/releases):

- **`Buildlume-<version>.dmg`** — open the disk image and drag Buildlume into Applications.
- **`Buildlume-<version>.app.zip`** — extract the app.
- **`SHA256SUMS.txt`** — compare the archive you downloaded with the checksum for its filename. In the download folder, use `shasum -a 256 Buildlume-<version>.dmg` or the equivalent ZIP filename. If you download both archives, use `shasum -a 256 -c SHA256SUMS.txt`.

The current downloadable app is ad-hoc signed and Apple has not notarized it. macOS may prevent it from opening. You can build and run the project in Xcode using the steps below.

### Build it yourself

```bash
git clone https://github.com/YamBN/Buildlume.git
cd Buildlume
./scripts/make-dmg.sh          # → dist/Buildlume-<version>.dmg + .app.zip
```

Or open `Buildlume/Buildlume.xcodeproj` in Xcode and hit ⌘R.

## How the IPA is built

After a successful `xcodebuild` run the app:

1. Locates the built `.app` in its managed DerivedData
2. Verifies the code signature (`codesign -dvv`) and logs the authority
3. Creates `Payload/App.app` and zips it into a versioned `.ipa`
4. Updates the latest-artifact reference within the relevant build output

This matches the standard sideloading IPA structure. Unsigned builds still
package (SideStore/AltStore re-sign with your Apple ID), but you'll get a clear
warning that direct device installs won't work.

## Scheduled builds

**Settings → Advanced → Scheduled Builds** installs a LaunchAgent at
`~/Library/LaunchAgents/com.yambn.iOSBuildManager.scheduler.plist` that:

1. Rebuilds your project on your schedule (inside the 7-day signing window)
2. Repackages the app in its configured output directory (optionally iCloud Drive)
3. Re-installs onto your iPhone if it's connected
4. Posts a notification either way

Pick the cadence that suits you:

- **Every N days** — a rolling interval (default 6, matches free provisioning).
- **Daily** — at a fixed time.
- **Weekly** — choose the weekdays *and* the time of day.

The app keeps running in the menu bar after you close its window, so the
schedule and quick actions stay available in the background.

### Keep apps alive with no computer (iPhone side)

For the *device* half — re-signing already-installed apps on your iPhone
automatically, without a Mac — see
**[docs/iphone-auto-refresh.md](docs/iphone-auto-refresh.md)**: a Shortcuts
automation (SideStore VPN → Refresh All → VPN off) on a weekly schedule.

## Project structure

```
Buildlume/
├── Buildlume/               # Xcode project root
│   ├── Buildlume/           # App sources (App/Models/Services/Theme/Views)
│   ├── BuildlumeTests/      # Unit tests
│   └── Buildlume.xcodeproj  # GENERATED — see below
├── scripts/
│   ├── generate_pbxproj.py        # Generates the .xcodeproj + shared scheme
│   └── package-ipa.sh             # Standalone packaging helper
├── docs/                          # Screenshots
└── .github/workflows/             # CI (build + test) and release
```

⚠️ `project.pbxproj` is **generated** — never edit it by hand. See
[CONTRIBUTING.md](CONTRIBUTING.md).

## App data

Build data and queue state are stored under `~/Library/Application Support/iOSBuildManager/`:
`settings.json`, `projects.json`, `builds.json`, per-project `DerivedData/`,
and the packaging/scheduler helper scripts. The core build queue is local; optional iCloud output, GitHub integration and Xcode's own services can involve network activity.

## Contributing

PRs welcome — please read [CONTRIBUTING.md](CONTRIBUTING.md) first (the
generated-project workflow is unusual). Run the tests with:

```bash
cd Buildlume && xcodebuild -scheme Buildlume test
```

## License

[MIT](LICENSE)
