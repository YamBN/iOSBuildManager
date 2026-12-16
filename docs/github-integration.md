# GitHub integration

Open **GitHub & Distribution → Repository** and select a local project. Use
the repository picker to load repositories from your account. Clone into a
parent directory you choose, or associate the selected repository as the
origin of an existing local checkout with no origin.

After cloning, **Find Projects** opens a scanner scoped to that checkout.
Choose **Scan Checkout**, select one of the discovered projects, and choose
**Add & Select**. The scanner also finds nested workspaces and Swift packages.
**Choose Project** opens the file picker at the same checkout for direct selection.

## Signing in

There are two ways in, and you only need one.

### GitHub CLI (no setup)

If you already use [`gh`](https://cli.github.com), click **Use GitHub CLI**. The
app reads the token from `gh auth token`, so if `gh auth login` works in your
terminal, you're done.

### Browser sign-in (OAuth device flow)

**Sign in with Browser** uses GitHub's [device
flow](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/authorizing-oauth-apps#device-flow):
the app opens github.com, you approve there, and the app picks up the token
automatically.

Device flow needs an OAuth **client ID**. There's deliberately no shared one
baked into the app — each install registers its own:

1. Go to **github.com → Settings → Developer settings → OAuth Apps → New OAuth App**.
2. Give it any name (e.g. "Buildlume"), and any homepage URL.
3. Create it, then on the app's page tick **Enable Device Flow** and save.
4. Copy the **Client ID** into the GitHub connection panel in the app.

The client ID is public by design — device flow needs no client secret, which is
exactly why it suits an open-source desktop app. A client *secret* shipped
inside a distributed binary wouldn't be secret, so this app never asks for one.

Signing out clears the selected repository, branch, and open release controls.
Buildlume remembers that choice across launches. To reconnect, use **Sign in
with Browser** or **Use GitHub CLI**. You can cancel browser sign-in in Buildlume.
If the device code expires, start a new sign-in to get a new code.

## Where the token lives

The access token is stored in your login **Keychain**, never in
`settings.json` alongside ordinary preferences.

Buildlume passes scoped, temporary Git authentication through the process
environment. The repository’s origin uses a canonical GitHub URL, and
displayed Git errors redact authentication material.

**Load More Repositories** and **Load More Releases** appear when GitHub
announces another page. A failed page keeps the current results available and
can be retried. Editing a release updates its row and keeps the other loaded
pages in view. [GitHub’s REST API pagination documentation](https://docs.github.com/en/rest/using-the-rest-api/using-pagination-in-the-rest-api?apiversion=2022-11-28)

## Repository actions

| Action | Behavior |
| --- | --- |
| Switch | Checks out a local branch or creates a branch tracking the selected origin branch from a clean working tree. |
| Fetch | Fetches the associated GitHub repository. |
| Pull | Requires a clean checkout tracking origin and permits only a fast-forward. |
| Commit & Push | Confirms, stages the listed changes and pushes the current branch without forcing. |
| Review Changes | Shows the checkout’s staged diff, working-tree diff, and untracked filenames from the selected project. The preview is read-only and has a size limit. |
| Publish to GitHub | Creates a repository, initializes a local checkout if needed, and pushes to the newly configured origin. |
| Actions | Displays recent workflow runs from the associated GitHub repository. |
| Releases | Loads releases, edits title and notes, and can publish a draft. The sheet shows the saved build’s commit when attaching a verified package, or the current checkout commit for a release without an attachment. |

Buildlume records the GitHub repository and commit when a clean checkout
matches before and after compilation. It saves the SHA-256 of the exported
package with the build record. A saved package can be attached even after
the branch advances. Before publishing, Buildlume verifies the repository and
package bytes, then checks the remote commit, draft and final tag. Older build
records stay in history. An attachment requires a build that recorded its
commit and checksum. A release without an attachment uses the current clean
checkout.

Use **Build → GitHub Release** for a release tied to the built revision.
Buildlume requires a clean checkout at enqueue time and rechecks it when
building and uploading. The commit must exist on GitHub. For a new release,
Buildlume creates a draft and uploads a private copy whose SHA-256 matches
the saved package. It checks GitHub’s asset digest after upload and again
before publishing. It also checks the draft ID, tag, and revision and verifies
the published tag before reporting success. This works with lightweight and
annotated tags. A changed tag, missing digest, or conflicting asset leaves
the draft available for review. An existing release must target the same revision.
[GitHub reference API](https://docs.github.com/en/rest/git/refs) ·
[GitHub annotated tag API](https://docs.github.com/en/rest/git/tags) ·
[GitHub release asset API](https://docs.github.com/en/rest/releases/assets)

A duplicate asset stays in place. The build receipt offers **Retry GitHub Release** once the build has a
verified revision and package checksum. Build, package and local-copy results
remain available if GitHub delivery fails. The retry uses the original package
and release settings. If an earlier attempt recorded a draft ID, Buildlume
resumes that release. A matching SHA-256 digest lets Buildlume use an
asset GitHub already received, including when an upload succeeded but publication
failed. A different asset, a missing digest, or an unconfirmed draft requires
review on GitHub. The retry leaves existing release assets in place.

## Scopes

Sign-in requests `repo`, `workflow`, and `read:org`, which is what pushing,
creating repositories, reading Actions, and publishing releases require.
