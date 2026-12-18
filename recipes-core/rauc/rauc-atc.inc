# Build only the RAUC version that atc.inc pins.
require rauc-version-atc.inc

# Streaming: RAUC reads a bundle from an HTTP URL through an NBD device, with
# HTTP range requests (libcurl, from `network`), and reads only the blocks it
# needs. atcd installs an OS update that way, from a loopback URL it serves.
# meta-rauc's default PACKAGECONFIG has both, and this line keeps them on
# when a distro sets its own list. Without them, atcd falls back to the full
# download. The kernel half is recipes-kernel/linux/files/atc-rauc-stream.cfg.
PACKAGECONFIG:append = " network streaming"

# Replace RAUC's stock D-Bus policy with the atc one.
#
# The stock policy allows every local user to call RAUC, which means any user
# can install a signed bundle or mark a slot. The atc policy allows root and
# user `atc` only. The stock file is DELETED, not overridden: two policy files
# for one name leave the answer to the include order of dbus-daemon, and a
# reader of one file cannot see it.
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI += "file://atc-rauc.conf"

do_install:append() {
    rm -f ${D}${datadir}/dbus-1/system.d/de.pengutronix.rauc.conf
    rmdir --ignore-fail-on-non-empty ${D}${datadir}/dbus-1/system.d
    install -d ${D}${sysconfdir}/dbus-1/system.d
    install -m 0644 ${WORKDIR}/atc-rauc.conf ${D}${sysconfdir}/dbus-1/system.d/atc-rauc.conf
}

FILES:${PN}-service += "${sysconfdir}/dbus-1/system.d/atc-rauc.conf"

# No rauc-mark-good. meta-rauc recommends it, and its unit runs
# `rauc status mark-good` on every boot whose command line carries `rauc.slot=`,
# which grub.cfg writes on every boot. A trial would then be confirmed the
# moment it reached userspace, before atcd's dwell and before the trial
# deadline. Only atcd marks a slot good.
RRECOMMENDS:${PN}:remove = "${PN}-mark-good"
