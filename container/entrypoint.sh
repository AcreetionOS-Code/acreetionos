#!/usr/bin/env bash
# AcreetionOS builder container entrypoint.
#
# Two roles, same image:
#   build   - compile the C wrapper (via distcc when DISTCC_HOSTS is set) and
#             run build.sh inside the bind-mounted workspace
#   distccd - run the distcc daemon on the host network
#
# why one image for both: each server already has to carry the builder image;
# switching roles is a command, not another build.
#
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail

case "${1:-build}" in
  distccd)
    shift
    # why: distccd drops privileges on its own; 'nobody' exists in the
    # archlinux base image so we don't need a dedicated account baked in.
    # --no-detach keeps the container's PID 1 in the foreground for docker.
    exec distccd --daemon --no-detach --verbose --user nobody "$@"
    ;;
  build)
    shift
    # why: allow the caller (distcc-route.sh) to run an explicit command in
    # the same environment, e.g. for smoke tests or a specific build step.
    if [[ $# -gt 0 ]]; then
      exec "$@"
    fi

    # why: build.sh and its helpers were written for the host and call sudo;
    # the container is already root. Strip the prefix from the synced copy
    # instead of installing sudo just to make it a no-op.
    # Same approach as podman/podman_build_script.sh.
    sed -i -E 's/(^|[^[:alnum:]_])sudo[[:space:]]+/\1/g' \
      build.sh mkarchiso.sh refresh.sh umount.sh 2>/dev/null || true
    chmod +x ./*.sh 2>/dev/null || true

    # why: the C wrapper compile is the only step distcc can help with.
    # squashfs/xorriso work inside mkarchiso stays local to this container.
    # MAKE_JOBS is the sum of slots across healthy servers, set by the router.
    if [[ -f Makefile ]]; then
      echo "==> [container] make -j${MAKE_JOBS:-$(nproc)} CC=\"distcc gcc\" (DISTCC_HOSTS=${DISTCC_HOSTS:-unset})"
      make -j"${MAKE_JOBS:-$(nproc)}" CC="distcc gcc"
    fi

    exec bash ./build.sh
    ;;
  *)
    exec "$@"
    ;;
esac
