# What RAUC needs to stream a bundle over HTTP and to read a `crypt` bundle,
# on the Jetson kernel. It is the same fragment as the qemu kernel's
# (recipes-kernel/linux/linux-yocto-atc.inc), read from that directory, so the
# two kernels cannot drift.
#
# The L4T defconfig builds dm-verity and dm-crypt in, and NBD as a module that
# no package installs. The fragment builds NBD in. Without it, RAUC cannot
# open a bundle URL, and atcd falls back to the full download.
FILESEXTRAPATHS:prepend := "${THISDIR}/../../../../recipes-kernel/linux/files:"

SRC_URI:append = " file://atc-rauc-stream.cfg"
