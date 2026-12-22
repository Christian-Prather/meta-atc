SUMMARY = "The root-side units of the atc OS update tier"
DESCRIPTION = "The reboot that atcd requests through a file in the store, the \
15-minute trial deadline, and the systemd watchdog drop-in. atcd runs as user \
atc and drives RAUC over D-Bus; these units are the parts that need root and \
that must work when atcd does not run. Also the drop-in that turns on the OS \
slot delta of atcd."
HOMEPAGE = "https://github.com/Christian-Prather/meta-atc"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = " \
    file://atc-os-reboot.path \
    file://atc-os-reboot.service \
    file://atc-os-trial-deadline \
    file://atc-os-pre-install \
    file://atc-os-trial-deadline.service \
    file://atc-os-trial-deadline.timer \
    file://10-atc-watchdog.conf \
    file://10-atc-store.conf \
    file://atc-os-slot-delta \
    file://zz-atc-slot-delta.conf \
    "

S = "${WORKDIR}"

# The GRUB backend's atc-slot-trial ships here. The nvbootctrl backend's copy
# ships in atc-nvbootctrl, at the same path, so no image installs both.
#
# The class also makes the package machine-specific, because its content
# differs by backend.
inherit atc-slot-backend
SRC_URI:append:atc-slot-grub = " file://atc-slot-trial-grub"
# The RAUC drop-in that waits for the ESP, which only this backend mounts.
SRC_URI:append:atc-slot-grub = " file://10-atc-boot.conf"

inherit systemd

SYSTEMD_SERVICE:${PN} = "atc-os-reboot.path atc-os-trial-deadline.timer"

do_install() {
    install -d ${D}${systemd_system_unitdir}
    install -m 0644 ${WORKDIR}/atc-os-reboot.path ${D}${systemd_system_unitdir}/
    install -m 0644 ${WORKDIR}/atc-os-reboot.service ${D}${systemd_system_unitdir}/
    install -m 0644 ${WORKDIR}/atc-os-trial-deadline.service ${D}${systemd_system_unitdir}/
    install -m 0644 ${WORKDIR}/atc-os-trial-deadline.timer ${D}${systemd_system_unitdir}/

    install -d ${D}${libexecdir}/atc-os
    install -m 0755 ${WORKDIR}/atc-os-trial-deadline ${D}${libexecdir}/atc-os/
    install -m 0755 ${WORKDIR}/atc-os-pre-install ${D}${libexecdir}/atc-os/

    install -d ${D}${systemd_unitdir}/system.conf.d
    install -m 0644 ${WORKDIR}/10-atc-watchdog.conf ${D}${systemd_unitdir}/system.conf.d/

    # atcd waits for the store mount. On every A/B image: /var/atc is a mount
    # on both backends, and the drop-in only orders atcd after it. It is in
    # /usr/lib, not /etc, so the bundle hook's carry of /etc/systemd/system
    # never meets it, and an update replaces it with the image.
    install -d ${D}${systemd_system_unitdir}/atcd.service.d
    install -m 0644 ${WORKDIR}/10-atc-store.conf ${D}${systemd_system_unitdir}/atcd.service.d/

    # Turn on the OS slot delta of atcd (conf/distro/include/atc.inc).
    if [ "${ATC_OS_SLOT_DELTA}" = "1" ]; then
        install -m 0755 ${WORKDIR}/atc-os-slot-delta ${D}${libexecdir}/atc-os/
        install -m 0644 ${WORKDIR}/zz-atc-slot-delta.conf ${D}${systemd_system_unitdir}/atcd.service.d/
    fi
}

# The systemd class packages the units SYSTEMD_SERVICE names, not the services
# that the path and the timer start.
FILES:${PN} += " \
    ${systemd_system_unitdir} \
    ${libexecdir}/atc-os \
    ${systemd_unitdir}/system.conf.d \
    "

# The trial deadline reads `rauc status`. On the GRUB backend, atc-slot-trial
# reads the boot environment with grub-editenv. atc-os-slot-delta needs timeout,
# which poky's busybox does not build.
RDEPENDS:${PN} = "rauc coreutils"
RDEPENDS:${PN}:append:atc-slot-grub = " grub-editenv"
# On the nvbootctrl backend, atc-nvbootctrl ships atc-slot-trial.
RDEPENDS:${PN}:append:atc-slot-nvbootctrl = " atc-nvbootctrl"

do_install:append:atc-slot-grub() {
    install -m 0755 ${WORKDIR}/atc-slot-trial-grub ${D}${libexecdir}/atc-os/atc-slot-trial

    # RAUC waits for the ESP mount, which is nofail on this backend
    # (atc-ab-runtime.inc). In /usr/lib for the same reason as the atcd drop-in.
    install -d ${D}${systemd_system_unitdir}/rauc.service.d
    install -m 0644 ${WORKDIR}/10-atc-boot.conf ${D}${systemd_system_unitdir}/rauc.service.d/
}

# The lab opt-in ATC_RAUC_CHILD_SLOTS (atc-rauc-child-slots.bbclass), on the
# nvbootctrl backend only. RAUC's data directory is /data/rauc on UDA
# (system-nvbootctrl-child-slots.conf). tmpfiles makes it, and the drop-in
# holds rauc.service until /data is mounted.
SRC_URI:append:atc-rauc-child-slots = " file://10-atc-rauc-data.conf file://atc-rauc-data.conf"
FILES:${PN}:append:atc-rauc-child-slots = " ${nonarch_libdir}/tmpfiles.d/atc-rauc-data.conf"

# The journal on UDA, so it survives a reboot and a slot switch. /var/log is on
# tmpfs. atc-journal-data.service binds /data/journal onto it before journald
# flushes to disk, and the journald drop-in sets Storage=persistent.
SRC_URI:append:atc-rauc-child-slots = " \
    file://atc-journal-data.service \
    file://10-atc-journal-data.conf \
    file://10-atc-persistent.conf \
    "
FILES:${PN}:append:atc-rauc-child-slots = " ${systemd_unitdir}/journald.conf.d"

do_install:append:atc-rauc-child-slots() {
    install -d ${D}${systemd_system_unitdir}/rauc.service.d
    install -m 0644 ${WORKDIR}/10-atc-rauc-data.conf ${D}${systemd_system_unitdir}/rauc.service.d/
    install -d ${D}${nonarch_libdir}/tmpfiles.d
    install -m 0644 ${WORKDIR}/atc-rauc-data.conf ${D}${nonarch_libdir}/tmpfiles.d/

    install -m 0644 ${WORKDIR}/atc-journal-data.service ${D}${systemd_system_unitdir}/
    install -d ${D}${systemd_system_unitdir}/systemd-journal-flush.service.d
    install -m 0644 ${WORKDIR}/10-atc-journal-data.conf ${D}${systemd_system_unitdir}/systemd-journal-flush.service.d/
    install -d ${D}${systemd_unitdir}/journald.conf.d
    install -m 0644 ${WORKDIR}/10-atc-persistent.conf ${D}${systemd_unitdir}/journald.conf.d/
}
