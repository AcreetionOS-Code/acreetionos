#!/usr/bin/env bash
# Regenerate initramfs explicitly — the mkinitcpio post-transaction hook
# segfaults in the pacstrap chroot, so we run it here via arch-chroot
# where /proc, /sys, and /dev are properly mounted.
set -e -u

# Build the acreetion-video plymouth plugin against the exact plymouth/ffmpeg
# libs in this root so a libavcodec update cannot break the boot splash.
make -C /usr/share/plymouth/themes/acreetion/plugin

mkinitcpio -p linux
