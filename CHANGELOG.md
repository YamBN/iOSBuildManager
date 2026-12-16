# Changelog

The source of truth for the app version is `Buildlume/Buildlume/Models/AppVersion.swift`.
`Info.plist` (`CFBundleShortVersionString`) and the Xcode build settings
(`MARKETING_VERSION`, `CURRENT_PROJECT_VERSION`) are kept in sync. The in-app
About / Settings screens show the latest 3 entries below.

## 1.10.0 — 2026-12-16

- Profiles & Projects keeps the project list beside the target signing inspector.
  Signing Teams opens the Xcode account workflow and refreshes local signing assets
  when Buildlume regains focus.
- GitHub & Distribution gives build setup, appearance, delivery, build receipts,
  and repository management separate pages under the same project selection.
- GitHub sign-out survives app relaunches and clears the selected repository,
  branch, and release controls. Late responses from an ended session are ignored.
- GitHub repository and release lists load additional pages on demand and keep
  their results when a page request fails.
- Choosing another image replaces the active icon edit and retains the original
  appearance for reset. Interrupted replacements can be recovered from the saved edit.
- Reset Variant restores the selected appearance while keeping later edits to
  other icon appearances and unrelated catalog metadata.
- Browse and path-based build requests reuse project registrations through
  filesystem aliases. The inventory matches Swift packages by their folder.
- Customized signed apps are checked against the original signing identifier,
  entitlements, and hardened runtime before packaging.
- iCloud delivery receipts keep checking after an upload error so they can
  report progress and completion if macOS retries.
- Builds can browse the queue, cancel queued or active requests, and resume
  waiting work after an interruption.
- Build Requests keeps earlier delivery receipts available. Builds and Logs
  can reopen the matching request and its retry results.
- Folder delivery retries recover an earlier copy when it matches the saved
  package checksum and the selected destination folder.
- Signing team changes use the selected target, configuration, and SDK.
  Buildlume preserves other SDK settings and validates the result through Xcode.
- Saved GitHub release attachments use the build’s recorded commit and package
  checksum. The release sheet displays the selected build’s commit even after
  the local branch advances.

- Replaced the Appearance and GitHub sections with GitHub & Distribution.
  Select the application target from resolved Xcode settings, set version
  overrides, and send one package to multiple independently tracked destinations.
  Appearance follows the selected build target, and each project keeps an
  independent draft as users switch projects or workflow tabs.
  Failed file deliveries and eligible GitHub releases can be retried from the
  existing package. A release retry checks the checksum and preserves remote assets.
  iCloud Drive supports a chosen folder and automatic or manual upload status
  checks alongside the local copy receipt. A temporarily unavailable check keeps
  the last known upload status. Connected-device delivery checks the embedded
  provisioning profile against the signed package and selected device. Failed
  installation attempts can retry the original verified IPA on the same device.
  Network-volume delivery handles shares that
  lack exclusive rename, checks that the volume is still mounted, and reports
  a folder-open timeout so other deliveries can continue. Folder availability
  is checked during each delivery so a disconnected share can’t block queue
  submission. External-drive copies also stay tied to the opened mounted
  directory, so a replacement path cannot redirect the copy. Display-name overrides
  update localized names and the exported macOS bundle filename.
  Cancelling delivery keeps the built package and completed copies. A failed
  or cancelled macOS export preserves any previous archive at the same path.
  Distribution builds honor the platform default and validate explicit export
  formats against the selected build destination.
  Workspace configuration pickers include names from the projects Xcode
  resolves for the selected scheme.
  Display-name overrides follow the selected application target, configuration,
  and platform. Existing project-wide defaults are preserved.
  Display-name, bundle identifier, and version previews follow Xcode’s
  generated Info.plist precedence and resolve nested source references. Name
  previews use the preferred localization from the selected target’s InfoPlist
  strings catalog or localized resource when available. Name and icon discovery
  recognize Xcode buildable folders and honor target membership exclusions.
  Chosen and dropped bundle icon images follow the same application scope.
- Saved build logs open from the distribution request or build history and
  include failures during build preparation.
- Distribution receipts show live build and packaging phases and retain
  completed phases when a worker is interrupted.
- New distribution packages record a checksum. File deliveries and eligible
  retries verify the copy against the original package bytes.
- Device discovery reads current and legacy CoreDevice JSON, excludes
  simulators, and checks whether paired devices can connect on demand.
  Device distribution checks for an existing app and requires the update option
  before attempting replacement. A retry retains the selected installation policy.
- Added repository browsing and cloning, origin association, local branch switching,
  fetch, fast-forward-only pull, and release metadata editing. Release artifacts
  are associated with the selected project, and uploads preserve existing assets.
  Cloned checkouts can be scanned for nested projects, with explicit selection
  before anything is added to the project list.
  A read-only change review shows staged and working-tree diffs and untracked
  filenames across the associated checkout.
  Queued releases resolve annotated tags and verify the selected commit before
  publication and again before recording success.
  Release builds require a tracked project entry point and a clean checkout.
  Repository mutations wait for active queue work to finish.
  Uploads use a private copy and verify the GitHub asset checksum before publishing.
  Manual release creation shows the repository and selected commit, lets users
  choose a saved artifact, and uses the same draft and tag checks.
- Added Xcode asset-catalog editing for supported icon slots and support for using an
  existing Icon Composer resource. The picker follows explicit Xcode target
  resource references and identifies folder results when membership is unknown.
  The appearance workspace opens the editor
  from the selected Xcode to create or inspect layered icons. Standard macOS catalog edits generate the
  declared icon sizes and scales from one replacement image and can be reset
  together. Build-time icon source overrides are scoped to one application
  target, configuration, and platform. Signed bundle customization uses the
  exact original certificate and verifies nested code before export.
- Added Profiles & Projects with authorized background discovery, target-level signing
  inspection for the chosen configuration and destination, team previews, and reversible edits for compatible automatic-signing
  configurations. Rollback confirms the target, configuration, and previous
  team, then checks the restored setting with Xcode. Discovery avoids rescanning overlapping roots and only
  traverses mounted volumes selected for scanning. Added support for modern Xcode provisioning profile storage
  and local checks for the configured manual profile’s platform and signing certificate.
- Certificate and PKCS#12 identity import uses macOS Security and the system
  passphrase prompt. The workspace keeps import failures visible.
- Profile import preserves the original signed bytes and checks both Xcode
  profile folders for conflicting identifiers before writing.
- Preserved the existing app support location, project and history data, Keychain
  service, queue contract, and scheduled build entry point.
- Fixed the CLI handoff between pending commands and accepted receipts. A
  scheduled macOS or simulator build reports that device installation was skipped.

## 1.9.0 — 2026-12-15

### Changed

- Updated the macOS app icon.
- Added a drag-to-Applications installer and a standalone app download.

## 1.8.0 — 2026-10-12

### Added

- A bundled, local `iosbuild.py` CLI for AI agents and scripts to submit builds,
  list projects, inspect queue/job status, wait for results, cancel queued jobs,
  and resume dispatch after an interrupted worker. No Computer Use or HTTP server
  is needed. See [usage and agent instructions](docs/automation-queue.md).
- One persistent queue shared by GUI, CLI, and scheduled builds, using the
  existing `BuildEngine`. A process lock permits only one worker, and each
  accepted request receives a durable ID and result.
- Request IDs prevent duplicate execution when a client retries a submission.
  Project/configuration/output settings are captured when a request is accepted.
- Separate output directories for every project and request, preventing IPA and
  `latest.ipa` collisions. Successful receipts provide the exact artifact path.
- Queue status, recent requests, failures, and artifact shortcuts in Builds.
- A small queue count at the top-right of the menu-bar box icon, visible while
  requests are waiting. It excludes the active build and stays visible alongside
  estimated progress for CLI, manual, and scheduled builds.

### Changed

- App bundle version metadata now follows the Xcode build settings, matching
  the version displayed inside the app and in download filenames.

- Manual and scheduled builds now enter the same queue. Scheduled builds retain
  their cadence and optional connected-device installation.
- Rebuild cleanup runs only when its queued job starts. Menu-bar build actions
  can enqueue work while another build is active; Open Latest uses the selected
  project's build history.
- Pending requests survive app closure. Interrupted work is recorded explicitly
  and dispatch pauses until the user has checked for orphan build processes and
  explicitly resumes it. Corrupt state or persistence errors stop dispatch.
- Queued artifacts are retained rather than automatically deleted. Source files
  are read from the working tree when execution begins, not snapshotted; keep
  each checkout stable until its build completes.

### Verification

- Release build completed; 83 Swift tests and 4 CLI tests passed locally,
  including 24 concurrent CLI submissions, serialized dispatch, recovery,
  cancellation, duplicate prevention, and persistence failures.
- An end-to-end test exercised CLI → queue → Xcode → IPA packaging, continuing
  after an intentionally failed build and producing isolated artifacts from
  two iOS fixture projects.
- A live project build through the installed CLI completed, passed 62 artifact
  checks and strict signature verification, and retained the exported game pack
  unchanged. Apple's local iCloud metadata reported the artifact fully uploaded.
- Physical-iPhone installation and live UI acceptance were not tested by this
  update. Build success alone does not establish iCloud synchronization or
  device installation; upload status was checked separately in the live test.

## 1.2.0 — 2026-07-09

- Checks GitHub Releases on launch and shows an **Update Available** sheet
  with release notes when a newer version exists — one unauthenticated,
  telemetry-free request to `api.github.com`. Toggle in Settings → Advanced
  → About, plus a **Check for Updates Now** button; "Skip This Version" is
  remembered.
- Fixed: the **sidebar rendered flat gray** instead of the same navy glass
  gradient as the rest of the app — `detailView` had its own `AppBackground`
  but the sidebar was only inheriting the outer one, which macOS's automatic
  sidebar vibrancy material was blocking. Gave the sidebar its own background.
- README: clearer, version-specific steps for opening the ad-hoc-signed app
  past Gatekeeper (the one-liner `xattr -cr`, and the macOS Sequoia+ System
  Settings path since right-click → Open no longer offers a bypass there).

## 1.1.0 — 2026-07-08

- Flexible scheduled builds: **Every N days**, **Daily** at a set time, or
  **Weekly** on chosen weekdays at a set time (launchd `StartCalendarInterval`).
- The app now keeps running in the **menu bar** after you close its window
  (no Dock icon), so scheduled builds and quick actions stay available.
- New guide: [keeping sideloaded apps alive with no computer](docs/iphone-auto-refresh.md)
  — an on-iPhone SideStore + Shortcuts automation.

## 1.0.0 — 2026-07-08

First public release.

- Dashboard with Latest Build, Build Status, Quick Actions, and Recent Builds
- Build any `.xcodeproj` / `.xcworkspace` with live log streaming
- Automatic IPA packaging (`Payload/App.app` → zip) with versioned names + `latest.ipa`
- iCloud Drive output folder for SideStore / AltStore / Sideloadly installs
- Provisioning profile manager (scan, import, expiry status)
- Signing certificate manager (keychain scan, import, expiry status)
- Signing-expiry warning banner on the dashboard (free-Apple-ID 7-day cycle)
- Install on device via `devicectl`
- Scheduled builds (LaunchAgent) with automatic device re-install + notification
- macOS notifications on build success/failure
- Xcode Run Script integration (package after build, no build loops)
- Dark / Light / System themes; local-only, no analytics
