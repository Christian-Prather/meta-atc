# The RAUC system configuration and the keyring for an atc A/B image.
#
# system.conf: two ext4 slots by PARTLABEL, the GRUB
# backend on the one environment file, and verity bundles only. A plain bundle
# over 2 GiB is the CVE-2026-34155 case, so `bundle-formats=verity` refuses
# plain bundles outright.
#
# That file is the GRUB backend's. The nvbootctrl backend (tegra234) installs
# system-nvbootctrl.conf in its place: `bootloader=custom`, whose handler wraps
# nvbootctrl, on meta-tegra's APP and APP_b partitions. Both install at the one
# path RAUC reads, /etc/rauc/system.conf. With ATC_RAUC_CHILD_SLOTS = "1",
# system-nvbootctrl-child-slots.conf replaces it (see below).
#
# `crypt` bundles are an opt-in: see ATC_RAUC_ENCRYPTION_KEY_FILE below.
#
# The keyring is NOT in this layer. scripts/check-meta-atc-recipe.sh fails
# on any *.pem, *.key or *.crt in this layer. local.conf names it with an
# absolute path. Test keys live on the builder's /cache. The production PKI is
# an open question.
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

# The class also makes the package machine-specific: the system.conf it
# installs differs by backend.
inherit atc-slot-backend

ATC_RAUC_SYSTEM_CONF = "system.conf"
ATC_RAUC_SYSTEM_CONF:atc-slot-nvbootctrl = "system-nvbootctrl.conf"
# The lab opt-in ATC_RAUC_CHILD_SLOTS (atc-rauc-child-slots.bbclass). The same
# file as system-nvbootctrl.conf, plus the kernel and dtb child slots of each
# rootfs, and the RAUC data directory on UDA. The class allows the override on
# the nvbootctrl backend only, so the @MACHINE@ step below applies to it too.
ATC_RAUC_SYSTEM_CONF:atc-rauc-child-slots = "system-nvbootctrl-child-slots.conf"

# The base recipe fetches the keyring through SRC_URI and installs a copy of
# meta-rauc's example CA when nothing overrides it. Both are replaced: the
# keyring is read from its absolute path, and nothing else lands in /etc/rauc.
SRC_URI = "file://${ATC_RAUC_SYSTEM_CONF}"

RAUC_KEYRING_FILE ??= ""

# Skipped, not fatal, without a keyring. bitbake parses every recipe in every
# layer, so a fatal here would stop a build of atc-image, which never installs
# RAUC. An image that does need the keyring then fails with this reason.
python () {
    keyring = d.getVar('RAUC_KEYRING_FILE')
    if not keyring or not keyring.startswith('/'):
        raise bb.parse.SkipRecipe(
            "RAUC_KEYRING_FILE must be an absolute path to the CA that signs "
            "this image's bundles, set in local.conf. It is '%s'. "
            "scripts/rauc-test-keys.sh writes a test CA to "
            "/cache/atc-rauc-keys/ca.cert.pem." % (keyring or ''))
}

# The device key of a `crypt` bundle. Both empty: the image accepts `verity`
# bundles only, as system.conf says. Both set, as absolute paths: the image
# also accepts `crypt` bundles. The key and the cert go to /etc/rauc, and
# system.conf gets `bundle-formats=verity crypt` and an [encryption] section
# that names them. atc-bundle.bb encrypts a crypt bundle to the same cert.
#
# The key is in the rootfs, so every device of this image shares it, and every
# slot image and bundle of this image carries it. That is the "shared key"
# workflow of the RAUC documentation. scripts/rauc-test-keys.sh writes a TEST
# pair to /cache/atc-rauc-keys/encryption.{key,cert}.pem. A product supplies
# its own pair.
ATC_RAUC_ENCRYPTION_KEY_FILE ??= ""
ATC_RAUC_ENCRYPTION_CERT_FILE ??= ""

python () {
    key = d.getVar('ATC_RAUC_ENCRYPTION_KEY_FILE')
    cert = d.getVar('ATC_RAUC_ENCRYPTION_CERT_FILE')
    if not key and not cert:
        return
    if not (key and key.startswith('/') and cert and cert.startswith('/')):
        raise bb.parse.SkipRecipe(
            "ATC_RAUC_ENCRYPTION_KEY_FILE and ATC_RAUC_ENCRYPTION_CERT_FILE "
            "must both be absolute paths, or both empty. They are '%s' and "
            "'%s'. scripts/rauc-test-keys.sh writes a test pair to "
            "/cache/atc-rauc-keys/encryption.{key,cert}.pem."
            % (key or '', cert or ''))
    d.appendVarFlag('do_install', 'file-checksums', ' %s:True %s:True' % (key, cert))
}

# A new keyring at the same path must rebuild this package, not come back
# stale from sstate.
do_install[file-checksums] += "${RAUC_KEYRING_FILE}:True"

do_install() {
    install -d ${D}${sysconfdir}/rauc
    install -m 0644 ${WORKDIR}/${ATC_RAUC_SYSTEM_CONF} ${D}${sysconfdir}/rauc/system.conf
    install -m 0644 ${RAUC_KEYRING_FILE} ${D}${sysconfdir}/rauc/keyring.pem

    if [ -n "${ATC_RAUC_ENCRYPTION_KEY_FILE}" ]; then
        install -m 0600 ${ATC_RAUC_ENCRYPTION_KEY_FILE} ${D}${sysconfdir}/rauc/encryption.key.pem
        install -m 0644 ${ATC_RAUC_ENCRYPTION_CERT_FILE} ${D}${sysconfdir}/rauc/encryption.cert.pem
        # Add `crypt` to the formats, never `plain`: a plain bundle over 2 GiB
        # is the CVE-2026-34155 case.
        sed -i 's/^bundle-formats=verity$/bundle-formats=verity crypt/' ${D}${sysconfdir}/rauc/system.conf
        if ! grep -qx 'bundle-formats=verity crypt' ${D}${sysconfdir}/rauc/system.conf; then
            bbfatal "system.conf has no line bundle-formats=verity to add crypt to"
        fi
        printf '\n[encryption]\nkey=%s\ncert=%s\n' \
            ${sysconfdir}/rauc/encryption.key.pem ${sysconfdir}/rauc/encryption.cert.pem \
            >> ${D}${sysconfdir}/rauc/system.conf
    fi
}

# One compatible string per Tegra MACHINE. An Orin NX and an Orin Nano rootfs
# carry different device trees and firmware, so RAUC must refuse a bundle for the
# other board. atc-bundle.bb sets the same `atc-${MACHINE}`. A placeholder left
# in the file would make RAUC refuse every bundle, so its survival fails the
# build.
do_install:append:atc-slot-nvbootctrl() {
    sed -i 's/@MACHINE@/${MACHINE}/' ${D}${sysconfdir}/rauc/system.conf
    if grep -q '@MACHINE@' ${D}${sysconfdir}/rauc/system.conf; then
        bbfatal "system.conf still holds @MACHINE@ after the substitution"
    fi
}
