#!/usr/bin/env bash
# build.sh — build the AcreetionOS Server ISO
#
# why this is not just two chained lines: mkarchiso leaves work/ root-owned, so
# the cleanup has to run whether the build passed or failed. But the cleanup was
# the last command, so `sudo rm -rf ./work` always returned 0 and the script
# reported success for a failed build. Capture mkarchiso's status, clean up,
# then exit with that status.
set -uo pipefail

rc=0
./refresh.sh -j && ./mkarchiso.sh || rc=$?

sudo rm -rf ./work

exit "$rc"
