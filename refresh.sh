#!/usr/bin/env bash
# refresh.sh — back-compat wrapper. Workspace cleaning now lives in
# build.sh; this preserves the old "./refresh.sh = wipe work/ and out/"
# behaviour for anything still calling it by name.
#
# Note: the old build.sh invoked this as "./refresh.sh -j". The -j was
# always meaningless (refresh.sh took no arguments), and build.sh now
# rejects unknown flags, so a stray -j errors there instead of being
# silently dropped.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
exec "$SCRIPT_DIR/build.sh" --clean-only "$@"
