# Buildlume workspaces

## GitHub & Distribution

Choose a project from the top bar. **Build Setup** contains the scheme,
configuration, target, version, and export format. **App Appearance** follows
the selected target. **Destinations** controls where the package is sent.
**Build Requests** keeps the queue and prior deliveries available, and
**Repository** contains Git and GitHub actions.

Choose a registered project in the project picker, use **Browse**, or clone
a repository from **Repository**. Buildlume supports iOS and macOS Xcode app
builds, and executable Swift packages packaged as macOS apps. In **Build**,
choose an Xcode scheme, configuration, build destination and application
target. The app name, identifier, version and icon source come from the
target’s resolved build settings and source Info.plist when available.
Buildlume follows Xcode’s generated-versus-source Info.plist precedence when
showing the base name, bundle identifier, and versions.
[Apple’s Info.plist documentation](https://developer.apple.com/documentation/bundleresources/managing-your-app-s-information-property-list?changes=__2&language=objc)

Buildlume checks your preferred languages using `InfoPlist.xcstrings` and
localized `InfoPlist.strings` resources from the selected target’s Resources
phase and Xcode buildable folders. It shows the localized name alongside the
base name when they differ. Unresolved resource membership and missing
translations fall back to the base name.
[Apple’s bundle localization documentation](https://developer.apple.com/documentation/foundation/bundle/preferredlocalizations%28from%3Aforpreferences%3A%29)

Switch to **App Appearance** to inspect icon resources for that same target.
Display-name overrides apply to the selected target, configuration, and platform.
Resetting the name uses the source name for that selection. Existing project-wide
names remain defaults until cleared. Swift packages retain a single app name.
The same scope applies to images chosen or dropped in the bundle icon picker.
Resetting an image restores the source icon for that selection and preserves
any older project-wide icon for other targets. A selected Xcode icon override
takes precedence over bundle image replacement.
While the app is open, each project keeps its own unsubmitted scheme, target,
build settings, release notes, and destinations as you switch between projects
or workspace tabs.
A workspace lists the schemes Xcode exposes. After resolving a scheme,
Buildlume adds configurations declared by the member targets that Xcode resolved.
Enter a known custom name in the workspace configuration field and press
Return if it is missing from the picker.

Version overrides are passed to Xcode. Buildlume also applies explicit
overrides to a staged copy of the final app’s Info.plist to cover projects that
use literal values. A blank override keeps the value produced by the build.
For a distribution build, the platform default is DMG on macOS and IPA on
iOS. An explicitly selected export format must match the build destination.

### App icons

The icon picker lists the asset catalogs and layered icon files assigned
to the selected target through explicit references or Xcode buildable
folders. It honors target exclusions and leaves folders copied as opaque
resources outside the search. When membership is unresolved, the picker
identifies its broader project-folder search and shows paths for duplicate
icon names. [Apple’s Xcode project folder documentation](https://developer.apple.com/documentation/xcode/managing-files-and-folders-in-your-xcode-project/)

- Choose or drop an image in **App Appearance** for a standard macOS icon,
  or for legacy iOS bundles that contain replaceable icon images.
- In **Xcode App Icon Resources**, select an existing app icon asset and choose
  a 1024 × 1024 image for a supported appearance. For a macOS catalog with
  individual size entries, Buildlume generates images at each declared standard
  size and scale. This explicitly edits the catalog and saves a backup.
  Choose another image for the same appearance to replace the active edit.
  **Reset Variant** restores the original appearance and removes generated
  images. Other appearances and unrelated catalog changes stay in place.
  If the same icon slot or a generated image changed in Xcode, Buildlume
  asks you to review it before replacing or resetting the image.
  [Apple’s app icon asset format](https://developer.apple.com/library/archive/documentation/Xcode/Reference/xcode_ref-Asset_Catalog_Format/AppIconType.html)
- On iOS and iPadOS, supported single-size catalogs can use standard, dark,
  and tinted entries. Dark and tinted display requires iOS or iPadOS 18 or
  later. Buildlume delegates compilation to Xcode.
- A compatible existing **.icon** resource can be selected for builds with
  Xcode 26 or newer. **Open Icon Composer** opens the editor bundled with the
  selected Xcode so you can create a layered icon. Save the file, add it to the
  application target in Xcode, and choose **Refresh Resources** in Buildlume.
  **Open in Icon Composer** edits an existing layered resource in that same
  editor. Use its Default, Dark, and Mono previews for layered variants. Clear
  appearance requires an OS that supports the system appearance. See
  [Icon Composer in Xcode](https://developer.apple.com/documentation/Xcode/creating-your-app-icon-using-icon-composer).
- **Use This Resource in Builds** saves the choice for the selected target,
  configuration, and platform. It takes precedence over the project’s
  staged bundle icon for that build. Use a scheme with a single application
  when overriding the source. To use different icons for multiple apps in
  one scheme, configure each target’s primary icon in Xcode.
  [Xcode build-setting precedence](https://developer.apple.com/documentation/xcode/configuring-the-build-settings-of-a-target)

A name or bundle icon override is applied to a staged product, leaving the
Xcode-generated product available. For signed products, Buildlume uses the
original leaf certificate and preserves entitlements and existing nested code.
It requests a fresh secure timestamp only if the original signature had one,
then checks the app and nested signatures locally. Before packaging, Buildlume
compares the signing identifier, certificate, timestamp status, entitlements,
and hardened runtime with the original. Provisioning eligibility, Gatekeeper
acceptance, and notarization require their own verification.
[Apple’s Code Signing Services documentation](https://developer.apple.com/documentation/security/code-signing-services/)

### Delivery

The primary Build action submits a request to the same queue as the CLI and
scheduled builds. The build worker stages the packaged artifact in Application
Support. Configure one or more destinations. Copies are placed under a request
ID and an existing artifact is preserved.
The worker records a SHA-256 checksum before delivering a new package.
File copies are checked against that checksum before reporting success, and
a retry uses the recorded checksum when available.

Choose a previous request in **Build Requests** to inspect its phases and
delivery receipts. **Delivery Details** in **Builds** and **Logs** opens that
exact request, including requests originally submitted by project path.
Later retry results appear with the original request and preserve the receipts
for other destinations. Open **View Build Log** to read the saved compilation
and packaging output. Buildlume stores phase transitions so it can identify an
interrupted phase after reopening.
The device picker uses physical iPhone and iPad hardware identifiers. A paired
device with an inactive USB or local-network connection appears after it
answers a read-only CoreDevice probe. Buildlume checks that same device again
before installation.
[Apple’s Xcode 27 CoreDevice release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes)

New device deliveries default to **First Installation Only**. Buildlume asks
CoreDevice whether the selected device already has the package’s bundle ID
immediately before installation. Select **Allow Updating an Existing App** to
permit replacement. A retry carries the original device and installation
policy. The legacy scheduled and CLI install entry points keep their existing
behavior.
[Apple’s Xcode command-line tool reference](https://developer.apple.com/documentation/xcode/xcode-command-line-tool-reference)

| Destination | What success means |
| --- | --- |
| Local directory | The app copied the package into the selected folder. |
| iCloud Drive | The copy reached the default iOS Builds folder or the selected folder inside iCloud Drive. The receipt tracks the local copy and macOS upload status independently. |
| External drive | The package was copied to a directory on a writable mounted external volume. |
| Mounted network volume | The package was copied to a directory on a writable mounted filesystem, such as SMB. |
| GitHub Release | GitHub accepted the artifact. For a new release, GitHub also accepted publication after the upload. |
| Connected Apple device | Xcode’s `devicectl` completed installation of a properly provisioned device build. |

Copying a file to a mounted share uses the operating system's filesystem
connection. If opening the mounted folder takes more than 15 seconds, its
delivery fails and the queue continues with the next selected destination.
Check access to the share before retrying the copy. Device installation
requires a reachable device, a valid
signature, and a matching provisioning profile. Simulator packages are
available for local testing. Use a device build for physical installation.

Build, packaging, and delivery are recorded independently. When a file copy
fails, **Retry Copy** sends the existing package to the chosen folder or
iCloud Drive and preserves the original build receipt. Successful destinations
stay complete. Buildlume checks whether each folder is reachable and writable
when its delivery starts. A disconnected share produces its own failed
receipt and leaves the package available for other destinations. While the
Build tab is visible, pending iCloud receipts refresh periodically for a
limited period. **Refresh iCloud Status** checks on demand. A temporary
metadata failure keeps the last observed status and shows that the latest
check was unavailable. An upload error remains visible while Buildlume
continues its limited status checks, since macOS may retry. If macOS then
reports active upload or completion, the receipt updates. A missing package,
sync exclusion, or conflict has its own status. Refreshes read metadata
for the existing copy.
[Apple’s iCloud upload status](https://developer.apple.com/documentation/foundation/urlresourcekey/ubiquitousitemisuploadedkey) ·
[Apple’s iCloud sync exclusion status](https://developer.apple.com/documentation/foundation/urlresourcevalues/ubiquitousitemisexcludedfromsync)

For a packaged build whose release revision was verified,
**Retry GitHub Release** keeps the original tag and packaging checksum. It also
keeps the release ID when the original request received one from GitHub.
The selected project file, workspace definition, or package manifest must
be tracked in the associated Git checkout. Buildlume checks the origin,
commit, and working tree before starting a release build and before delivery.
Repository mutations in Buildlume wait for the running queue request, which
protects builds from edits through another registered project in the same checkout.
If the checkout changes while a release request is queued,
Buildlume reports GitHub delivery failure separately and can still package and
copy the local build. **Builds** shows active and waiting requests and opens the
full queue through **All Requests**. **Cancel** removes waiting work from dispatch
or requests cancellation of the active phase. Once a package exists, cancelling
delivery keeps the package and completed receipts available for retry.
Cancelling during an upload or installation may require checking the destination
before retrying. A failed or cancelled macOS export preserves any earlier package
at the same versioned path. An interrupted worker pauses the queue. After
checking for active tools and partially completed destinations, choose
**Resume Queue** in **Builds** or **GitHub & Distribution**. Waiting requests
can proceed and interrupted requests remain available for inspection. If a copy finished before its receipt was saved, retry to the
same folder. Buildlume checks earlier attempts for a regular file with the saved
package checksum. A matching copy is recorded at its existing path. Otherwise
the retry creates a new copy and preserves earlier files. For iCloud Drive,
Buildlume checks the recovered file’s upload status separately.

For connected-device delivery, Buildlume extracts the app from its saved IPA
and verifies the app and nested signatures. It checks that the embedded iOS
provisioning profile is current and covers the signed application identifier,
team, leaf certificate, and selected device. Xcode’s device tool reports the
actual installation result. After a failed installation attempt,
**Retry Installation** checks the original package checksum and asks for
confirmation before installing on the same device.
[Apple’s provisioning profile technote](https://developer.apple.com/documentation/Technotes/tn3125-inside-code-signing-provisioning-profiles)
[Apple’s Xcode device tools](https://developer.apple.com/documentation/xcode/xcode-command-line-tool-reference)

Select mounted shares and external drives with the folder picker. macOS may
prompt before Buildlume can access a protected volume. Buildlume anchors the
copy to the opened directory on the selected volume. If the mount or folder
changes, it reports the delivery error and keeps the original package. Both
destinations preserve existing files with the same name, including on
filesystems that lack exclusive rename.
[Apple’s network volume permission documentation](https://developer.apple.com/documentation/bundleresources/information-property-list/nsnetworkvolumesusagedescription)

A macOS display-name override also names the staged application bundle so Finder
can show it. Buildlume updates existing localized names in the staged Mac or iOS
app and preserves the other bundle strings. The project’s source files and the
built product in Xcode’s output directory stay in place.
[Apple’s bundle naming documentation](https://developer.apple.com/library/archive/documentation/General/Reference/InfoPlistKeyReference/Articles/CoreFoundationKeys.html)

## Profiles & Projects

**Scan Locations** requests your approval and opens a folder or volume
picker. The scanner runs in the background, adds discoveries incrementally,
and skips hidden folders, build and dependency directories, and symlink
descendants. Select a mounted volume directly to scan its projects. A parent
folder scan stops at mount points, and overlapping selections reuse results
when the parent scan covers them. Permission failures appear in the scan
summary. **Cancel Scan** keeps results already displayed. Select a result
and choose **Add Project** to register it. Opening the same project through
an alias or by submitting its path reuses its registration and build settings.
A Swift package’s folder and manifest identify the same registration. Xcode
project and workspace wrappers remain separate build choices.
[Apple’s directory enumeration behavior](https://developer.apple.com/documentation/foundation/filemanager/enumerator%28at%3Aincludingpropertiesforkeys%3Aoptions%3Aerrorhandler%3A%29)

Select a project in the inventory to read its schemes or products. The
inspector loads signing settings for the initial build context. After changing
the scheme, configuration, or destination, choose **Load Signing Settings**.
Select a target to see its bundle ID, current team, signing style, identity,
profile, and availability. Device and simulator destinations can resolve
different values. A workspace’s resolved configuration must match the one
selected in the inspector before applying an edit.

**Signing Teams** opens account management and the inventory of teams detected
in local signing assets. Choose **Add Account** or **Remove Account** to open
Xcode and complete that action in **Settings → Apple Accounts**. Buildlume
refreshes its local inventory when you return. **Profiles** opens the installed
provisioning profiles.
[Apple’s Xcode signing documentation](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)

**Import Profile** checks the decoded UUID, team, and expiration before
placing the original profile bytes in the active Xcode version’s folder.
Buildlume checks both folders for a conflicting UUID, including profiles
stored under another filename. An identical copy in the active folder is
reported as already installed. Xcode and Apple devices verify profile authorization.
[Apple’s provisioning profile technote](https://developer.apple.com/documentation/Technotes/tn3125-inside-code-signing-provisioning-profiles)

Buildlume reads team IDs from installed profiles and the organizational unit
of matched signing certificates. These are detected signing assets. Open
Xcode and choose **Settings → Apple Accounts** to confirm account sessions,
membership type and access.

Use **Import Certificate** to open an X.509 certificate or PKCS#12 signing
identity in the login keychain. macOS prompts for the PKCS#12 passphrase and
controls private-key access. A standalone certificate can sign only when the
keychain also has its matching private key.
[Apple’s Security import API](https://developer.apple.com/documentation/security/secitemimport%28_%3A_%3A_%3A_%3A_%3A_%3A_%3A_%3A%29?language=objc)

The target inspector shows signing availability for the selected scheme and
configuration. A manual profile match checks its platform, expiration, team,
and bundle identifier, then compares its included certificates with the local
identities selected by the target’s signing settings. The result reports the
local evidence. A signed build verifies whether Xcode can use those assets.
[Apple’s provisioning profile technote](https://developer.apple.com/documentation/Technotes/tn3125-inside-code-signing-provisioning-profiles)

**Review Team Change** shows one automatically signed native target,
configuration, SDK and proposed team. Buildlume saves a backup and updates
the `DEVELOPMENT_TEAM[sdk=…]` setting for that selection. Other SDKs keep
their existing settings. Buildlume leaves the source xcconfig files intact,
then asks Xcode to resolve the selected destination again. If Xcode resolves
a different team, Buildlume restores the original project file. Generated
projects, manual provisioning, shared macOS and Mac Catalyst signing
settings, and additional team conditions may need editing in Xcode or in the
generator. A resolved team provides configuration evidence. A successful
signed build verifies signing functionality.
[Apple’s documentation on conditional build settings](https://developer.apple.com/documentation/xcode/adding-a-build-configuration-file-to-your-project/)

**Roll Back** appears when the target, configuration, platform, and current
project file match the backup. The confirmation identifies the team that will be
restored. Later project-file edits prevent whole-file rollback, and Buildlume
keeps the backup for selective recovery. After restoring the file, Buildlume
resolves the same target and configuration to check the previous team.
