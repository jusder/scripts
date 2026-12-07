#!/usr/bin/env zsh
# Capture App Store screenshots for any iOS app that has a screenshots.conf.
#
# The app supplies two things:
#   1. A "screenshot mode": launch arguments that load demo data and open one
#      screen (see LAUNCH_ARGS below).
#   2. screenshots.conf at the repo root, describing the project, devices and
#      screens. Run with --example to print a starter file.
#
# Finished images go to <repo>/AppStoreScreenshots/<device folder>/ by default.
# Raw simulator captures go to <repo>/.derivedData/screenshots/raw/ (ignored).
setopt err_exit no_unset pipe_fail

SCRIPT_NAME="${0:A:t}"

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options] [app-folder]

  Builds the app, runs it in each configured simulator, and captures every
  screen listed in the app's screenshots.conf. With no folder, uses the
  current folder (or the nearest parent that has a screenshots.conf).

Options:
  --device <folder>   Only capture this device folder (e.g. iphone-6.3).
                      Can be given more than once.
  --screen <name>     Only capture this screen (e.g. 01-home). Repeatable.
  --out <dir>         Write finished images here instead of AppStoreScreenshots/.
  --skip-build        Reuse the last build.
  --example           Print a starter screenshots.conf and exit.
  -h, --help          Show this help.
EOF
}

example_conf() {
  cat <<'EOF'
# screenshots.conf: read by ~/Coding/scripts/app-screenshots.zsh
# Paths are relative to this file's folder.

PROJECT="MyApp.xcodeproj"          # or WORKSPACE="MyApp.xcworkspace"
SCHEME="MyApp"
BUNDLE_ID="me.jusder.myapp"
# APP_NAME="MyApp"                 # product name if it differs from SCHEME

# Arguments passed to the app on each launch. {screen} and {appearance}
# (light or dark) are filled in for every shot.
LAUNCH_ARGS=(--myapp-screenshots --myapp-screenshot-screen "{screen}")

# "Simulator name|output folder|width x height". Apple currently requires
# one iPhone size and, for iPad apps, the 13-inch size.
DEVICES=(
  "iPhone 17 Pro|iphone-6.3|1206x2622"
  # "iPad Pro 13-inch (M5)|ipad-13|2064x2752"
)

# "file name:screen[:dark]". Light mode unless :dark is given.
SCREENS=(
  "01-home:home"
  "02-detail:detail"
  # "03-home-dark:home:dark"
)

# Optional
# PERMISSIONS=(location photos)    # granted with simctl privacy before launch
# WAIT_SECONDS=6                   # pause after launch before capturing
# CLEAN_INSTALL=1                  # uninstall first so no old data leaks in
EOF
}

APP_DIR=""
OUT_OVERRIDE=""
SKIP_BUILD=0
typeset -a ONLY_DEVICES ONLY_SCREENS
ONLY_DEVICES=()
ONLY_SCREENS=()

while (( $# > 0 )); do
  case "$1" in
    --device) ONLY_DEVICES+=("${2:?--device needs a folder name}"); shift 2 ;;
    --screen) ONLY_SCREENS+=("${2:?--screen needs a screen name}"); shift 2 ;;
    --out) OUT_OVERRIDE="${2:?--out needs a folder}"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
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
  while [[ "$dir" != "/" && ! -f "$dir/screenshots.conf" ]]; do
    dir="${dir:h}"
  done
  APP_DIR="$dir"
fi

CONF="$APP_DIR/screenshots.conf"
if [[ ! -f "$CONF" ]]; then
  echo "Error: no screenshots.conf found${APP_DIR:+ in $APP_DIR}." >&2
  echo "Run '$SCRIPT_NAME --example > screenshots.conf' in the app's repo to start one." >&2
  exit 1
fi

# Defaults, then the app's settings.
PROJECT="" WORKSPACE="" SCHEME="" BUNDLE_ID="" APP_NAME=""
CONFIGURATION="Debug"
WAIT_SECONDS=6
CLEAN_INSTALL=1
typeset -a LAUNCH_ARGS DEVICES SCREENS PERMISSIONS
LAUNCH_ARGS=()
DEVICES=()
SCREENS=()
PERMISSIONS=()
source "$CONF"

for required in SCHEME BUNDLE_ID; do
  if [[ -z "${(P)required}" ]]; then
    echo "Error: $CONF must set $required." >&2
    exit 1
  fi
done
if [[ -z "$PROJECT" && -z "$WORKSPACE" ]]; then
  echo "Error: $CONF must set PROJECT or WORKSPACE." >&2
  exit 1
fi
if (( ${#DEVICES} == 0 || ${#SCREENS} == 0 )); then
  echo "Error: $CONF must list at least one entry in DEVICES and SCREENS." >&2
  exit 1
fi

APP_NAME="${APP_NAME:-$SCHEME}"
OUTPUT_DIR="${OUT_OVERRIDE:-$APP_DIR/AppStoreScreenshots}"
OUTPUT_DIR="${OUTPUT_DIR:A}"
DERIVED_DATA="$APP_DIR/.derivedData/screenshots"
RAW_DIR="$DERIVED_DATA/raw"

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# --- Build -------------------------------------------------------------------

APP_PATH="$DERIVED_DATA/Build/Products/${CONFIGURATION}-iphonesimulator/$APP_NAME.app"

if (( ! SKIP_BUILD )); then
  typeset -a container
  if [[ -n "$WORKSPACE" ]]; then
    container=(-workspace "$APP_DIR/$WORKSPACE")
  else
    container=(-project "$APP_DIR/$PROJECT")
  fi
  echo "Building $SCHEME..."
  xcodebuild "${container[@]}" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -destination "generic/platform=iOS Simulator" \
    -derivedDataPath "$DERIVED_DATA" \
    -quiet \
    build
fi

if [[ ! -d "$APP_PATH" ]]; then
  echo "Error: built app not found at $APP_PATH." >&2
  echo "If the product name differs from the scheme, set APP_NAME in screenshots.conf." >&2
  exit 1
fi

# --- Simulator helpers -------------------------------------------------------

device_udid() {
  xcrun simctl list devices available \
    | grep -F "    $1 (" \
    | head -n 1 \
    | grep -oE '[A-F0-9]{8}(-[A-F0-9]{4}){3}-[A-F0-9]{12}' \
    | head -n 1
}

# Simulators we changed, so we can put their appearance and status bar back.
typeset -A ORIGINAL_APPEARANCE
restore_simulators() {
  local udid
  for udid in "${(@k)ORIGINAL_APPEARANCE}"; do
    xcrun simctl status_bar "$udid" clear >/dev/null 2>&1 || true
    xcrun simctl ui "$udid" appearance "${ORIGINAL_APPEARANCE[$udid]}" >/dev/null 2>&1 || true
  done
}
trap restore_simulators EXIT

wanted() {
  # wanted <value> <filter...>: true when no filter is given or value is listed.
  local value="$1"; shift
  (( $# == 0 )) && return 0
  (( ${@[(Ie)$value]} ))
}

# --- Capture -----------------------------------------------------------------

# Status bar clock: 9:41 on Jan 13 (the iPad shows the date too), in the
# Mac's timezone so the simulator displays exactly 9:41. simctl only accepts
# ISO 8601 with milliseconds, e.g. 2026-01-13T09:41:00.000-07:00.
tz_offset="$(date -j -f '%Y-%m-%d %H:%M' '2026-01-13 09:41' +%z)"
STATUS_BAR_TIME="2026-01-13T09:41:00.000${tz_offset[1,3]}:${tz_offset[4,5]}"

typeset -a written
written=()

for device in "${DEVICES[@]}"; do
  IFS='|' read -r device_name folder size <<< "$device"
  wanted "$folder" "${ONLY_DEVICES[@]}" || continue
  width="${size%x*}"
  height="${size#*x}"

  udid="$(device_udid "$device_name")"
  if [[ -z "$udid" ]]; then
    echo "Error: no available simulator named '$device_name'." >&2
    echo "Installed simulators:" >&2
    xcrun simctl list devices available >&2
    exit 1
  fi

  echo "\n== $device_name → $folder ($width x $height)"
  final_dir="$OUTPUT_DIR/$folder"
  raw_dir="$RAW_DIR/$folder"
  mkdir -p "$final_dir" "$raw_dir"

  # Restart so no other app is in front: launching over one adds a
  # "◀ Other App" back link to the status bar.
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl boot "$udid" >/dev/null 2>&1 || true
  xcrun simctl bootstatus "$udid" -b >/dev/null
  ORIGINAL_APPEARANCE[$udid]="$(xcrun simctl ui "$udid" appearance 2>/dev/null || echo light)"
  xcrun simctl status_bar "$udid" override \
    --time "$STATUS_BAR_TIME" --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState discharging --batteryLevel 100

  if (( CLEAN_INSTALL )); then
    xcrun simctl uninstall "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
  fi
  xcrun simctl install "$udid" "$APP_PATH"
  for permission in "${PERMISSIONS[@]}"; do
    xcrun simctl privacy "$udid" grant "$permission" "$BUNDLE_ID" >/dev/null 2>&1 || true
  done

  for entry in "${SCREENS[@]}"; do
    IFS=: read -r name screen appearance <<< "$entry"
    appearance="${appearance:-light}"
    wanted "$name" "${ONLY_SCREENS[@]}" || continue

    typeset -a args
    args=()
    for arg in "${LAUNCH_ARGS[@]}"; do
      arg="${arg//\{screen\}/$screen}"
      arg="${arg//\{appearance\}/$appearance}"
      args+=("$arg")
    done

    echo "  $name ($screen, $appearance)"
    xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    xcrun simctl ui "$udid" appearance "$appearance"
    xcrun simctl launch "$udid" "$BUNDLE_ID" "${args[@]}" >/dev/null
    sleep "$WAIT_SECONDS"
    xcrun simctl io "$udid" screenshot "$raw_dir/$name.png" >/dev/null 2>&1
    sips -z "$height" "$width" "$raw_dir/$name.png" --out "$final_dir/$name.png" >/dev/null
    written+=("$final_dir/$name.png")
  done

  xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
done

if (( ${#written} == 0 )); then
  echo "Nothing captured: no device or screen matched the filters." >&2
  exit 1
fi

echo "\nWrote ${#written} screenshots under $OUTPUT_DIR"
