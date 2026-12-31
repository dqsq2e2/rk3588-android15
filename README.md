# RK3588 Android 15 Cloud Build Template

Reusable kernel-only cloud-build repository for adapting RK3588 boards to **Android 15 (API 35)** without uploading a full ~150 GB AOSP tree.

Base userspace partition images are published in Release [`android15_base_image`](https://github.com/dqsq2e2/rk3588-android15/releases/tag/android15_base_image), while this repository tracks only the kernel source (`kernel-6.1`), out-of-tree Wi-Fi drivers (`external/wifi_driver`), packing tools, and GitHub Actions workflows.

## Base Firmware Audit (`android15_base_image`)

Extracted from official ALIENTEK `ATK-DLRK3588` Android 15 firmware (`2hdmi_update.img`) and SDK (`atk-rk3588_android15_release_v1.0_20260722`):

| Item | Value |
|---|---|
| Android Version | Android 15 (`AP4A.250205.002.C1`, API 35, Security Patch `2025-02-05`) |
| ABI | 64-bit only (`arm64-v8a`) |
| Kernel | Linux **6.1.118** (`kernel-6.1`, non-GKI monolithic, `CONFIG_MODVERSIONS=y`) |
| Boot / Partition Model | Non-A/B, single `boot.img` (header v2), AVB disabled, SELinux permissive |
| `super.img` Size & Format | 1.78 GiB sparse (`3.04 GiB` raw); **all 8 dynamic partitions are `ext4`** |
| Dynamic Partitions | `system` (1093 MiB), `system_ext` (180 MiB), `vendor` (269 MiB), `vendor_dlkm` (20 MiB), `product` (269 MiB), `odm` (0.84 MiB), `system_dlkm` (0.25 MiB), `odm_dlkm` (0.25 MiB) |
| Built-in Wireless HALs | Wi-Fi: `rtk`, `bcm`, `aic`, `bes`, `skw` + `librkwifi-ctrl.so`; Bluetooth: `libbt-vendor-realtek.so` (`rtkbt.conf`), `libbt-vendor-seekwave.so`; 335 firmware blobs in `/vendor/etc/firmware` |
| GPU / Display / Media | Mali-G610 (`libGLES_mali.so`), Gralloc4 AIDL, HWC3 (`composer3`), Rockchip C2 VPU, HDMI-IN (`tv.input`), RK Ethernet & HDMI settings |
| Defaults | `persist.sys.locale=zh-CN`, `persist.sys.timezone=Asia/Shanghai`, `ro.lockscreen.disable.default=true`, `adb` enabled |

## Repository Structure

```text
.
├── .github/workflows/atk-dlrk3588-android15.yml   # Cloud CI: kernel + wifi modules + image pack
├── kernel-6.1/                                    # Linux 6.1.118 Android 15 kernel source
│   ├── kdev-build-kernel.sh                       # Kernel + Wi-Fi .ko + boot.img builder
│   └── ramdisk.img                                # Official first-stage Android 15 ramdisk
├── external/wifi_driver/                          # Out-of-tree Wi-Fi drivers (bcmdhd/aic8800/rtl8733bu/rtl8852be/rtl8852bs/rtl8822cs/infineon/skw/swt6621s)
├── RKTools/linux/Linux_Pack_Firmware/rockdev/     # Rockchip afptool / rkImageMaker
├── update-template/
│   ├── grow-userdata.c                            # First-stage userdata GPT auto-expander for raw GPT dual-mode images
│   ├── parameter.txt                              # Official partition table
│   └── package-file                               # Official RKAF package manifest
└── build-update.sh                                # Reference ATK-DLRK3588 update.img packer
```

## Adapting a New RK3588 Board

1. Branch from `master`:
   ```bash
   git checkout -b <board-name>
   ```
2. Add the board DTS under `kernel-6.1/arch/arm64/boot/dts/rockchip/` and config fragment under `kernel-6.1/kernel/configs/<board>.config`.
3. Update `kernel-6.1/kdev-build-kernel.sh` with the target `KERNEL_DTS` and `KERNEL_DEFCONFIG`.
4. For boards booting via **mainline U-Boot / RKdev** (without OP-TEE):
   - In `build-update.sh`, remove FBE flags (`inlinecrypt`, `fileencryption`, `keydirectory`) from both `ramdisk/fstab.rk30board` and `vendor/etc/fstab.rk30board`.
   - Comment out `wait_for_optee` / `start tee-supplicant` in `vendor/etc/init/hw/init.mount_all.rc` and disable `tee-supplicant` in `vendor/etc/init/init.tee-supplicant.rc`.
   - Wrap `/init` with `update-template/grow-userdata.c` to auto-expand `userdata` on first boot.
   - Update `vendor/build.prop` display priority (`vendor.hwc.device.primary`) and board identity props across all `ext4` partitions inside `super.img`.
5. Push the branch to trigger GitHub Actions (`all` / `kernel` / `android`).
