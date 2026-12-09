#!/usr/bin/env zsh
# Build an Apple app on this Mac and upload it to App Store Connect for
# TestFlight, for any app that has a release.conf at its repo root.
#
# Before uploading it checks GitHub, makes sure something changed since the
# last release, asks which version testers should see (listing the ⭐ items in
# the changelog), asks about the CloudKit schema when the app uses CloudKit,
# and runs the app's tests. Then it raises the build number, archives and
# uploads each platform, rolls the changelog, commits "Release build N" and
# pushes, and fills in TestFlight's What to Test in the background.
#
# Signing and uploading use the App Store Connect API key in
# ~/.appstoreconnect (see "API key" below) when there is one, and otherwise
# the Apple account signed in to Xcode.
setopt err_exit no_unset pipe_fail

SCRIPT_NAME="${0:A:t}"
SCRIPTS_DIR="${0:A:h}"
NOTES_HELPER="$SCRIPTS_DIR/testflight-notes.swift"

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options] [app-folder]

  Archives the app for each platform in its release.conf and uploads it to
  App Store Connect for TestFlight. With no folder, uses the current folder
  (or the nearest parent that has a release.conf). Each app's
  scripts/release.sh calls this.

Options:
  --version <x.y>   Version testers see (otherwise you're asked, or it stays).
  --build <n>       Use this build number instead of the next one.
  --mac-only        Only the Mac app.
  --ios-only        Only the iPhone/iPad app.
  --test            Only run the app's tests (TEST_COMMAND in release.conf):
                    no archive, no upload, no commit.
  --dry-run         Run the tests, archive and check signing: no build
                    bump, no upload, no commit.
  --example         Print a starter release.conf and exit.
  -h, --help        Show this help.

  What to Test: swift $NOTES_HELPER check <bundle id>
  shows the latest builds and their notes (read only).
EOF
}

example_conf() {
  cat <<'EOF'
# release.conf: read by ~/Coding/scripts/app-release.zsh (run scripts/release.sh)
# Paths are relative to this file's folder.

PROJECT="MyApp.xcodeproj"
SCHEME="MyApp"
BUNDLE_ID="me.jusder.myapp"          # the app in App Store Connect
# APP_NAME="My App"                  # name in messages; defaults to SCHEME
# TEAM_ID="4F68T78XLY"

# Any of iOS and macOS. --mac-only / --ios-only pick one of them.
PLATFORMS=(iOS)

# Run before archiving; the release stops if it fails. Leave empty to skip.
TEST_COMMAND=(xcodebuild test -project MyApp.xcodeproj -scheme MyApp
              -destination "platform=iOS Simulator,name=iPhone 17" -quiet)
# TEST_COMMAND=(swift test --package-path Packages/MyCore --quiet)
# TEST_COMMAND=()

# CloudKit: with a container, the release asks whether the Production schema
# is deployed and lists which of these files changed since the last release.
# Leave CLOUDKIT_CONTAINER empty if the app doesn't sync.
# CLOUDKIT_CONTAINER="iCloud.me.jusder.myapp"
# SYNC_FILES=(MyApp/Sync/CloudSync.swift)

# Optional
# CHANGELOG="CHANGELOG.md"
# SOURCE_DIRS=(MyApp Shared)         # new, uncommitted files here stop a
#                                    # release (Xcode would build them in)
EOF
}

die() { echo "$*" >&2; exit 1; }

APP_DIR=""
dry_run=0
tests_only=0
new_version=""
new_build=""
only_platform=""

while (( $# > 0 )); do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --test) tests_only=1; shift ;;
    --mac-only) only_platform=macOS; shift ;;
    --ios-only) only_platform=iOS; shift ;;
    --version) new_version="${2:?--version needs a value like 0.8}"; shift 2 ;;
    --build) new_build="${2:?--build needs a number like 35}"; shift 2
             [[ $new_build == <-> ]] || die "--build needs a whole number, not $new_build" ;;
    --local) shift ;;  # Old DayWise habit; releasing from this Mac is the only way now.
    --example) example_conf; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) APP_DIR="$1"; shift ;;
  esac
done

# Find the app folder: the given one, or walk up from the current folder.
if [[ -n "$APP_DIR" ]]; then
  APP_DIR="${APP_DIR:A}"
else
  dir="$PWD"
  while [[ "$dir" != "/" && ! -f "$dir/release.conf" ]]; do
    dir="${dir:h}"
  done
  APP_DIR="$dir"
fi

CONF="$APP_DIR/release.conf"
if [[ ! -f "$CONF" ]]; then
  echo "Error: no release.conf found${APP_DIR:+ in $APP_DIR}." >&2
  echo "Run '$SCRIPT_NAME --example > release.conf' in the app's repo to start one." >&2
  exit 1
fi

# Defaults, then the app's settings.
PROJECT="" SCHEME="" BUNDLE_ID="" APP_NAME=""
TEAM_ID="4F68T78XLY"
CLOUDKIT_CONTAINER=""
CHANGELOG="CHANGELOG.md"
typeset -a PLATFORMS TEST_COMMAND SYNC_FILES SOURCE_DIRS
PLATFORMS=()
TEST_COMMAND=()
SYNC_FILES=()
SOURCE_DIRS=()
source "$CONF"

for required in PROJECT SCHEME BUNDLE_ID; do
  [[ -n "${(P)required}" ]] || die "Error: $CONF must set $required."
done
(( ${#PLATFORMS} > 0 )) || die "Error: $CONF must list PLATFORMS (iOS and/or macOS)."
for platform in "${PLATFORMS[@]}"; do
  [[ $platform == (iOS|macOS) ]] || die "Error: PLATFORMS in $CONF can be iOS or macOS, not $platform."
done
APP_NAME="${APP_NAME:-$SCHEME}"

cd "$APP_DIR"
[[ -d "$PROJECT" ]] || die "Error: $PROJECT not found in $APP_DIR."
[[ -f "$CHANGELOG" ]] || die "Error: $CHANGELOG not found in $APP_DIR."
PBXPROJ="$PROJECT/project.pbxproj"

if (( tests_only )); then
  (( ${#TEST_COMMAND} > 0 )) || die "$APP_NAME has no tests set up (TEST_COMMAND in release.conf is empty)."
  if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
  echo "==> Running $APP_NAME tests: ${TEST_COMMAND[*]}"
  "${TEST_COMMAND[@]}"
  echo "Tests passed. Nothing was archived or uploaded."
  exit 0
fi

platforms=("${PLATFORMS[@]}")
if [[ -n $only_platform ]]; then
  (( ${PLATFORMS[(Ie)$only_platform]} )) || die "$APP_NAME isn't set up for $only_platform (PLATFORMS in release.conf: ${PLATFORMS[*]})."
  platforms=($only_platform)
fi

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# Changes to tracked files, plus new files where Xcode would build them in.
# Other untracked files, like notes, don't change the build and don't block it.
if (( ! dry_run )); then
  dirty="$(git status --porcelain --untracked-files=no
           (( ${#SOURCE_DIRS} == 0 )) || git status --porcelain -- "${SOURCE_DIRS[@]}" "$PROJECT")"
  if [[ -n $dirty ]]; then
    echo "There are uncommitted changes. Commit or stash them first, so the release matches what's in git." >&2
    sort -u <<< "$dirty" >&2
    exit 1
  fi
fi

# --- Checks before releasing -------------------------------------------------

# 1. GitHub ahead of this copy? Cloud and overnight sessions push to main;
# releasing without their commits would ship an old main (and the push would
# fail part-way). Commits of your own not pushed yet are fine: they go up with
# the release commit.
if (( ! dry_run )); then
  echo "==> Checking GitHub for newer commits"
  upstream=$(git rev-parse -q --verify '@{upstream}' 2>/dev/null) \
    || die "This branch doesn't track a branch on GitHub. Release from main."
  git fetch -q origin || die "Couldn't reach GitHub (git fetch failed). Check the connection and try again."
  upstream=$(git rev-parse '@{upstream}')
  behind=$(git rev-list --count "HEAD..$upstream")
  (( behind == 0 )) || die "GitHub has $behind commit(s) this copy doesn't. Pull first (git pull --ff-only), then run this again."
fi

# The last release: the latest "Release build N" commit (or "Build N", from
# HelloAgain's old script). Used to say what's new and whether sync code changed.
last_release=$(git log -1 --format=%H -E --grep='^(Release build |Build [0-9]+$)' HEAD || true)
if [[ -n $last_release ]]; then
  ahead=$(git rev-list --count "$last_release..HEAD")
  (( ahead > 0 || dry_run )) || die "Nothing new since the last release ($(git rev-parse --short "$last_release")). Commit something first."
  echo "Releasing $ahead commit(s) since the last release ($(git rev-parse --short "$last_release"))."
fi

# 2. CloudKit schema. TestFlight builds use CloudKit's Production database,
# which only knows the record types and fields deployed to it. Builds run from
# Xcode create them in Development automatically; if they aren't deployed,
# sync fails.
confirm_schema() {
  [[ -n $CLOUDKIT_CONTAINER ]] || return 0
  echo
  if [[ -n $last_release && ${#SYNC_FILES} -gt 0 ]]; then
    local changed
    changed=$(git diff --name-only "$last_release" HEAD -- "${SYNC_FILES[@]}")
    if [[ -n $changed ]]; then
      echo "Sync code changed since the last release:"
      printf '  %s\n' ${(f)changed}
      echo "If that adds or changes synced record types or fields, deploy the schema to Production first:"
    else
      echo "No sync code changed since the last release, so the schema probably doesn't need deploying."
      echo "If a synced record type or field changed somewhere else, deploy it to Production first:"
    fi
  else
    echo "If this release adds or changes synced record types or fields, deploy the schema to Production first:"
  fi
  echo "  https://icloud.developer.apple.com ▸ $CLOUDKIT_CONTAINER ▸ Schema ▸ Deploy Schema Changes…"
  if [[ -t 0 ]]; then
    local answer
    read -r "answer?Is the Production schema up to date? [y/N] "
    [[ $answer == [yY]* ]] || die "Stopped. Deploy the schema, then run this again."
  fi
}

# The changelog's Unreleased section: what's new since the last release.
unreleased_bullets() {
  awk '/^## Unreleased/ {on=1; next} /^## / {on=0} on && /^- / {print}' "$CHANGELOG"
}

# Version and build number of the app target (the one with BUNDLE_ID), as
# Xcode sees them, so a test target's own numbers are never picked up.
read_versions() {
  xcodebuild -showBuildSettings -project "$PROJECT" -scheme "$SCHEME" -configuration Release 2>/dev/null \
    | awk -v id="$BUNDLE_ID" '
        /^Build settings for/ { if (found) exit; mv = ""; cv = ""; mine = 0 }
        $1 == "MARKETING_VERSION" { mv = $3 }
        $1 == "CURRENT_PROJECT_VERSION" { cv = $3 }
        $1 == "PRODUCT_BUNDLE_IDENTIFIER" && $3 == id { mine = 1 }
        mine && mv != "" && cv != "" { found = 1 }
        END { if (found) print mv, cv }'
}
versions=$(read_versions)
[[ -n $versions ]] || die "Couldn't find the version and build number of $BUNDLE_ID in scheme $SCHEME."
current_version=${versions%% *}
current_build=${versions##* }
[[ $current_build == <-> ]] || die "The build number of $BUNDLE_ID is '$current_build'; it needs to be a whole number."

# 3. Version testers see. New features (⭐ in the changelog) usually mean a new
# version, such as 0.7 → 0.8.
if (( ! dry_run )) && [[ -z $new_version && -t 0 ]]; then
  stars=$(unreleased_bullets | grep '^- ⭐' | sed -E 's/\*\*//g' | cut -c1-110 || true)
  echo
  if [[ -n $stars ]]; then
    echo "New features in the changelog since the last release:"
    printf '%s\n' "$stars" | head -10 | sed 's/^/  /'
    count=$(printf '%s\n' "$stars" | wc -l | tr -d ' ')
    (( count <= 10 )) || echo "  …and $((count - 10)) more"
  fi
  read -r "answer?Release as version $current_version? Press Return to keep it, or type a new version: "
  [[ -z $answer || $answer == "$current_version" ]] || new_version=$answer
fi
[[ -z $new_version || $new_version =~ '^[0-9]+(\.[0-9]+){1,2}$' ]] || die "Version should look like 0.8 or 0.8.1, not $new_version."

# TestFlight "What to Test" notes, from the changelog's ⭐ items (or the first
# items if none are starred). TestFlight allows 4,000 characters.
write_what_to_test() {
  local bullets
  bullets=$(unreleased_bullets | grep '^- ⭐' || true)
  [[ -n $bullets ]] || bullets=$(unreleased_bullets | head -8)
  [[ -n $bullets ]] || return 1
  printf '%s\n' "$bullets" | sed -E 's/^- (⭐ )?/• /; s/\*\*//g; s/`//g' | awk '
    BEGIN { print "New in this build:"; total = 19 }
    { if (total + length($0) + 2 > 3950) { print "…and more."; exit } print ""; print; total += length($0) + 2 }
  ' > "$1"
}

# After a release, the changelog's Unreleased section becomes that release's
# section and a new, empty Unreleased starts above it, so the next release
# lists only its own changes. $1 is the new heading, such as "v0.8 build 35 · 2026-12-08".
roll_changelog() {
  awk -v heading="$1" '
    !done && /^## Unreleased/ { print "## Unreleased"; print ""; print "## " heading; done = 1; next }
    { print }
  ' "$CHANGELOG" > "$CHANGELOG.tmp" && mv "$CHANGELOG.tmp" "$CHANGELOG"
}

# API key: ~/.appstoreconnect/api_key.env, kept out of git, holds
#   ASC_KEY_ID=ABC123DEFG
#   ASC_ISSUER_ID=12345678-aaaa-bbbb-cccc-1234567890ab
# and the key itself is ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8,
# as downloaded from App Store Connect ▸ Users and Access ▸ Integrations.
# One key works for every app on the team. ASC_KEY_PATH, ASC_KEY_ID and
# ASC_ISSUER_ID in the environment use a different key for one run.
typeset -a auth_args
auth_args=()
asc_config="$HOME/.appstoreconnect/api_key.env"
if [[ -n "${ASC_KEY_PATH:-}${ASC_KEY_ID:-}${ASC_ISSUER_ID:-}" ]]; then
  # Half a key is worse than none: say so, rather than quietly using another login.
  [[ -n "${ASC_KEY_PATH:-}" && -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]] \
    || die "Set all three of ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID, or none of them."
  asc_key="$ASC_KEY_PATH"
elif [[ -f "$asc_config" ]]; then
  source "$asc_config"
  asc_key="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID:?ASC_KEY_ID missing from $asc_config}.p8"
  : "${ASC_ISSUER_ID:?ASC_ISSUER_ID missing from $asc_config}"
fi
if [[ -n "${asc_key:-}" ]]; then
  [[ -f "$asc_key" ]] || die "API key file not found: $asc_key"
  auth_args=(-authenticationKeyPath "$asc_key" -authenticationKeyID "$ASC_KEY_ID"
             -authenticationKeyIssuerID "$ASC_ISSUER_ID")
  echo "Signing and uploading with App Store Connect API key $ASC_KEY_ID."
else
  echo "No API key set up ($asc_config); using the Apple account signed in to Xcode."
fi

version=$current_version
if (( dry_run )); then
  build=$current_build
  [[ -n "$new_version" ]] && version=$new_version
  echo "Dry run: archiving $APP_NAME $version ($build) for ${platforms[*]}. Nothing is changed or uploaded."
else
  if [[ -n $new_build ]]; then
    (( new_build > current_build )) || die "--build $new_build isn't above the project's build number ($current_build)."
    build=$new_build
  else
    build=$((current_build + 1))
  fi
  confirm_schema
  # Only lines holding the app's current numbers change, so a test target
  # with its own numbers keeps them.
  sed -i '' -E "s/CURRENT_PROJECT_VERSION = $current_build;/CURRENT_PROJECT_VERSION = $build;/" "$PBXPROJ"
  if git diff --quiet -- "$PBXPROJ"; then
    die "Couldn't find 'CURRENT_PROJECT_VERSION = $current_build;' in $PBXPROJ to raise it (is it set in an .xcconfig?)."
  fi
  if [[ -n "$new_version" ]]; then
    sed -i '' -E "s/MARKETING_VERSION = ${current_version//./\\.};/MARKETING_VERSION = $new_version;/" "$PBXPROJ"
    version=$new_version
  fi
  echo "Releasing $APP_NAME $version ($build) for ${platforms[*]}."
fi

# Put the project back if anything below fails, so a failed run leaves no
# half-made bump behind.
uploaded=0
restore_project() {
  if (( ! dry_run && ! uploaded )); then
    git checkout -- "$PBXPROJ"
    echo "Release failed; build number left at $current_build." >&2
  fi
}
trap restore_project EXIT

if (( ${#TEST_COMMAND} > 0 )); then
  echo "==> Running tests: ${TEST_COMMAND[*]}"
  "${TEST_COMMAND[@]}"
else
  echo "==> No TEST_COMMAND in release.conf; skipping tests."
fi

out="build/release/$version-$build"
rm -rf "$out"
mkdir -p "$out"

destination=$( (( dry_run )) && echo export || echo upload)
cat > "$out/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$destination</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
PLIST

typeset -a version_override
version_override=()
[[ -n $new_version ]] && version_override=(MARKETING_VERSION="$version")

for platform in "${platforms[@]}"; do
  archive="$out/$SCHEME-$platform.xcarchive"
  echo "==> Archiving for $platform"
  xcodebuild archive -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    -destination "generic/platform=$platform" -archivePath "$archive" \
    -allowProvisioningUpdates "${auth_args[@]}" -quiet \
    "${version_override[@]}" CURRENT_PROJECT_VERSION="$build"

  # App Store Connect sometimes answers with a 500 for a minute or two; the
  # archive is fine, so try again. A login or signing problem isn't retried.
  log="$out/export-$platform.log"
  for attempt in 1 2 3; do
    note=""; (( attempt == 1 )) || note=" (try $attempt of 3)"
    if (( dry_run )); then
      echo "==> Checking that the $platform archive can be signed for App Store Connect"
    else
      echo "==> Uploading $platform to App Store Connect$note"
    fi
    if xcodebuild -exportArchive -archivePath "$archive" -exportPath "$out/export-$platform" \
         -exportOptionsPlist "$out/ExportOptions.plist" -allowProvisioningUpdates "${auth_args[@]}" \
         -quiet > "$log" 2>&1; then
      break
    fi
    cat "$log" >&2
    if (( dry_run )) || ! grep -qE "status code: 5[0-9]{2}|Internal Server Error|Service Unavailable" "$log"; then
      die "$platform export failed (see above; log in $log)."
    fi
    (( attempt < 3 )) || die "Couldn't upload $platform after 3 tries. If App Store Connect is having trouble (developer.apple.com/system-status), run this again later."
    echo "App Store Connect had a hiccup; trying again in 60 seconds." >&2
    sleep 60
  done
done

notes="$out/WhatToTest.txt"
if (( dry_run )); then
  if write_what_to_test "$notes"; then
    echo "What to Test would be set to ($notes):"
    sed 's/^/  /' "$notes"
  else
    echo "The changelog's Unreleased section is empty, so What to Test would be left blank."
  fi
  echo "Done. Archives and signed exports are in $APP_DIR/$out; nothing was uploaded."
  exit 0
fi
uploaded=1

# Fill in What to Test once App Store Connect lists the new builds (a few
# minutes after upload). It runs in the background so this script can finish;
# a notification says how it went, and the log is kept with the release.
if [[ -n "${asc_key:-}" ]] && write_what_to_test "$notes"; then
  typeset -a api_platforms
  api_platforms=()
  for platform in "${platforms[@]}"; do
    [[ $platform == macOS ]] && api_platforms+=(MAC_OS) || api_platforms+=(IOS)
  done
  notes_log="$out/what-to-test.log"
  LOG="$notes_log" BUILD="$build" TITLE="$APP_NAME TestFlight" nohup zsh -c '
    if swift "$@" >"$LOG" 2>&1; then
      message="What to Test is filled in for build $BUILD."
    else
      message="Couldn’t fill in What to Test for build $BUILD. See $LOG"
    fi
    osascript -e "display notification \"$message\" with title \"$TITLE\""
  ' _ "$NOTES_HELPER" set "$BUNDLE_ID" "$version" "$build" "$notes" "${api_platforms[@]}" </dev/null >/dev/null 2>&1 &!
  echo "What to Test will be filled in from the changelog once App Store Connect lists the"
  echo "builds (usually within a few minutes); a notification says when. Log: $APP_DIR/$notes_log"
elif [[ -z "${asc_key:-}" ]]; then
  echo "What to Test isn't filled in automatically without an App Store Connect API key."
fi

roll_changelog "v$version build $build · $(date +%F)"
git add "$PBXPROJ" "$CHANGELOG"
git commit -q -m "Release build $build ($version) to TestFlight"
echo
echo "Uploaded $APP_NAME $version ($build) for ${platforms[*]}."
echo "App Store Connect emails you when processing finishes (10-30 minutes);"
echo "then add the build to a TestFlight group if it isn't added automatically."
if git push -q origin HEAD; then
  echo "Pushed the release commit to GitHub."
else
  echo "Couldn't push the release commit; push it with: git push"
fi
