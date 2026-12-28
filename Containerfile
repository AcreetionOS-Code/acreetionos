# AcreetionOS builder image — one image, two roles (see container/entrypoint.sh).
# Built on both build servers (local 192.168.0.240 and us.iso.acreetionos.org)
# by distcc-route.sh; also usable directly with docker build.
#
# SPDX-License-Identifier: GPL-3.0-or-later

FROM archlinux:latest

# why: install the builder deps from Arch's own repos, NOT the repo's
# pacman.conf. Overwriting /etc/pacman.conf with the repo one leaves no
# [core]/[extra] and repo-main's pacman is built against a different openssl
# than archlinux:latest ships (pacman.bin dies on libcrypto.so.3). The repo's
# pacman.conf is still what mkarchiso uses for the ISO itself (-C ./pacman.conf
# in mkarchiso.sh), so the image only needs a matching-toolchain archiso here.
# same dependency set local_server_build installs on the host, plus distcc +
# make/gcc for the wrapper's C step. Baking them in keeps the servers' root
# filesystems clean of archiso build deps.
RUN pacman -Syu --noconfirm \
 && pacman -S --noconfirm --needed \
      archiso squashfs-tools dosfstools mtools libisoburn erofs-utils \
      grub syslinux edk2-shell arch-install-scripts libarchive \
      git make gcc distcc bash coreutils \
 && pacman -Scc --noconfirm

# why: mkarchiso.sh passes -C ./pacman.conf AFTER the profile argument, and
# mkarchiso's getopts stops at the first positional, so the ISO build actually
# falls back to /etc/pacman.conf. On the host servers that file carries the
# acreetion repos; mirror that here (core/extra/multilib from archlinux:latest
# plus the repo's custom repos) so pacstrap resolves the same package set.
RUN printf '\n[acreetionOSREPO-main]\nSigLevel = Optional\nServer = https://iso.acreetionos.org/repo-main/$arch\n\n[personal]\nSigLevel = Optional\nServer = https://iso.acreetionos.org/personal\n\n[acur]\nSigLevel = Optional\nServer = https://iso.acreetionos.org/acur\n' >> /etc/pacman.conf

COPY container/entrypoint.sh /usr/local/bin/acreetion-entrypoint
RUN chmod 755 /usr/local/bin/acreetion-entrypoint

# why: distcc-route.sh bind-mounts ~/builds at /builds and sets the workdir to
# /builds/<proj>, so build.sh's "../ISO" still lands next to the repo.
WORKDIR /workspace

ENTRYPOINT ["/usr/local/bin/acreetion-entrypoint"]
CMD ["build"]
