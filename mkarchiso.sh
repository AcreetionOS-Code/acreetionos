#!/usr/bin/env bash
# mkarchiso.sh — back-compat wrapper (not the vendored ./mkarchiso).
# The mkarchiso invocation now lives in build.sh; this preserves the
# old "build without the pre-clean" behaviour for anything still
# calling it by name. Variant names pass through:
#   ./mkarchiso.sh my-cool-build

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
exec "$SCRIPT_DIR/build.sh" --no-clean "$@"
