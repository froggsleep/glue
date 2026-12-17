#!/bin/sh
# Build the bundled panel engine for this Mac before invoking SwiftPM.
set -eu
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=15.0
export CARGO_TARGET_DIR="$PWD/RustCore/target"
cargo build --manifest-path RustCore/Cargo.toml --release --locked
export GLUE_WITH_RUST=1
if [ "$#" -eq 0 ]; then set -- swift build -c release; fi
exec "$@"
