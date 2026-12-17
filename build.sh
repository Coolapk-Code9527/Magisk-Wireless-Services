#!/bin/sh
# Build Magisk module zips into dist/. Usage: ./build.sh [ftp|http|adb]
# Whitelist packaging: only listed files enter the zip, never runtime state.
set -eu
cd "$(dirname "$0")"
mkdir -p dist

build_one() {
    _dir=$1
    _id=$(sed -n 's/^id=//p' "$_dir/module.prop" | head -n 1)
    _ver=$(sed -n 's/^version=//p' "$_dir/module.prop" | head -n 1)
    [ -n "$_id" ] && [ -n "$_ver" ] || { echo "missing id/version in $_dir/module.prop" >&2; exit 1; }
    _files="module.prop config.sh service.sh action.sh customize.sh uninstall.sh README.md update.json META-INF/com/google/android/update-binary META-INF/com/google/android/updater-script"
    [ "$_dir" = http ] && _files="$_files index.html"
    for _f in $_files; do
        [ -f "$_dir/$_f" ] || { echo "missing $_dir/$_f" >&2; exit 1; }
    done
    for _s in "$_dir"/*.sh; do sh -n "$_s"; done
    if command -v shellcheck >/dev/null 2>&1; then
        shellcheck -s sh "$_dir"/*.sh
    fi
    chmod 755 "$_dir/META-INF/com/google/android/update-binary" "$_dir"/*.sh
    _out="dist/${_id}-${_ver}.zip"
    rm -f "$_out"
    # shellcheck disable=SC2086 # intentional word splitting of file list
    (cd "$_dir" && zip -q "../$_out" $_files)
    echo "built $_out"
    unzip -l "$_out" | tail -n 3
}

case "${1:-all}" in
    ftp|http|adb) build_one "$1" ;;
    all) build_one ftp; build_one http; build_one adb ;;
    *) echo "usage: $0 [ftp|http|adb]" >&2; exit 1 ;;
esac
