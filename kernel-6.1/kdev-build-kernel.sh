#!/bin/bash
set -xeo pipefail

KERNEL_DIR="$(cd "$(dirname "$0")" && pwd)"
TOP_DIR="$(cd "${KERNEL_DIR}/.." && pwd)"

KERNEL_DEFCONFIG="${KERNEL_DEFCONFIG:-rockchip_defconfig android-14.config rk3588.config seavo_cb_a01_a.config}"
KERNEL_DTS="${KERNEL_DTS:-rk3588-seavo-cb-a01-a}"
JOBS="${JOBS:-$(nproc)}"

cd "${KERNEL_DIR}"

make CROSS_COMPILE=aarch64-linux-gnu- LLVM=1 LLVM_IAS=1 ARCH=arm64 ${KERNEL_DEFCONFIG}
make CROSS_COMPILE=aarch64-linux-gnu- LLVM=1 LLVM_IAS=1 ARCH=arm64 "${KERNEL_DTS}.img" -j"${JOBS}"

rm -f "${KERNEL_DIR}/boot.img"

KERNEL="${KERNEL_DIR}/arch/arm64/boot/Image"
RAMDISK="${KERNEL_DIR}/ramdisk.img"
DTB="${KERNEL_DIR}/arch/arm64/boot/dts/rockchip/${KERNEL_DTS}.dtb"
SECOND_STAGE="${KERNEL_DIR}/resource.img"
CMDLINE="console=ttyFIQ0 firmware_class.path=/vendor/etc/firmware init=/init rootwait ro loop.max_part=7 printk.devkmsg=on kvm-arm.mode=none androidboot.console=ttyFIQ0 androidboot.wificountrycode=CN androidboot.hardware=rk30board androidboot.boot_devices=fe2e0000.mmc androidboot.selinux=permissive"

python3 "${TOP_DIR}/RKTools/linux/Linux_Pack_Firmware/mkbootimg_v2.py" \
    --kernel "${KERNEL}" \
    --ramdisk "${RAMDISK}" \
    --dtb "${DTB}" \
    --cmdline "${CMDLINE}" \
    --os_version 15.0.0 \
    --os_patch_level 2025-02 \
    --second "${SECOND_STAGE}" \
    --header_version 2 \
    --output "${KERNEL_DIR}/boot.img"

ls -lha "${KERNEL_DIR}/boot.img" "${KERNEL}" "${DTB}" "${SECOND_STAGE}"
