# Changelog

## Unreleased (2026-12-08)

- `app-release.zsh --test` runs only the app's tests from its `release.conf`, with no archive, upload or commit.
- ⭐ New `app-release.zsh`: builds an app on this Mac and uploads it to TestFlight for any app with a `release.conf` (GitHub and "anything new?" checks, version prompt from the changelog's ⭐ items, CloudKit schema question, tests, build-number bump, archive and upload per platform with retries, changelog roll, "Release build N" commit and push). Each app's `scripts/release.sh` calls it. Run `app-release.zsh --example` for a starter config.
- New `testflight-notes.swift`: fills in TestFlight's What to Test for any app by bundle ID (`check <bundle id>` shows the latest builds, read only). `app-release.zsh` runs it in the background after an upload.
- `sync-active-repos.zsh`: no longer restores an old, unrelated stash when there was nothing to stash; new untracked files no longer block a pull; pull explains when a repo has diverged or only has unpushed commits; build and dependency folders are no longer searched for repos.
- ⭐ New `app-screenshots.zsh`: captures App Store screenshots for any iOS app with a `screenshots.conf` (build, simulators, clean 9:41 status bar, resize to App Store sizes). Run `app-screenshots.zsh --example` for a starter config.
