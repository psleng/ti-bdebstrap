#!/bin/bash
# Filename: build.sh
# Author: "Sai Sree Kartheek Adivi <s-adivi@ti.com>"
# Description: Script to build a Debian SD card image for TI Platforms
###############################################################################

# set -x

legacy_boot_layout() {
    BOOT3OFFSET=0
    SPLOFFSET=0x800
    UBOOTOFFSET=0x1800
    BOOTIMG_SIZE_BYTES=$((7 * 1024 * 1024))

    case "$machine" in
        am64xx-evm|j7200-evm)
            ;;
        *)
            SPLOFFSET=0x700
            UBOOTOFFSET=0x1000
            BOOTIMG_SIZE_BYTES=$((4 * 1024 * 1024))
            ;;
    esac
}

derive_boot_layout_from_uboot_env() {
    local uboot_src="$topdir/build/$distro/bsp_sources/ti-u-boot"
    local env_dir="$uboot_src/include/environment/ti"
    local igos_r5_cfg="$uboot_src/configs/am64x_igos_r5_defconfig"
    local igos_a53_cfg="$uboot_src/configs/am64x_igos_a53_defconfig"
    local board_env=""
    local dfu_env_file=""
    local block=""

    # iGOS-specific source-of-truth: patched defconfigs use raw-mode sectors.
    # - r5 defconfig sector is where tiboot3 loads tispl.bin
    # - a53 defconfig sector is where tispl loads u-boot.img
    if [ -f "$igos_r5_cfg" ] && [ -f "$igos_a53_cfg" ]; then
        local r5_sector a53_sector
        r5_sector=$(awk -F= '/^CONFIG_SYS_MMCSD_RAW_MODE_U_BOOT_SECTOR=/{print $2; exit}' "$igos_r5_cfg")
        a53_sector=$(awk -F= '/^CONFIG_SYS_MMCSD_RAW_MODE_U_BOOT_SECTOR=/{print $2; exit}' "$igos_a53_cfg")
        if [ -n "$r5_sector" ] && [ -n "$a53_sector" ]; then
            BOOT3OFFSET=0
            SPLOFFSET="$r5_sector"
            UBOOTOFFSET="$a53_sector"
            BOOTIMG_SIZE_BYTES=$((4 * 1024 * 1024))
            echo "I: $0: Derived iGOS boot layout from defconfigs: tiboot3=$BOOT3OFFSET tispl=$SPLOFFSET u-boot=$UBOOTOFFSET bytes=$BOOTIMG_SIZE_BYTES" >&2
            return 0
        fi
    fi

    case "$machine" in
        am64xx-evm)
            board_env="$uboot_src/board/ti/am64x/am64x.env"
            ;;
        j7200-evm)
            board_env="$uboot_src/board/ti/j721e/j721e.env"
            ;;
        *)
            board_env="$uboot_src/board/ti/am64x/am64x.env"
            ;;
    esac

    if [ -f "$board_env" ]; then
        # Pick k3_dfu*.env included by board env. If multiple are present (preprocessor branches),
        # prefer k3_dfu_combined.env because it matches current K3 eMMC combined layout.
        local includes
        includes=$(grep -oE 'k3_dfu[^>]*\.env' "$board_env" | awk '!seen[$0]++' || true)
        if echo "$includes" | grep -q '^k3_dfu_combined\.env$'; then
            dfu_env_file="k3_dfu_combined.env"
        elif [ -n "$includes" ]; then
            dfu_env_file=$(echo "$includes" | head -n1)
        fi
    fi

    if [ -z "$dfu_env_file" ]; then
        if [ -f "$env_dir/k3_dfu_combined.env" ]; then
            dfu_env_file="k3_dfu_combined.env"
        elif [ -f "$env_dir/k3_dfu.env" ]; then
            dfu_env_file="k3_dfu.env"
        fi
    fi

    if [ -z "$dfu_env_file" ] || [ ! -f "$env_dir/$dfu_env_file" ]; then
        echo "W: $0: Cannot locate TI U-Boot DFU env file; using legacy boot layout" >&2
        legacy_boot_layout
        return 0
    fi

    # Extract dfu_alt_info_emmc block only.
    block=$(awk '
        /^dfu_alt_info_emmc=/ {inblk=1; next}
        inblk && /^[[:space:]]*[A-Za-z0-9_]+=/{exit}
        inblk {print}
    ' "$env_dir/$dfu_env_file")

    if [ -z "$block" ]; then
        echo "W: $0: dfu_alt_info_emmc missing in $dfu_env_file; using legacy boot layout" >&2
        legacy_boot_layout
        return 0
    fi

    local tiboot_line tispl_line uboot_line
    tiboot_line=$(echo "$block" | tr ';' '\n' | grep -E '^[[:space:]]*tiboot3\.bin\.raw[[:space:]]+raw[[:space:]]+' | head -n1 || true)
    tispl_line=$(echo "$block" | tr ';' '\n' | grep -E '^[[:space:]]*tispl\.bin\.raw[[:space:]]+raw[[:space:]]+' | head -n1 || true)
    uboot_line=$(echo "$block" | tr ';' '\n' | grep -E '^[[:space:]]*u-boot\.img\.raw[[:space:]]+raw[[:space:]]+' | head -n1 || true)

    if [ -z "$tiboot_line" ] || [ -z "$tispl_line" ] || [ -z "$uboot_line" ]; then
        echo "W: $0: Missing one or more raw boot entries in $dfu_env_file; using legacy boot layout" >&2
        legacy_boot_layout
        return 0
    fi

    BOOT3OFFSET=$(echo "$tiboot_line" | awk '{print $3}')
    SPLOFFSET=$(echo "$tispl_line" | awk '{print $3}')
    UBOOTOFFSET=$(echo "$uboot_line" | awk '{print $3}')

    # Size image to cover full dfu_alt_info_emmc raw span (including u-env/sysfw if present).
    local max_end=0
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        local end_hex end_dec
        end_hex=$(echo "$line" | awk '{print $4}')
        end_dec=$((end_hex))
        if [ "$end_dec" -gt "$max_end" ]; then
            max_end="$end_dec"
        fi
    done <<EOF
$(echo "$block" | tr ';' '\n' | grep -E '^[[:space:]]*[^[:space:]]+\.raw[[:space:]]+raw[[:space:]]+')
EOF

    if [ "$max_end" -le 0 ]; then
        echo "W: $0: Could not compute image size from $dfu_env_file; using legacy boot layout" >&2
        legacy_boot_layout
        return 0
    fi

    BOOTIMG_SIZE_BYTES=$((max_end * 512))
    echo "I: $0: Derived boot layout from $dfu_env_file: tiboot3=$BOOT3OFFSET tispl=$SPLOFFSET u-boot=$UBOOTOFFSET bytes=$BOOTIMG_SIZE_BYTES" >&2
}

# Identity of the u-boot build the environment asks for: the UEFI Secure Boot
# mode (nexus-build buildiGOSti.sh sets UBOOTEFI_VAR + UBOOT_SIGN_KEY_DIR for
# IGOS_SECURE=1) plus fingerprints of the preseed store and the MPK PUBLIC key.
# Recorded next to the built u-boot so a mode/key change forces build_bsp and
# mkdeb packages what was actually built, not what the environment says now.
function uboot_build_mode() {
    local mode=nonsecure sb=none mpk=ti-dummy
    if [ -n "${UBOOTEFI_VAR:-}" ] && [ -f "${UBOOTEFI_VAR}" ]; then
        mode=secure
        sb=$(sha256sum < "${UBOOTEFI_VAR}" | cut -d' ' -f1)
    fi
    if [ -n "${UBOOT_SIGN_KEY_DIR:-}" ] && [ -f "${UBOOT_SIGN_KEY_DIR}/custMpk.pem" ]; then
        local pub
        pub=$(openssl pkey -in "${UBOOT_SIGN_KEY_DIR}/custMpk.pem" -pubout 2>/dev/null || true)
        if [ -n "${pub}" ]; then
            mpk=$(printf '%s\n' "${pub}" | sha256sum | cut -d' ' -f1)
        else
            mpk=file-$(sha256sum < "${UBOOT_SIGN_KEY_DIR}/custMpk.pem" | cut -d' ' -f1)
        fi
    fi
    echo "${mode} sbkeys=${sb} mpk=${mpk}"
}

function mkdeb() {
    # Make the u-boot .deb(s) from the built blobs in $1. A u-boot signed with
    # our MPK is packaged twice: u-boot-<machine>-secure for SoCs whose key is
    # not burned (HS-FS) and u-boot-<machine>-fused for SoCs whose key hash is
    # burned (HS-SE); a vyos-build flavor ships one by naming it in
    # uboot_payload (vyos-build copies in only that u-boot package).
    local dir="$1" mode
    DEB_OUT_DIR=${TI_BDEBSTRAP_HOME:-${topdir}/ti-bdebstrap}
    mkdir -p "$DEB_OUT_DIR"
    # Keep only this build's u-boot: nexus-build links every deb here into
    # vyos-build/packages. A leftover from another board or mode (e.g. a
    # multi-target nightly in one tree) would end up in the image build.
    rm -f "${DEB_OUT_DIR}"/u-boot_*.deb "${DEB_OUT_DIR}"/u-boot-*.deb
    mkdeb_one "$dir" hs-fs
    mode=$(cat "${uboot_mode_file}" 2>/dev/null)
    case "$mode" in
        secure\ *mpk=ti-dummy*) ;;
        secure\ *) mkdeb_one "$dir" hs-se ;;
    esac
}

function mkdeb_one() {
    # Make one .deb of u-boot: $2 is the SoC type it boots (hs-fs or hs-se)
    dir="$1"
    SOC_TYPE="$2"

    VERS=$bsp_version
    ARCH=$(dpkg-architecture -q DEB_BUILD_ARCH)
    # One package per board (u-boot-am64xx-igos, u-boot-am64xx-evm, ...): every
    # board's bootloader used to ship as plain "u-boot" with the same version, so
    # an APT mirror could only hold one of them and a flavor could not request
    # the right board's u-boot by name (vyos-build uboot_payload). The install
    # path stays /usr/lib/u-boot/platform/, which update_firmware.py, the image
    # build and manufacturing read; the boards are mutually exclusive through
    # the igos-u-boot virtual package.
    #
    # Secure (UEFI Secure Boot + MPK-signed) and non-secure builds are different
    # bootloaders, so they are different packages (and the HS-SE one, below, is
    # u-boot-<machine>-fused): u-boot-<machine>-secure also
    # Provides igos-u-boot-secure (vyos-build checks it against sign_grub) and
    # carries /usr/lib/u-boot/secure_boot. The mode comes from the marker written
    # when the BSP was built, never from the current environment.
    UBOOT_MODE=$(cat "${uboot_mode_file}" 2>/dev/null || echo unknown)
    case "${UBOOT_MODE}" in
        secure\ *)    PKGNAME=u-boot-${machine}-secure
                      PROVIDES="igos-u-boot, igos-u-boot-secure" ;;
        nonsecure\ *) PKGNAME=u-boot-${machine}
                      PROVIDES="igos-u-boot" ;;
        *) echo "E: $0: unknown u-boot build mode '${UBOOT_MODE}' (${uboot_mode_file}); rebuild the BSP" >&2
           exit 1 ;;
    esac
    UBOOT_DIR=usr/lib/u-boot

    # SoC security type the boot image is for. binman builds every tiboot3
    # variant (gp, hs-fs, hs = HS-SE), each signed with the same key, and links
    # tiboot3.bin to hs-fs. A SoC whose MPK hash is burned (HS-SE) runs only
    # the HS-SE TIFS, so its package carries the hs variant as tiboot3.bin.
    TIBOOT3="$dir/tiboot3.bin"
    if [ "$SOC_TYPE" = hs-se ]; then
        hs_se=($(ls "$dir"/tiboot3-*-hs-*.bin 2>/dev/null | grep -v -- '-hs-fs-'))
        if [ "${#hs_se[@]}" -ne 1 ]; then
            echo "E: $0: expected one HS-SE tiboot3 in $dir, found: ${hs_se[*]:-none}" >&2
            exit 1
        fi
        TIBOOT3="${hs_se[0]}"
        # A different bootloader for different SoCs: its own package
        PKGNAME=u-boot-${machine}-fused
        PROVIDES="${PROVIDES}, igos-u-boot-fused"
        echo "I: $0: ${PKGNAME} for fused (HS-SE) SoCs: tiboot3.bin = $(basename "$TIBOOT3")" >&2
    fi

    # Compiled U-Boot version string (e.g. 2023.04-igos-1.0), extracted from the
    # build tree so a running Linux app can tell what this package carries
    # without having to boot it and read DMI (/sys/class/dmi/id/bios_version).
    UBOOT_SRC="${topdir}/build/${distro}/bsp_sources/ti-u-boot"
    UBOOT_VERSION=""
    for _vh in "${UBOOT_SRC}/out/a53/include/generated/version_autogenerated.h" \
               "${UBOOT_SRC}"/out/*/include/generated/version_autogenerated.h \
               "${UBOOT_SRC}/include/generated/version_autogenerated.h"; do
        if [ -f "$_vh" ]; then
            UBOOT_VERSION=$(sed -n 's/^#define PLAIN_VERSION "\(.*\)"$/\1/p' "$_vh")
            [ -n "$UBOOT_VERSION" ] && break
        fi
    done
    [ -n "$UBOOT_VERSION" ] || UBOOT_VERSION="unknown"
    echo "I: $0: u-boot package carries U-Boot version: ${UBOOT_VERSION}" >&2

    PKG=$(mktemp -t -d $PKGNAME-debXXXXX)
    chmod go+rx $PKG
    mkdir -p $PKG/DEBIAN

    # The control file
    cat > $PKG/DEBIAN/control <<-%
	Package: $PKGNAME
	Version: $VERS
	Priority: optional
	Architecture: $ARCH
	Section: kernel
	Maintainer: Perle Systems <psleng@perle.com>
	Homepage: https://github.com/psleng
	Provides: ${PROVIDES}
	Conflicts: igos-u-boot, u-boot
	Replaces: igos-u-boot, u-boot
	Description: The u-boot for ${machine} (${UBOOT_MODE%% *})
	 machine: ${machine}
	 build_mode: ${UBOOT_MODE}
	 soc_type: ${SOC_TYPE}
	 bsp_version: ${bsp_version}
	 uboot_version: ${UBOOT_VERSION}
	 distro: ${distro}
	 host_arch: ${host_arch}
	%

    # The data
    mkdir -p $PKG/$UBOOT_DIR/platform
    cp -pr "$dir"/* $PKG/$UBOOT_DIR/platform

    if [ "$SOC_TYPE" = hs-se ]; then
        rm -f $PKG/$UBOOT_DIR/platform/tiboot3.bin
        cp -p "$TIBOOT3" $PKG/$UBOOT_DIR/platform/tiboot3.bin
    fi
    # Which SoCs this boot image runs on (hs-fs: unfused, hs-se: MPK burned);
    # staged into the ISO /boot/u-boot/ with the blobs, checked by nexus-build
    # build_igos_prod_image.sh
    echo "$SOC_TYPE" > $PKG/$UBOOT_DIR/soc_type

    # Record the compiled U-Boot version in the payload so an application can
    # read it directly:  cat /usr/lib/u-boot/uboot_version
    echo "$UBOOT_VERSION" > $PKG/$UBOOT_DIR/uboot_version

    # Secure-build marker, staged with the blobs into the ISO /boot/u-boot/ (hook
    # 27-igos-uboot.binary): manufacturing reads it to decide on uEnv.txt.
    case "${UBOOT_MODE}" in
        secure\ *) echo "${UBOOT_MODE}" > $PKG/$UBOOT_DIR/secure_boot ;;
    esac

    # Add a single raw boot image payload built from tiboot3.bin, tispl.bin, u-boot.img
    derive_boot_layout_from_uboot_env

    TISPL="$dir/tispl.bin"
    UBOOTIMG="$dir/u-boot.img"
    RAW_BOOT_IMG="$PKG/$UBOOT_DIR/platform/u-boot-raw-boot-${machine}.img"
    RAW_BOOT_IMG_LATEST="$PKG/$UBOOT_DIR/platform/u-boot-raw-boot.img"

    if [ -f "$TIBOOT3" ] && [ -f "$TISPL" ] && [ -f "$UBOOTIMG" ]; then
        truncate -s "$BOOTIMG_SIZE_BYTES" "$RAW_BOOT_IMG"
        dd if="$TIBOOT3" of="$RAW_BOOT_IMG" bs=512 seek="$BOOT3OFFSET" conv=notrunc status=none
        dd if="$TISPL" of="$RAW_BOOT_IMG" bs=512 seek="$((SPLOFFSET))" conv=notrunc status=none
        dd if="$UBOOTIMG" of="$RAW_BOOT_IMG" bs=512 seek="$((UBOOTOFFSET))" conv=notrunc status=none
        ln -s "$(basename "$RAW_BOOT_IMG")" "$RAW_BOOT_IMG_LATEST"
    else
        echo "W: $0: Cannot make raw boot image, one or more boot binaries missing in $dir" >&2
    fi

    # Config files: N/A
    # > $PKG/DEBIAN/conffiles

    # Postinst actions: N/A

    # Changelog
    CHANGELOG=$PKG/usr/share/doc/$PKGNAME/changelog.gz
    mkdir -p $(dirname $CHANGELOG)
    (
     echo "$PKGNAME ($VERS) unstable; urgency=medium"
     echo "  [ psleng ]"
     echo "  * $PKGNAME binaries"
     # cd build/*/bsp_sources/ti-u-boot
     # git log | sed 's/^./* &/'
     echo
     echo " -- TI (nobody@example.com) $(date -R)"
    ) | gzip -9 > $CHANGELOG

    # Copyright
    COPYRIGHT=$PKG/usr/share/doc/$PKGNAME/copyright
    mkdir -p $(dirname $COPYRIGHT)
    echo 'Copyright (C) 2016-2021 Texas Instruments Incorporated - https://www.ti.com' > $COPYRIGHT

    # The md5sums
    (cd $PKG; find . -type f | grep -v /DEBIAN | xargs md5sum) > $PKG/DEBIAN/md5sums

    # Build $PKGNAME.deb
    fakeroot dpkg-deb --build $PKG

    DEBPKG=${PKGNAME}_${VERS}_${ARCH}.deb
    DST=${DEB_OUT_DIR}/$DEBPKG
    mv -f $PKG.deb $DST
    echo "I: $0: Made $(realpath $DST) from $dir"
    # lintian $DEBPKG

    rm -rf "$PKG"
}

function mkdeb_tpm_assets() {
    # Make a .deb of OP-TEE TPM runtime+assets
    # (tee-supplicant + service + udev rules + TA files)
    VERS=$bsp_version
    PKGNAME=optee-tpm-assets
    ARCH=all
    PKG=$(mktemp -t -d $PKGNAME-debXXXXX)
    chmod go+rx $PKG
    mkdir -p $PKG/DEBIAN

    local optee_dir="${OPTEE_DIR:-${topdir}/build/${distro}/bsp_sources/optee_os}"
    local rt_rootfs="${topdir}/build/${distro}/tisdk-debian-${distro}-${bsp_version}-rootfs"
    local ta_src_dir="${optee_dir}/out/arm-plat-k3/export-ta_arm64/ta"
    local rules_src_dir="${optee_dir}/optee_client/tee-supplicant"
    local teec_lib=""
    local teec_pc=""
    local supp_bin=""
    local supp_unit=""

    # The control file
    cat > $PKG/DEBIAN/control <<-%
	Package: $PKGNAME
	Version: $VERS
	Priority: optional
	Architecture: $ARCH
	Section: misc
	Maintainer: Perle Systems <psleng@perle.com>
	Homepage: https://github.com/psleng
	Description: OP-TEE TPM assets for ${machine}
	 Contains OP-TEE runtime binaries and assets for machine: ${machine},
	 bsp_version: ${bsp_version}, distro: ${distro}.
	 Includes tee-supplicant runtime + systemd unit, udev rules and OP-TEE
	 Trusted Application (.ta) files required by fTPM.
	%

    # Resolve runtime binary and service from preferred locations.
    # Prefer staged rootfs artifacts, fall back to optee_client build outputs.
    for p in \
        "${rt_rootfs}/usr/sbin/tee-supplicant" \
        "${optee_dir}/optee_client/tee-supplicant/tee-supplicant"
    do
        if [ -f "$p" ]; then
            supp_bin="$p"
            break
        fi
    done

    for p in \
        "${rt_rootfs}/usr/lib/systemd/system/tee-supplicant@.service" \
        "${optee_dir}/optee_client/tee-supplicant/tee-supplicant@.service"
    do
        if [ -f "$p" ]; then
            supp_unit="$p"
            break
        fi
    done

    # Resolve libteec static lib + pkg-config metadata.
    # Prefer staged rootfs artifacts, fall back to optee_client build outputs.
    for p in \
        "${rt_rootfs}/usr/lib/libteec.a" \
        "${optee_dir}/optee_client/libteec/libteec.a"
    do
        if [ -f "$p" ]; then
            teec_lib="$p"
            break
        fi
    done

    for p in \
        "${rt_rootfs}/usr/lib/pkgconfig/teec.pc" \
        "${optee_dir}/optee_client/libteec/teec.pc"
    do
        if [ -f "$p" ]; then
            teec_pc="$p"
            break
        fi
    done

    # Validate source artifacts exist
    shopt -s nullglob
    local ta_files=("${ta_src_dir}"/*.ta)
    local rules_files=("${rules_src_dir}"/*.rules)
    local rules_templates=("${rules_src_dir}"/*.rules.in)
    shopt -u nullglob

    if [ ${#ta_files[@]} -eq 0 ]; then
        echo "W: $0: No TPM TA files found at ${ta_src_dir}; skipping ${PKGNAME} package" >&2
        rm -rf "$PKG"
        return 0
    fi

    if [ ${#rules_files[@]} -eq 0 ] && [ ${#rules_templates[@]} -eq 0 ]; then
        echo "W: $0: No tee-supplicant rules sources found at ${rules_src_dir}; skipping ${PKGNAME} package" >&2
        rm -rf "$PKG"
        return 0
    fi

    if [ -z "$supp_bin" ] || [ -z "$supp_unit" ] || [ -z "$teec_lib" ] || [ -z "$teec_pc" ]; then
        echo "W: $0: Missing tee-supplicant runtime artifacts; skipping ${PKGNAME} package" >&2
        echo "W: $0: searched runtime roots: ${rt_rootfs} and ${rules_src_dir}" >&2
        echo "W: $0: tee-supplicant=${supp_bin:-missing} unit=${supp_unit:-missing} libteec=${teec_lib:-missing} teec.pc=${teec_pc:-missing}" >&2
        rm -rf "$PKG"
        return 0
    fi

    # The data
    mkdir -p "$PKG/usr/sbin" "$PKG/usr/lib/systemd/system"
    cp -p "$supp_bin" "$PKG/usr/sbin/tee-supplicant"
    cp -p "$supp_unit" "$PKG/usr/lib/systemd/system/tee-supplicant@.service"

    # fTPM module-load policy ships from optee_client (co-located with the
    # tee-supplicant service + udev rules). Package it into /etc/modprobe.d so
    # tpm_ftpm_tee is not autoloaded before tee-supplicant serves the fTPM TA.
    if [ -f "${rules_src_dir}/tpm_ftpm_tee.conf" ]; then
        mkdir -p "$PKG/etc/modprobe.d"
        cp -p "${rules_src_dir}/tpm_ftpm_tee.conf" "$PKG/etc/modprobe.d/"
    else
        echo "W: $0: ${rules_src_dir}/tpm_ftpm_tee.conf not found; fTPM autoload blacklist NOT packaged (update optee_client psl-master)" >&2
    fi

    mkdir -p "$PKG/usr/lib/pkgconfig"
    cp -p "$teec_lib" "$PKG/usr/lib/libteec.a"
    cp -p "$teec_pc" "$PKG/usr/lib/pkgconfig/teec.pc"

    mkdir -p "$PKG/usr/lib/firmware/optee"
    cp -pr "${ta_src_dir}"/*.ta "$PKG/usr/lib/firmware/optee/"

    mkdir -p "$PKG/etc/udev/rules.d"
    if [ ${#rules_files[@]} -gt 0 ]; then
        cp -pr "${rules_src_dir}"/*.rules "$PKG/etc/udev/rules.d/"
    fi

    # Newer optee_client may only provide template files (*.rules.in).
    # Render them with current upstream defaults from tee-supplicant CMakeLists:
    # CFG_TEE_SUPPL_USER=root, CFG_TEE_GROUP=root, CFG_TEEPRIV_GROUP=root.
    if [ ${#rules_templates[@]} -gt 0 ]; then
        local tpl
        for tpl in "${rules_templates[@]}"; do
            local out
            out="$PKG/etc/udev/rules.d/$(basename "${tpl%.in}")"
            sed \
                -e 's/@CFG_TEE_SUPPL_USER@/root/g' \
                -e 's/@CFG_TEE_GROUP@/root/g' \
                -e 's/@CFG_TEEPRIV_GROUP@/root/g' \
                "$tpl" > "$out"
        done
    fi

    # Mirror udev rules into /usr/etc path used by TI rootfs layout.
    mkdir -p "$PKG/usr/etc/udev/rules.d"
    cp -pr "$PKG/etc/udev/rules.d"/*.rules "$PKG/usr/etc/udev/rules.d/"

    # Changelog
    CHANGELOG=$PKG/usr/share/doc/$PKGNAME/changelog.gz
    mkdir -p $(dirname $CHANGELOG)
    (
     echo "$PKGNAME ($VERS) unstable; urgency=medium"
     echo "  [ psleng ]"
    echo "  * OP-TEE TPM runtime+assets (tee-supplicant + libteec + udev rules + .ta)"
     echo
     echo " -- TI (nobody@example.com) $(date -R)"
    ) | gzip -9 > $CHANGELOG

    # Copyright
    COPYRIGHT=$PKG/usr/share/doc/$PKGNAME/copyright
    mkdir -p $(dirname $COPYRIGHT)
    echo 'Copyright (C) 2016-2021 Texas Instruments Incorporated - https://www.ti.com' > $COPYRIGHT

    # The md5sums
    (cd $PKG; find . -type f | grep -v /DEBIAN | xargs md5sum) > $PKG/DEBIAN/md5sums

    # Build package
    fakeroot dpkg-deb --build $PKG

    DEBPKG=${PKGNAME}_${VERS}_${ARCH}.deb
    DEB_OUT_DIR=${TI_BDEBSTRAP_HOME:-${topdir}/ti-bdebstrap}
    mkdir -p "$DEB_OUT_DIR"
    DST=${DEB_OUT_DIR}/$DEBPKG
    mv -f $PKG.deb $DST
    echo "I: $0: Made $(realpath $DST) from ${ta_src_dir} and ${rules_src_dir}"

    rm -rf "$PKG"
}

function mkdeb_optee_binaries() {
    # Make a .deb of standalone secure boot binaries (ATF + OP-TEE core)
    VERS=$bsp_version
    ARCH=$(dpkg-architecture -q DEB_BUILD_ARCH)
    PKGNAME=optee-binaries
    PKG=$(mktemp -t -d $PKGNAME-debXXXXX)
    chmod go+rx $PKG
    mkdir -p $PKG/DEBIAN

    local optee_dir="${OPTEE_DIR:-${topdir}/build/${distro}/bsp_sources/optee_os}"
    local tfa_dir="${TFA_DIR:-${topdir}/build/${distro}/bsp_sources/trusted-firmware-a}"
    local optee_core_dir="${optee_dir}/out/arm-plat-k3/core"
    local tfa_release_dir="${tfa_dir}/build/k3/${platform}/release"
    local out_dir="$PKG/usr/lib/optee/platform/${machine}"

    cat > $PKG/DEBIAN/control <<-%
	Package: $PKGNAME
	Version: $VERS
	Priority: optional
	Architecture: $ARCH
	Section: misc
	Maintainer: Perle Systems <psleng@perle.com>
	Homepage: https://github.com/psleng
	Description: Standalone OP-TEE/ATF binaries for ${machine}
	 Contains OP-TEE core and ATF binaries extracted from BSP build outputs.
	 machine: ${machine}
	 bsp_version: ${bsp_version}
	 distro: ${distro}
	%

    mkdir -p "$out_dir"

    local copied=0
    local src
    for src in \
        "${tfa_release_dir}/bl31.bin" \
        "${optee_core_dir}/tee.bin" \
        "${optee_core_dir}/tee-raw.bin" \
        "${optee_core_dir}/tee-pager_v2.bin" \
        "${optee_core_dir}/tee-pageable_v2.bin" \
        "${optee_core_dir}/tee-header_v2.bin"
    do
        if [ -f "$src" ]; then
            cp -p "$src" "$out_dir/"
            copied=$((copied + 1))
        else
            echo "W: $0: Missing secure binary $src; continuing" >&2
        fi
    done

    if [ "$copied" -eq 0 ]; then
        echo "W: $0: No OP-TEE/ATF binaries found; skipping ${PKGNAME} package" >&2
        rm -rf "$PKG"
        return 0
    fi

    ln -sfn "platform/${machine}" "$PKG/usr/lib/optee/current"

    CHANGELOG=$PKG/usr/share/doc/$PKGNAME/changelog.gz
    mkdir -p $(dirname $CHANGELOG)
    (
     echo "$PKGNAME ($VERS) unstable; urgency=medium"
     echo "  [ psleng ]"
     echo "  * Standalone OP-TEE/ATF binaries (bl31 + tee core images)"
     echo
     echo " -- TI (nobody@example.com) $(date -R)"
    ) | gzip -9 > $CHANGELOG

    COPYRIGHT=$PKG/usr/share/doc/$PKGNAME/copyright
    mkdir -p $(dirname $COPYRIGHT)
    echo 'Copyright (C) 2016-2021 Texas Instruments Incorporated - https://www.ti.com' > $COPYRIGHT

    (cd $PKG; find . -type f | grep -v /DEBIAN | xargs md5sum) > $PKG/DEBIAN/md5sums

    fakeroot dpkg-deb --build $PKG

    DEBPKG=${PKGNAME}_${VERS}_${ARCH}.deb
    DEB_OUT_DIR=${TI_BDEBSTRAP_HOME:-${topdir}/ti-bdebstrap}
    mkdir -p "$DEB_OUT_DIR"
    DST=${DEB_OUT_DIR}/$DEBPKG
    mv -f $PKG.deb $DST
    echo "I: $0: Made $(realpath $DST) from ${tfa_release_dir} and ${optee_core_dir}"

    rm -rf "$PKG"
}

export topdir="${NEXUS_ROOT:-$(git rev-parse --show-toplevel)}"

# Parse args
ARGS=$(getopt --options='' --longoptions=repo:,ubootonly --name "$0" -- "$@") || exit 1
eval set -- "$ARGS"
unset ARGS
while :; do
    case "$1" in
    --repo)         shift;; # Ignore
    --ubootonly)    ubootonly=1;;
    --)             shift; break;;
    *)              echo Cannot parse "$1"; exit 1;;
    esac
    shift
done

source ${topdir}/scripts/setup.sh
source ${topdir}/scripts/common.sh
source ${topdir}/scripts/build_bsp.sh
source ${topdir}/scripts/build_distroiGOS.sh

if [ "$EUID" -ne 0 ] ; then
    echo "Failed to run: requires root privileges"
    echo "Exiting"
    exit 1
fi

# exit if no arguments are passed
if [ "$#" -ne 0 ]; then
    builds="$@"
else
    echo "build.sh: missing operand"
    echo "Specify one or more builds from the \"builds.toml\" file."
    exit 1
fi

mkdir -p ${topdir}/build

for build in ${builds}
do

    echo "${build}"

    validate_section "Build" ${build} "${topdir}/builds.toml"

    machine=($(read_build_config ${build} machine))
    distro_codename=($(read_build_config ${build} distro_codename))
    rt_linux=($(read_build_config ${build} rt_linux))

    if [ ${rt_linux} == "true" ]; then
        distro=${distro_codename}-rt-${machine}
    else
        distro=${distro_codename}-${machine}
    fi

    bsp_version=($(read_bsp_config ${distro} bsp_version))
    platform=($(read_machine_config ${machine} atf_target_board ${bsp_version}))

    export host_arch=`uname -m`
    export native_build=false
    export cross_compile=aarch64-none-linux-gnu-
    if [ "$host_arch" == "aarch64" ]; then
        native_build=true
        cross_compile=
    fi

    echo "machine: ${machine}"
    echo "bsp_version: ${bsp_version}"
    echo "distro: ${distro}"
    echo "host_arch: ${host_arch}"

    setup_build_tools

    setup_log_file "${build}"

    validate_build ${machine} ${bsp_version} ${distro_codename}/${distro}.yaml

    #generate_rootfs ${distro} ${distro_codename} ${machine} ${bsp_version}

    uboot=${topdir}/build/${distro}/tisdk-debian-${distro}-${bsp_version}-boot
    ubootfile=$uboot/u-boot.img

    # Build BSP when either u-boot payload or OP-TEE runtime/asset inputs are missing.
    # This guarantees --ubootonly can emit BOTH:
    #   - u-boot-<machine>_<ver>_<arch>.deb
    #   - optee-tpm-assets_<ver>_all.deb
    optee_dir=${topdir}/build/${distro}/bsp_sources/optee_os
    rt_rootfs=${topdir}/build/${distro}/tisdk-debian-${distro}-${bsp_version}-rootfs
    ta_glob=${optee_dir}/out/arm-plat-k3/export-ta_arm64/ta/*.ta
    rules_glob=${optee_dir}/optee_client/tee-supplicant/*.rules
    rules_tpl_glob=${optee_dir}/optee_client/tee-supplicant/*.rules.in
    supp_bin_rootfs=${rt_rootfs}/usr/sbin/tee-supplicant
    supp_bin_src=${optee_dir}/optee_client/tee-supplicant/tee-supplicant
    supp_unit_rootfs=${rt_rootfs}/usr/lib/systemd/system/tee-supplicant@.service
    supp_unit_src=${optee_dir}/optee_client/tee-supplicant/tee-supplicant@.service
    bl31_file=${topdir}/build/${distro}/bsp_sources/trusted-firmware-a/build/k3/${platform}/release/bl31.bin
    tee_pager_file=${optee_dir}/out/arm-plat-k3/core/tee-pager_v2.bin

    uboot_mode_file=${topdir}/build/${distro}/uboot-build-mode
    want_uboot_mode=$(uboot_build_mode)

    need_bsp_build=0
    if [ ! -f "$ubootfile" ]; then
        need_bsp_build=1
        echo "I: $0: build_bsp required - missing $ubootfile"
    fi
    if [ "$(cat "$uboot_mode_file" 2>/dev/null)" != "$want_uboot_mode" ]; then
        need_bsp_build=1
        echo "I: $0: build_bsp required - u-boot build mode changed ($(cat "$uboot_mode_file" 2>/dev/null || echo none) -> ${want_uboot_mode%% *})"
    fi
    if ! compgen -G "$ta_glob" > /dev/null; then
        need_bsp_build=1
        echo "I: $0: build_bsp required - missing TPM TA artifacts ($ta_glob)"
    fi
    if ! compgen -G "$rules_glob" > /dev/null && ! compgen -G "$rules_tpl_glob" > /dev/null; then
        need_bsp_build=1
        echo "I: $0: build_bsp required - missing tee-supplicant rules ($rules_glob or $rules_tpl_glob)"
    fi
    if [ ! -f "$supp_bin_rootfs" ] && [ ! -f "$supp_bin_src" ]; then
        need_bsp_build=1
        echo "I: $0: build_bsp required - missing tee-supplicant binary"
    fi
    if [ ! -f "$supp_unit_rootfs" ] && [ ! -f "$supp_unit_src" ]; then
        need_bsp_build=1
        echo "I: $0: build_bsp required - missing tee-supplicant service unit"
    fi
    if [ ! -f "$bl31_file" ] || [ ! -f "$tee_pager_file" ]; then
        need_bsp_build=1
        echo "I: $0: build_bsp required - missing secure binaries (bl31/tee-pager)"
    fi

    if [ "$need_bsp_build" -eq 1 ]; then
        rm -rf "$uboot" "$uboot_mode_file"
        echo "I: $0: running build_bsp ${distro} ${machine} ${bsp_version}"
        build_bsp ${distro} ${machine} ${bsp_version}
        [ -f "$ubootfile" ] && echo "$want_uboot_mode" > "$uboot_mode_file"
    else
        echo "I: $0: skipping build_bsp - uboot and TPM asset inputs already present"
    fi
    mkdeb $uboot
    mkdeb_tpm_assets
    mkdeb_optee_binaries

    if [ "$ubootonly" = 1 ]; then
        echo "I: $0: skipping package_and_clean because of --ubootonly"
    else
        FS=${topdir}/build/fs
        if [ -d "$FS" ]; then
            echo "I: $0: running package_and_clean ${distro} ${bsp_version}"
            # Note: this deletes the above $uboot
            package_and_clean ${distro} ${bsp_version}
        else
            echo "E: $0: $FS missing; cannot run package_and_clean"
            exit 2
        fi
    fi

done
