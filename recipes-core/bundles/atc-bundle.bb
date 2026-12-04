SUMMARY = "The atc OS update: atc-image-slot in a signed RAUC verity bundle"
DESCRIPTION = "Packs the atc-image-slot ext4 image into a RAUC bundle that a \
device installs into its inactive slot. The bundle reaches the device as an \
ordinary store blob. The device's RAUC checks the signature against its \
keyring, the compatible string against system.conf, and every block it reads \
through dm-verity."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

inherit bundle atc-slot-backend

SRC_URI = "file://atc-bundle-hook"

# verity by default. system.conf refuses plain bundles
# (`bundle-formats=verity`), because a plain bundle over 2 GiB is the
# CVE-2026-34155 case.
#
# ATC_BUNDLE_FORMAT = "crypt" builds a crypt bundle: verity with an encrypted
# payload. The build signs it, then encrypts it to
# ATC_RAUC_ENCRYPTION_CERT_FILE (do_bundle below). Only an image built with
# the matching key (rauc-conf-atc.inc) accepts it.
ATC_BUNDLE_FORMAT ?= "verity"
RAUC_BUNDLE_FORMAT = "${ATC_BUNDLE_FORMAT}"

# ATC_BUNDLE_ADAPTIVE = "block-hash-index" makes every image of the bundle
# adaptive: the rootfs, and on the child-slot layout also the kernel and the
# DTB. The device's RAUC reads only the blocks that its slots do not already
# hold. Over a streamed bundle, those are the only bytes that cross the
# network. Empty: no adaptive method, as before.
ATC_BUNDLE_ADAPTIVE ?= ""
# The anonymous function below sets the adaptive flag, which the task
# signature does not see. A change of either opt-in must write a new manifest.
do_configure[vardeps] += "ATC_BUNDLE_FORMAT ATC_BUNDLE_ADAPTIVE"

# block-hash-index hashes an image in 4096-byte blocks, and `rauc bundle`
# refuses an adaptive image of another size. The Jetson kernel boot image
# (48273408 bytes) and the DTB are not a multiple of 4096. So add zero bytes to
# the end of each adaptive image in the bundle, up to the next 4 KiB. The
# partition is larger than the image, so the zeros land in its unused tail.
# The boot image header and the DTB header give the length to read.
python do_configure:append() {
    if d.getVar('ATC_BUNDLE_ADAPTIVE'):
        import configparser
        bundle_dir = d.getVar('BUNDLE_DIR')
        manifest = configparser.ConfigParser(interpolation=None)
        manifest.read(os.path.join(bundle_dir, 'manifest.raucm'))
        for section in manifest.sections():
            if section.startswith('image.') and manifest.has_option(section, 'adaptive'):
                path = os.path.join(bundle_dir, manifest.get(section, 'filename'))
                size = os.path.getsize(path)
                padded = (size + 4095) // 4096 * 4096
                if padded != size:
                    bb.note("padding %s from %d to %d bytes for block-hash-index" % (path, size, padded))
                    os.truncate(path, padded)
}

# The squashfs block size of an adaptive bundle. Each block that the slots do
# not hold costs one whole squashfs block over the network, so a smaller block
# moves fewer bytes. Measured on qemux86-64 with a one-file change to a 290 MB
# ext4 image (RAUC 1.15.2, crypt): 64 KiB blocks downloaded 9.3% of the
# bundle. 16 KiB blocks downloaded 6.6%, but they made the bundle 4.7% larger
# and a full install sent 10 times more requests. RAUC's documentation uses
# 64k as its example (advanced.rst, "Adaptive Updates"). Empty: mksquashfs's
# default (128 KiB).
ATC_BUNDLE_SQUASHFS_BLOCK ?= "${@'64k' if d.getVar('ATC_BUNDLE_ADAPTIVE') else ''}"
BUNDLE_ARGS += "${@'--mksquashfs-args=\"-b %s\"' % d.getVar('ATC_BUNDLE_SQUASHFS_BLOCK') if d.getVar('ATC_BUNDLE_SQUASHFS_BLOCK') else ''}"

# Must equal `compatible=` in recipes-core/rauc/files/system.conf. RAUC refuses
# a bundle whose compatible string differs. scripts/check-atc-ab-layout.sh
# fails when the two disagree.
RAUC_BUNDLE_COMPATIBLE = "atc-qemux86-64"

# The nvbootctrl backend's system.conf carries `compatible=atc-@MACHINE@`, which
# rauc-conf.bbappend fills in. One string per machine stops an Orin NX bundle from
# reaching an Orin Nano, whose device tree and firmware differ.
RAUC_BUNDLE_COMPATIBLE:atc-slot-nvbootctrl = "atc-${MACHINE}"

# The version the slot image writes into /etc/atc-os-version. atc-image-slot.bb
# refuses an empty one, and this recipe does too, so a bundle cannot name a
# version its image does not carry.
ATC_OS_VERSION ?= ""
RAUC_BUNDLE_VERSION = "${ATC_OS_VERSION}"

python () {
    fmt = d.getVar('ATC_BUNDLE_FORMAT')
    if fmt not in ('verity', 'crypt'):
        raise bb.parse.SkipRecipe(
            "ATC_BUNDLE_FORMAT is '%s'. It must be verity or crypt; the image "
            "refuses plain bundles." % fmt)
    if fmt == 'crypt':
        cert = d.getVar('ATC_RAUC_ENCRYPTION_CERT_FILE') or ''
        if not cert.startswith('/'):
            raise bb.parse.SkipRecipe(
                "ATC_BUNDLE_FORMAT = \"crypt\" needs "
                "ATC_RAUC_ENCRYPTION_CERT_FILE, the absolute path of the device "
                "cert to encrypt to. It is '%s'." % cert)
        d.appendVarFlag('do_bundle', 'file-checksums', ' %s:False' % cert)
    adaptive = d.getVar('ATC_BUNDLE_ADAPTIVE')
    if adaptive:
        for slot in (d.getVar('RAUC_BUNDLE_SLOTS') or '').split():
            d.setVarFlag('RAUC_SLOT_%s' % slot, 'adaptive', adaptive)
    if not d.getVar('ATC_OS_VERSION'):
        raise bb.parse.SkipRecipe(
            "ATC_OS_VERSION is empty. The bundle names the OS version its slot "
            "image carries; set it in local.conf, for example "
            "ATC_OS_VERSION = \"2026.11.09-1\".")
    # The bundle's capsule and its slot image are both redundant-layout
    # firmware and rootfs. A board flashed with the single-APP layout has no
    # APP_b to install into.
    if d.getVar('ATC_SLOT_BACKEND') == 'nvbootctrl' and \
            d.getVar('USE_REDUNDANT_FLASH_LAYOUT') != '1':
        raise bb.parse.SkipRecipe(
            "the nvbootctrl bundle needs the redundant flash layout, and "
            "USE_REDUNDANT_FLASH_LAYOUT is '%s'. Remove ATC_TEGRA_REDUNDANT = "
            "\"0\" from the build configuration"
            % (d.getVar('USE_REDUNDANT_FLASH_LAYOUT') or ''))
}

RAUC_BUNDLE_SLOTS = "rootfs"
RAUC_SLOT_rootfs = "atc-image-slot"
RAUC_SLOT_rootfs[fstype] = "ext4"
RAUC_SLOT_rootfs[hooks] = "post-install"

RAUC_BUNDLE_HOOKS[file] = "atc-bundle-hook"

# A crypt bundle: meta-rauc's do_bundle signs it, with the payload key in the
# signed manifest. `rauc encrypt` then encrypts that manifest to the device
# cert, so the payload key leaves the build only in encrypted form. RAUC
# checks the signature against the keyring before it encrypts.
do_bundle:append() {
    if [ "${ATC_BUNDLE_FORMAT}" = crypt ]; then
        ${STAGING_BINDIR_NATIVE}/rauc encrypt \
            --to="${ATC_RAUC_ENCRYPTION_CERT_FILE}" \
            --keyring="${RAUC_KEYRING_FILE}" \
            ${B}/bundle.raucb ${B}/bundle-encrypted.raucb
        mv ${B}/bundle-encrypted.raucb ${B}/bundle.raucb
    fi
}

# The nvbootctrl backend: the bundle also carries the UEFI capsule that
# tegra-uefi-capsules builds from the same BSP as the slot image. An extra file
# sits in the bundle's squashfs, so dm-verity and the signature cover it like
# the image. The hook stages it on the ESP at slot-post-install, and the
# backend arms it as the last step of set-primary. UEFI then writes the
# inactive boot chain and boots it, and the rootfs follows, so the firmware and
# the rootfs of this bundle go live together.
RAUC_BUNDLE_EXTRA_FILES:append:atc-slot-nvbootctrl = " tegra-bl.cap"
RAUC_BUNDLE_EXTRA_DEPENDS:append:atc-slot-nvbootctrl = " tegra-uefi-capsules"

# The lab opt-in ATC_RAUC_CHILD_SLOTS (atc-rauc-child-slots.bbclass), on the
# nvbootctrl backend only. system-nvbootctrl-child-slots.conf gives each
# rootfs two child slots, kernel on A_kernel/B_kernel and dtb on
# A_kernel-dtb/B_kernel-dtb. The bundle writes both, with the files that
# tegraflash writes to those partitions at the factory flash, from the same
# build. L4TLauncher reads them when it boots without extlinux.conf, so a slot
# must never get other content.
#
# What meta-tegra writes there (the commit in conf/layers.pin):
#   kernel  IMAGE_TEGRAFLASH_KERNEL, from tegra_kernel_image() in
#           classes-recipe/image_types_tegra.bbclass. With the meta-tegra
#           defaults (INITRAMFS_IMAGE = "tegra-minimal-initramfs",
#           INITRAMFS_IMAGE_BUNDLE = "0") that is
#           ${DEPLOY_DIR_IMAGE}/${INITRAMFS_IMAGE}-${MACHINE}.cboot, an
#           Android boot image of the kernel and the initramfs. The package
#           copies it to boot.img (LNXFILE) for A_kernel and B_kernel.
#   dtb     DTBFILE, the first entry of KERNEL_DEVICETREE. copy_dtbs() takes
#           it from virtual/dtb (nvidia-kernel-oot-dtb), which also deploys
#           it to ${DEPLOY_DIR_IMAGE}/devicetree/. tegra-flash-helper.sh
#           copies it to kernel_<DTBFILE> for A_kernel-dtb and B_kernel-dtb.
# The anonymous function below skips the bundle for any setting where these
# names are not the files tegraflash writes.
RAUC_BUNDLE_SLOTS:append:atc-rauc-child-slots = " kernel dtb"

ATC_KERNEL_DTB ?= "${@d.getVar('DTBFILE') or (os.path.basename(((d.getVar('KERNEL_DEVICETREE') or '').split() or [''])[0]))}"

RAUC_SLOT_kernel = "${INITRAMFS_IMAGE}"
RAUC_SLOT_kernel[type] = "file"
RAUC_SLOT_kernel[file] = "${INITRAMFS_IMAGE}-${MACHINE}.cboot"
RAUC_SLOT_kernel[depends] = "${INITRAMFS_IMAGE}:do_image_complete"

RAUC_SLOT_dtb = "${PREFERRED_PROVIDER_virtual/dtb}"
RAUC_SLOT_dtb[type] = "file"
RAUC_SLOT_dtb[file] = "devicetree/${ATC_KERNEL_DTB}"

python () {
    if d.getVar('ATC_RAUC_CHILD_SLOTS') != '1':
        return
    reasons = []
    if not d.getVar('INITRAMFS_IMAGE'):
        reasons.append("INITRAMFS_IMAGE is empty, so tegraflash writes the "
                       "kernel recipe's .cboot to A_kernel")
    if bb.utils.to_boolean(d.getVar('INITRAMFS_IMAGE_BUNDLE')):
        reasons.append("INITRAMFS_IMAGE_BUNDLE is 1, so tegraflash writes the "
                       "kernel recipe's bundled .cboot to A_kernel")
    if not d.getVar('PREFERRED_PROVIDER_virtual/dtb'):
        reasons.append("no PREFERRED_PROVIDER_virtual/dtb, so tegraflash takes "
                       "the kernel DTB from another place")
    if not d.getVar('ATC_KERNEL_DTB'):
        reasons.append("KERNEL_DEVICETREE names no DTB")
    if d.getVar('TEGRA_UEFI_DB_KEY') or d.getVar('TEGRA_UEFI_DB_CERT'):
        reasons.append("UEFI signing is on, so tegraflash writes the .signed "
                       "DTB")
    if reasons:
        raise bb.parse.SkipRecipe(
            "ATC_RAUC_CHILD_SLOTS = \"1\" writes the kernel and kernel-dtb "
            "partitions with the meta-tegra default files only: %s"
            % "; ".join(reasons))
}

# qemux86-64 only on the GRUB backend, the same narrowness as
# atc-grub-env_1.0.bb: the compatible string, the GRUB config and the slot labels
# all name this one machine. On the nvbootctrl backend, every Orin machine.
COMPATIBLE_MACHINE = "qemux86-64"
COMPATIBLE_MACHINE:atc-slot-nvbootctrl = "tegra234"
