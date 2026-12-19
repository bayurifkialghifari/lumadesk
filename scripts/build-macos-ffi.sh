#!/usr/bin/env bash
# Builds the Rust core for Apple Silicon and refreshes the MuMoDeskCore Swift package:
#   macos/MuMoDeskCore/MuMoDeskCoreFFI.xcframework   (static library + C headers)
#   macos/MuMoDeskCore/Sources/MuMoDeskCore/*.swift    (UniFFI Swift bindings)
# Both are generated and git-ignored. Usage: scripts/build-macos-ffi.sh [--debug]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="aarch64-apple-darwin"
profile="release"
cargo_profile=(--release)
if [[ "${1:-}" == "--debug" ]]; then
  profile="debug"
  cargo_profile=()
fi

package="$root/macos/MuMoDeskCore"
library="$root/target/$target/$profile/liblumadesk_ffi.a"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cd "$root"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --locked -p lumadesk-ffi --lib --target "$target" ${cargo_profile[@]+"${cargo_profile[@]}"}
# The bindgen binary runs on this Mac, so it is built for the host, not $target.
cargo run --locked -q -p lumadesk-ffi --features cli --bin uniffi-bindgen -- \
  generate --library "$library" --language swift --out-dir "$work/generated"

mkdir -p "$work/headers"
cp "$work"/generated/*.h "$work/headers/"
cat "$work"/generated/*.modulemap > "$work/headers/module.modulemap"

rm -rf "$package/MuMoDeskCoreFFI.xcframework" "$package/Sources/MuMoDeskCore"
mkdir -p "$package/Sources/MuMoDeskCore"
cp "$work"/generated/*.swift "$package/Sources/MuMoDeskCore/"
xcodebuild -create-xcframework \
  -library "$library" \
  -headers "$work/headers" \
  -output "$package/MuMoDeskCoreFFI.xcframework" >/dev/null

echo "MuMoDeskCore updated ($profile): $(du -sh "$package/MuMoDeskCoreFFI.xcframework" | cut -f1) xcframework"
