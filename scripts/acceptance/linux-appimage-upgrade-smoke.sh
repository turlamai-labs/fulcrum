#!/usr/bin/env bash
set -euo pipefail

arch="${1:?usage: linux-appimage-upgrade-smoke.sh x64|arm64}"
case "$arch" in
  x64) suffix="linux-x86_64.AppImage" ;;
  arm64) suffix="linux-aarch64.AppImage" ;;
  *) echo "unsupported AppImage architecture: $arch" >&2; exit 2 ;;
esac

old_version="0.13.1"
new_version="0.13.2"
candidate="${2:-}"
if [[ -n "$candidate" ]]; then
  old_version=0.21.0
  new_version="$(tr -d '[:space:]' < VERSION)"
fi
work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/fulcrum-appimage-e2e.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fetch_release() {
  local version="$1"
  local filename="fulcrum-${version}-${suffix}"
  local base="https://github.com/turlamai-labs/fulcrum/releases/download/v${version}"
  curl --fail --location --silent --show-error --retry 4 \
    --connect-timeout 15 --max-time 300 "$base/$filename" -o "$work/$filename"
  local expected actual
  if [[ "$version" == 0.21.0 ]]; then
    case "$arch" in
      x64) expected=ace86a8466a790eba5a536e0b9683c01cab38d9faccc1eae756e47cd007242bf ;;
      arm64) expected=7d00c4c8d54b398558aca1f66b812f7ef5ddfb6fb19807c009a7ea96d9c4f6c7 ;;
    esac
  else
    curl --fail --location --silent --show-error --retry 4 \
      --connect-timeout 15 --max-time 60 "$base/$filename.sha256" -o "$work/$filename.sha256"
    expected="$(awk 'NR == 1 { print $1 }' "$work/$filename.sha256")"
  fi
  if [[ ! "$expected" =~ ^[[:xdigit:]]{64}$ ]]; then
    echo "invalid official SHA-256 sidecar for $filename" >&2
    exit 1
  fi
  actual="$(sha256sum "$work/$filename" | awk '{ print $1 }')"
  if [[ "${actual,,}" != "${expected,,}" ]]; then
    echo "SHA-256 mismatch for official release $filename" >&2
    exit 1
  fi
  chmod 755 "$work/$filename"
  printf '%s\n' "$work/$filename"
}

old_app="$(fetch_release "$old_version")"
new_filename="fulcrum-${new_version}-${suffix}"
if [[ -n "$candidate" ]]; then
  [[ "$#" == 2 && "$(basename "$candidate")" == "$new_filename" ]]
  new_app="$work/$new_filename"
  install -m755 "$candidate" "$new_app"
  new_sha="$(sha256sum "$candidate" | awk '{print $1}')"
  echo "Candidate AppImage SHA256 $new_sha"
  (cd "$work" && "$new_app" --appimage-extract >/dev/null)
  dbus-run-session -- bash scripts/e2e/e2e-linux.sh "$work/squashfs-root/AppRun" "$work/squashfs-root/usr/bin/RivetHost"
else
  new_app="$(fetch_release "$new_version")"
  new_sha="$(awk 'NR == 1 { print $1 }' "$work/$new_filename.sha256")"
fi

# Run the real AppImage runtime in extraction mode so hosted CI does not need
# FUSE privileges. xvfb + a private D-Bus session let the new GTK application
# start and survive Rivet's health window; the harness then cleans it up.
APPIMAGE_EXTRACT_AND_RUN=1 xvfb-run -a \
  -s "-screen 0 1280x800x24 -nolisten tcp" \
  dbus-run-session -- timeout 120s \
  .rivet/build/linux/fulcrum-appimage-real-upgrade-test \
  --real-upgrade "$old_app" "$new_app" "$new_sha" "$new_version"

# Exercise failure recovery with a deliberately unlaunchable candidate whose
# digest is still matched exactly by the handoff. This is a test-only stand-in
# for a signed manifest describing a broken release; production always derives
# this digest from the authenticated manifest.
bad_app="$work/fulcrum-${new_version}-corrupt-${suffix}"
cp "$new_app" "$bad_app"
dd if=/dev/zero of="$bad_app" bs=1 count=4 conv=notrunc status=none
bad_sha="$(sha256sum "$bad_app" | awk '{ print $1 }')"
APPIMAGE_EXTRACT_AND_RUN=1 xvfb-run -a \
  -s "-screen 0 1280x800x24 -nolisten tcp" \
  dbus-run-session -- timeout 120s \
  .rivet/build/linux/fulcrum-appimage-real-upgrade-test \
  --real-failed-upgrade "$old_app" "$bad_app" "$bad_sha" "$new_version"
