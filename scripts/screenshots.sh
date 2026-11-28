#!/usr/bin/env bash
# App Store screenshots (iPhone 6.9" and iPad 13", the two sizes App Store Connect requires), iPhone Duo screenshots
# (cover screen, inner screen open flat, half folded) and the README's smaller copies, from the app's demo mode (sample
# stations around Rennes) on fresh simulators. No CarPlay: the iOS 27 simulators have no CarPlay screen anymore.
#
#   scripts/screenshots.sh
#   IPHONE="iPhone 18 Pro Max" IPAD="iPad Pro 13-inch (M4)" scripts/screenshots.sh   # other device types
#
# Needs Xcode, XcodeGen and Python 3 with Pillow (pip install pillow). The iPhone Duo ones also need the iOS 27.1
# simulator runtime (xcodebuild -downloadPlatform iOS) and duoctl, which folds the simulator
# (github.com/skarol/duoctl); without them they are skipped. The Screenshots workflow runs it.
set -Eeuo pipefail
cd "$(dirname "$0")/.."

# In CI, a failure names its command and the app's latest crash, as annotations (the logs are not always at hand).
on_error() {
  local status=$? line=$1 command=$2 report
  [ -n "${GITHUB_ACTIONS:-}" ] || return 0
  echo "::error title=screenshots.sh::line $line exited with $status: $command"
  report=$(find "$HOME/Library/Logs/DiagnosticReports" -name 'Carburants*' -newer project.yml 2>/dev/null | tail -1)
  if [ -n "$report" ]; then
    summary=$(grep -E '"exception"|"type"|"signal"|"codes"|"symbol"|"termination"|"indicator"' "$report" | head -40)
    echo "::error title=Carburants crash::${summary//$'\n'/%0A}"
  fi
}
trap 'on_error $LINENO "$BASH_COMMAND"' ERR

# runtime_for <device type>: the newest available iOS runtime that runs that device type and the app (no older than
# the deployment target), preferably no newer than the selected Xcode's SDK: the image's newest runtime can be a beta
# that does not boot (iOS 27.2, "Malformed bundle"). Empty when there is none; the candidates go to stderr.
MIN_IOS=$(sed -n 's/^ *iOS: "\([0-9.]*\)"/\1/p' project.yml | head -1)
runtime_for() {
  xcrun simctl list runtimes -j | python3 -c '
import json, re, sys
device, minimum, sdk = sys.argv[1], sys.argv[2], sys.argv[3]
def version(text):
    return tuple(int(n) for n in text.split(".")[:2])
candidates = {}
for r in json.load(sys.stdin)["runtimes"]:
    # Major and minor only: identifiers can carry a suffix (iOS-27-2-24B8117, a beta build).
    m = re.search(r"SimRuntime\.iOS-(\d+)-(\d+)", r["identifier"])
    if not (m and r.get("isAvailable")):
        continue
    if device in {t["name"] for t in r.get("supportedDeviceTypes", [])}:
        candidates[r["identifier"]] = tuple(int(n) for n in m.groups())
print(f"{device}: {sorted(candidates.values())} (iOS {minimum} to {sdk})", file=sys.stderr)
ok = [i for i, v in candidates.items() if v >= version(minimum)]
within = [i for i in ok if candidates[i] <= version(sdk)]
pick = within or ok
print(max(pick, key=candidates.get) if pick else "")' "$1" "$MIN_IOS" "$(xcrun --sdk iphonesimulator --show-sdk-version)"
}

# iPhone 17 Pro Max (6.9", the App Store size): the iPhone 18 Pro Max only runs on iOS 27.0, below the deployment
# target, and on the 27.2 beta runtime, whose simulators refuse simctl spawn (SimLaunchHostService error 3).
IPHONE="${IPHONE:-iPhone 17 Pro Max}"
IPAD="${IPAD:-iPad Pro 13-inch (M5)}"
DELAY="${DELAY:-10}"
BUNDLE=me.jstephan.carburants
OUT=appstore/screenshots

# APP=path/to/Carburants.app uses that build (the Screenshots workflow builds once, on Xcode 27, for every job).
app="${APP:-}"
if [ -z "$app" ]; then
  [ -d Carburants.xcodeproj ] || xcodegen --quiet
  derived=build/screenshots
  # Signed to run locally. Its errors as annotations in CI.
  mkdir -p build
  if ! xcodebuild build -quiet -project Carburants.xcodeproj -scheme Carburants -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= >build/screenshots-build.log 2>&1; then
    cat build/screenshots-build.log
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
      errors=$(grep -E "error|requires|Signing" build/screenshots-build.log | head -20)
      echo "::error title=xcodebuild::${errors//$'\n'/%0A}"
    fi
    exit 1
  fi
  app="$derived/Build/Products/Debug-iphonesimulator/Carburants.app"
fi

# shoot <device type> <folder> <screen:appearance>...
shoot() {
  local type="$1" dir="$OUT/$2"
  shift 2
  local udid
  local runtime
  runtime=$(runtime_for "$type")
  if [ -z "$runtime" ]; then
    echo "::error title=Screenshots::no iOS $MIN_IOS or later runtime for $type"
    return 1
  fi
  udid=$(xcrun simctl create "Carburants screenshots" "$type" "$runtime")
  trap 'xcrun simctl delete "$udid" >/dev/null 2>&1 || true' RETURN
  # System in French (status bar date on iPad, system sheets), then boot again for it to apply.
  prepare "$udid" "$dir"

  local n=1 shot screen appearance file
  for shot in "$@"; do
    screen="${shot%%:*}"
    appearance="${shot##*:}"
    xcrun simctl ui "$udid" appearance "$appearance"
    launch "$udid" "$screen"
    # Map tiles come from Apple's servers: the first launch takes longer.
    sleep $((n == 1 ? DELAY * 2 : DELAY))
    file=$(printf '%s/%02d-%s-%s.png' "$dir" "$n" "$screen" "$appearance")
    snap "$udid" "$file" "$screen"
    echo "$file"
    n=$((n + 1))
  done
}

# boot <udid>: boots it and waits until it is ready, at most BOOT_TIMEOUT seconds a try: the iOS 27.2 simulator at
# times never finishes booting (simctl bootstatus then waits forever). Shut down and booted again, a few times.
BOOT_TIMEOUT="${BOOT_TIMEOUT:-300}"
boot() {
  local attempt udid="$1"
  for attempt in 1 2 3; do
    (trap - ERR; xcrun simctl boot "$udid" 2>/dev/null) || true
    if (trap - ERR; perl -e 'alarm shift; exec @ARGV' "$BOOT_TIMEOUT" xcrun simctl bootstatus "$udid" -b >/dev/null); then
      return 0
    fi
    echo "$udid not ready after $BOOT_TIMEOUT s ($attempt), shut down and booted again"
    (trap - ERR; xcrun simctl shutdown "$udid" 2>/dev/null) || true
  done
  echo "::error title=Screenshots::$udid did not boot"
  return 1
}

# prepare <udid> <folder>: French system (status bar date, system sheets), 9:41 status bar, the app installed.
prepare() {
  local udid="$1" dir="$2"
  boot "$udid"
  # Right after the boot, the system may refuse it for a moment (simctl exits with 149).
  retry xcrun simctl spawn "$udid" defaults write -g AppleLanguages -array fr-FR
  retry xcrun simctl spawn "$udid" defaults write -g AppleLocale fr_FR
  # Booted again for the language to apply.
  xcrun simctl shutdown "$udid"
  boot "$udid"
  xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
  xcrun simctl install "$udid" "$app"
  # No location prompt over the screenshots, whatever asks for the position.
  retry xcrun simctl privacy "$udid" grant location "$BUNDLE"
  rm -rf "$dir"
  mkdir -p "$dir"
}

# launch <udid> <screen> [arguments...]: the app again, in demo mode on that screen. Right after a boot or a fold,
# the system may refuse to open apps for a moment (simctl exits with 149): tried again a few times.
launch() {
  local attempt udid="$1" screen="$2"
  shift 2
  xcrun simctl terminate "$udid" "$BUNDLE" >/dev/null 2>&1 || true
  for attempt in 1 2 3 4 5; do
    # The iOS 27.2 simulator sometimes shuts itself down after a failed launch: booted again before the next try.
    if ! xcrun simctl list devices booted | grep -q "$udid"; then
      echo "$udid shut down, booting it again"
      boot "$udid"
    fi
    if xcrun simctl launch "$udid" "$BUNDLE" -demo YES -demoScreen "$screen" -AppleLanguages '(fr)' -AppleLocale fr_FR \
      "$@" >/dev/null; then
      return 0
    fi
    echo "Launch $attempt refused on $udid ($screen), trying again"
    sleep 5
  done
  return 1
}

# snap <udid> <file> <screen>: the screenshot. The iOS 27.2 simulator (when the image has no 27.1 runtime) sometimes
# times out on it ("Timeout waiting for screen surfaces", exit 60) or shuts down: the device is booted again if
# needed, the screen opened again, and the screenshot tried again, a few times.
snap() {
  local attempt udid="$1" file="$2" screen="$3"
  for attempt in 1 2 3; do
    if (trap - ERR; xcrun simctl io "$udid" screenshot --type=png "$file" >/dev/null); then
      return 0
    fi
    [ "$attempt" -lt 3 ] || return 1
    echo "Screenshot $attempt failed on $udid ($screen), trying again"
    if ! xcrun simctl list devices booted | grep -q "$udid"; then
      boot "$udid"
    fi
    launch "$udid" "$screen"
    sleep "$DELAY"
  done
}

# retry <command...>: duoctl sometimes fails to reach the simulator right after a fold; tried again a few times.
retry() {
  local attempt
  for attempt in 1 2 3 4; do
    if (trap - ERR; "$@"); then return 0; fi
    echo "$* failed ($attempt), trying again"
    sleep 10
  done
  "$@"
}

# iPhone Duo: closed (cover screen), open flat (inner screen, side panel), half folded (list and map on either side
# of the fold). duoctl screenshots the screen in use.
shoot_duo() {
  local dir="$OUT/iphone-duo.new" udid runtime
  runtime=$(runtime_for "iPhone Duo")
  if [ -z "$runtime" ] || ! command -v duoctl >/dev/null; then
    echo "No iPhone Duo runtime or no duoctl: no iPhone Duo screenshots"
    return 0
  fi
  udid=$(xcrun simctl create "Carburants screenshots Duo" "iPhone Duo" "$runtime")
  trap 'xcrun simctl delete "$udid" >/dev/null 2>&1 || true' RETURN
  prepare "$udid" "$dir"
  export DUOCTL_UDID="$udid"
  xcrun simctl ui "$udid" appearance light

  retry duoctl close
  launch "$udid" list
  sleep $((DELAY * 2))
  duoctl screenshot "$dir/01-cover.png"
  retry duoctl open --duration 1
  sleep "$DELAY"
  duoctl screenshot "$dir/02-open.png"
  # The inner screen stays in landscape, fold down the middle: list on one half, map on the other, held as a
  # book (90°) or set on a table opened wider (120°).
  retry duoctl half --duration 1
  sleep "$DELAY"
  duoctl screenshot "$dir/03-half-book.png"
  retry duoctl hinge 120 --duration 1
  sleep "$DELAY"
  duoctl screenshot "$dir/04-half-tabletop.png"
  # Taken aside, the previous ones replaced only once all four are there.
  rm -rf "$OUT/iphone-duo"
  mv "$dir" "$OUT/iphone-duo"
  ls "$OUT/iphone-duo"/*.png
}

# ONLY="iphone ipad duo" (any of them, or build) takes just those; all by default.
only="${ONLY:-iphone ipad duo}"
for part in ${only//,/ }; do
  case "$part" in
    build) exit 0 ;;
    iphone) shoot "$IPHONE" iphone-6.9 list:light detail:light fuels:light list:dark detail:dark ;;
    ipad) shoot "$IPAD" ipad-13 list:light detail:light list:dark ;;
    # duoctl drives private simulator interfaces and fails at times: in a process of its own, so that a failure
    # keeps the previous iPhone Duo screenshots without losing the others.
    duo)
      if [ -n "${DUO_ONLY:-}" ]; then
        shoot_duo
      elif ! APP="$app" ONLY=duo DUO_ONLY=1 scripts/screenshots.sh; then
        rm -rf "$OUT/iphone-duo.new"
        echo "::warning title=iPhone Duo screenshots::duoctl failed, previous ones kept"
      fi
      ;;
    *) echo "Unknown ONLY part: $part" >&2; exit 2 ;;
  esac
done

[ -n "${DUO_ONLY:-}" ] || python3 scripts/screenshots_post.py "$OUT" screenshots
