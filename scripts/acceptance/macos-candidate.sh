#!/usr/bin/env bash
# Exercise the Finder install and the portable update payload in a private Applications folder.
set -euo pipefail
shopt -s nullglob
[[ $# == 1 && -f "$1" ]]
version="$(tr -d '[:space:]' < VERSION)"
zip="dist/fulcrum-$version-macos-arm64.zip"
work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/fulcrum-install.XXXXXX")"
mount="$work/mount"
cleanup() {
  if mount | grep -Fq " on $mount ("; then hdiutil detach "$mount" -quiet || return 1; fi
  rm -rf "$work"
}
trap cleanup EXIT
mkdir "$mount" "$work/Applications"
app="$work/Applications/fulcrum.app"
install_dmg() {
  hdiutil attach "$1" -readonly -nobrowse -mountpoint "$mount" -quiet
  local bundles=("$mount"/*.app)
  [[ ${#bundles[@]} == 1 && ! -e "$app" ]]
  ditto "${bundles[0]}" "$app"
  hdiutil detach "$mount" -quiet
}
verify_install() {
  [[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "$1" ]]
  codesign --verify --deep --strict "$app"
  local exe
  exe="$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")"
  FULCRUM_TEST_PROFILE="$work/$2" bash scripts/e2e/e2e-macos.sh "$app/Contents/MacOS/$exe" "$3"
  echo "PASS: $1 installed launch ($2, $3)"
}
shasum -a 256 "$1" "$zip" > "$work/checksums"
cat "$work/checksums"
install_dmg "$1"
verify_install "$version" clean --full
mv "$app" "$work/clean.app"

curl -fsSL --retry 4 --max-time 300 -o "$work/old.dmg" \
  https://github.com/turlamai-labs/fulcrum/releases/download/v0.21.1/fulcrum-0.21.1-macos-arm64.dmg
echo "87c901673934743639e4adbccd690d122a5312d6a7e9fab8d9ea4831b23c9553  $work/old.dmg" | shasum -a 256 -c -
install_dmg "$work/old.dmg"
verify_install 0.21.1 upgrade --baseline
ditto -x -k "$zip" "$work/staged"
updates=("$work/staged"/*.app)
[[ ${#updates[@]} == 1 ]]
codesign --verify --deep --strict "${updates[0]}"
mv "$app" "$work/backup.app"
mv "${updates[0]}" "$app"
verify_install "$version" upgrade --full
# A damaged copy must fail validation. Restore and launch the saved baseline.
exe="$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")"
printf 'damage' >> "$app/Contents/MacOS/$exe"
if codesign --verify --deep --strict "$app" 2>/dev/null; then
  echo "Damaged installation passed signature verification" >&2
  exit 1
fi
mv "$app" "$work/rejected.app"
mv "$work/backup.app" "$app"
verify_install 0.21.1 upgrade --baseline
shasum -a 256 -c "$work/checksums"
echo "PASS: macOS clean install, ZIP upgrade, damage detection and baseline restore"
