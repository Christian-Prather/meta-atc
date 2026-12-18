# NBD, built into the Jetson kernel. RAUC reads a bundle URL through an NBD
# device.
#
# The L4T defconfig builds NBD as a module, and no package installs it. Without
# NBD, RAUC cannot open a bundle URL, and atcd downloads the whole bundle. The
# defconfig already builds in the other options that RAUC needs for a verity
# bundle.
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append = " file://atc-rauc-stream.cfg"
