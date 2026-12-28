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

    # why: build.sh runs as container root, so ../ISO and out/ come out
    # root-owned on the host mount. Hand them back to the invoking user so
    # the ISO is not stuck behind sudo on the server. Don't exec: we need to
    # run the chown after the build. Failed builds still leave root-owned
    # work/ behind; distcc-route.sh's next sync clears the mirror with sudo.
    set +e
    bash ./build.sh
    build_rc=$?
    set -e
    if [[ -n "${HOST_UID:-}" ]]; then
      chown -R "${HOST_UID}:${HOST_GID:-$HOST_UID}" ../ISO ./out 2>/dev/null || true
    fi
    exit "$build_rc"
    ;;
  *)
    exec "$@"
    ;;
esac
