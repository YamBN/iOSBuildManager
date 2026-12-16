# Run local Apple app builds from an agent and verify each result

A build script often globs a shared output directory and reports the newest file. That can return yesterday’s package or an artifact from a different project. Give each build a request ID, wait for its terminal state and read the artifact path from that request’s receipt.

The example below uses Buildlume’s bundled Python CLI on a Mac with full Xcode and Buildlume installed. Start with a disposable project and a local output directory.

```sh
CLI='/Applications/Buildlume.app/Contents/Resources/buildlume.py'
PROJECT='/absolute/path/to/your/Project.xcodeproj'
SCHEME='Project'
OUTPUT="$HOME/Downloads/Buildlume-demo"
REQUEST_ID="$(uuidgen)"

python3 "$CLI" enqueue \
  --project "$PROJECT" --scheme "$SCHEME" \
  --configuration Release --output "$OUTPUT" --request-id "$REQUEST_ID"

python3 "$CLI" wait "$REQUEST_ID" --timeout 1800
```

A reply of `submitted` means the request is in the inbox. Read the terminal receipt after `wait`. A `succeeded` receipt identifies the resulting artifact in `artifactPath`. A timeout leaves the build running or queued, so use `status` with the same ID. If a submission response was lost, retry with the same ID and arguments. Use a new ID for an intentional new build.

Path-based Xcode requests default to iOS. For a Mac app or simulator build, configure the destination in Buildlume, run `projects` to get its identifier, and use `--project-id` in place of `--project`. The queue captures build settings at acceptance and reads source from disk when the build starts. Keep that checkout stable until the request finishes.

## Check the handoff separately

- **Local package** — open the receipt's exact path and, if sharing it, record its SHA-256 with `shasum -a 256`.
- **iCloud Drive** — a local copy and a completed upload are separate events. Check sync before looking for the file on another device.
- **iPhone installation** — Xcode can run a development build on your own device without a TestFlight upload. Use appropriate signing and a configured connected device or a supported installer. Apple Personal Team limits still apply. [Apple Developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account)
- **Public Mac distribution** — an exported DMG or ZIP is an archive. Check Developer ID signing and notarization separately before distribution. [Apple’s macOS distribution documentation](https://developer.apple.com/documentation/security/notarizing_macos_software_before_distribution)

[CLI reference](automation-queue.md) · [Project workspaces and delivery](workspaces.md)
