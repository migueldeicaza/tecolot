# Releasing Tecolot

Tecolot ships two side-by-side macOS channels from a single workflow (`.github/workflows/release.yml`):

| Property | Stable | Preview |
| --- | --- | --- |
| **App bundle** | `Tecolot.app` | `Tecolot Preview.app` |
| **Bundle identifier** | `com.tirania.Tecolot` | `com.tirania.Tecolot.preview` |
| **Xcode configuration** | `Release` | `Preview` |
| **App icon** | `Tecolotl` | `Tecolotl-Preview` (`PREVIEW` ribbon) |
| **Git tag format** | `vX.Y.Z` (no hyphen) | `vX.Y.Z-preview.N` (any `-<suffix>`) |
| **GitHub Release** | Latest release | Pre-release (`--latest=false`) |
| **Sparkle feed** | `https://tecolot.com/appcast.xml` | `https://tecolot.com/appcast-preview.xml` |
| **App Support directory** | `~/Library/Application Support/com.tirania.Tecolot` | `~/Library/Application Support/com.tirania.Tecolot.preview` |
| **Session runtime directory** | `$DARWIN_USER_TEMP_DIR/tecolot` | `$DARWIN_USER_TEMP_DIR/tecolot-preview` |
| **Sentry environment** | `production` | `preview` |

Both channels share the same Developer ID signing identity, Apple notarization credentials, Sparkle EdDSA signing key, and Sentry project. Because both run through the single `release.yml` workflow, `GITHUB_RUN_NUMBER` (`CFBundleVersion`) increases monotonically across all releases.

## Prerequisites

Make sure the commit you want to release is pushed to `origin` (for example `origin/main`) before triggering a release.

## Publishing a Preview release

Any semver tag with a hyphen suffix (such as `v1.0.0-preview.1`) builds and publishes to the Preview channel.

### Option 1: Helper script via tag push

```sh
# Preview the auto-computed next tag without side effects
scripts/release.sh --dry-run preview

# Create and push the next preview tag (prompts for confirmation)
scripts/release.sh preview

# Or choose an explicit preview version
scripts/release.sh preview 1.0.0-preview.1
```

When no version is supplied, `scripts/release.sh` queries both local tags and `origin` tags, incrementing `-preview.N` if a preview cycle is ahead of the latest stable tag, or starting `<next-patch>-preview.1` otherwise.

### Option 2: Helper script via `workflow_dispatch`

```sh
scripts/release.sh --dispatch preview
```

`--dispatch` checks that your working tree is clean (unless `--allow-dirty` is passed), refuses a detached `HEAD`, and requires local `HEAD` to match `origin/<branch>` before running `gh workflow run release.yml`.

### Option 3: GitHub UI or plain `git tag`

- **GitHub Actions UI**: Open **Actions → Release signed DMG → Run workflow**, choose `channel: preview`, enter a prerelease version (for example `1.0.0-preview.1`), and click **Run workflow**.
- **Plain git**:
  ```sh
  git tag -a v1.0.0-preview.1 -m "Release v1.0.0-preview.1"
  git push origin refs/tags/v1.0.0-preview.1
  ```

## Publishing a Stable release

A clean semver tag without a hyphen suffix (such as `v1.0.0`) builds and publishes to the Stable channel. Stable releases always require an explicit version.

### Option 1: Helper script via tag push

```sh
# Optional dry run
scripts/release.sh --dry-run stable 1.0.0

# Create and push v1.0.0 (prompts for confirmation)
scripts/release.sh stable 1.0.0
```

### Option 2: Helper script via `workflow_dispatch`

```sh
scripts/release.sh --dispatch stable 1.0.0
```

### Option 3: GitHub UI or plain `git tag`

- **GitHub Actions UI**: Open **Actions → Release signed DMG → Run workflow**, choose `channel: stable`, enter a version without a hyphen (for example `1.0.0`), and click **Run workflow**.
- **Plain git**:
  ```sh
  git tag -a v1.0.0 -m "Release v1.0.0"
  git push origin refs/tags/v1.0.0
  ```

## What the release workflow does

1. **Validate**: Checks semver format, channel/tag agreement, and required secrets. On `workflow_dispatch`, verifies the tag either does not exist or already points to the dispatched commit.
2. **Archive & export**: Archives the `Release` (Stable) or `Preview` (Preview) configuration as a universal binary (`arm64` + `x86_64`), exports with Developer ID signing (re-signing Sparkle's helpers), and runs `scripts/check-signing.sh`.
3. **Verify metadata & upload dSYMs**: Verifies `CFBundleIdentifier`, `SUFeedURL`, `TecolotReleaseChannel`, `TecolotCrashReportDSN`, and matching binary/dSYM UUIDs for both architectures, then uploads dSYMs to Sentry.
4. **Notarize & sign**: Notarizes and staples the `.app`, zips the update archive, creates/signs/notarizes/staples the DMG, and signs the update ZIP for Sparkle.
5. **Tag & GitHub Release**: On `workflow_dispatch`, pushes the annotated tag only after all build, signing, and notarization steps have succeeded. Creates or updates the GitHub Release (`--prerelease=true --latest=false` for Preview; Latest for Stable) with the DMG, update ZIP, and dSYMs ZIP.
6. **Publish appcast & website**: Updates `website/public/appcast.xml` (Stable) or `website/public/appcast-preview.xml` (Preview) via `scripts/update-appcast.py`, pushes to `main`, and dispatches `.github/workflows/pages.yml` (which validates both feeds with `scripts/check-feed.py` before deploying `tecolot.com`).

### Re-running a failed release

- If a `workflow_dispatch` run fails during build, signing, or notarization, no tag was pushed—re-run the workflow directly in GitHub Actions.
- If a run fails after pushing the tag (for example during GitHub Release upload or appcast commit), re-running the same job is safe: tag push is idempotent for the same commit, release assets upload with `--clobber`, and `scripts/update-appcast.py` replaces any existing entry for the same `CFBundleVersion`.

## Local verification

- Run or archive the **Tecolot Preview** scheme in Xcode (or pass `-configuration Preview` to `xcodebuild`) to test `Tecolot Preview.app` side-by-side with Stable.
- Run `python3 scripts/check-feed.py website/public` to verify both Sparkle feeds and their `TECOLOT_FEED_URL` build settings.
