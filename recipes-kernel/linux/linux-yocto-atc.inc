# Two kernel fragments for the qemu A/B images.
#
# atc-watchdog.cfg: the i6300esb watchdog driver, built in. The runtime
# profile sets RuntimeWatchdogSec=30s. systemd needs a watchdog device to
# feed, and qemu gives the guest an i6300esb. poky's qemux86-64 kernel does not
# build that driver, so without this fragment the drop-in arms nothing and a
# hung trial slot never resets.
#
# atc-rauc-stream.cfg: what RAUC needs to stream a bundle over HTTP and to
# read a `crypt` bundle. Streaming reads the bundle through an NBD device
# (CONFIG_BLK_DEV_NBD). A `verity` bundle needs dm-verity, and a `crypt`
# bundle also needs dm-crypt with aes-cbc-plain64 (RAUC's src/dm.c). The
# Jetson kernel applies the same file
# (dynamic-layers/tegra/recipes-kernel/linux/).
#
# Built in, not modules: a module that no package pulls in never loads.
#
# qemux86-64 only, every line. Another machine that builds linux-yocto gets
# the stock kernel recipe, with no change to its signature.
FILESEXTRAPATHS:prepend:qemux86-64 := "${THISDIR}/files:"

SRC_URI:append:qemux86-64 = " file://atc-watchdog.cfg"
SRC_URI:append:qemux86-64 = " file://atc-rauc-stream.cfg"
