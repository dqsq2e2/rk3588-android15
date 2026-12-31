#!/bin/bash
set -euo pipefail

WORKDIR=$(pwd)
OUTPUT_DIR="${WORKDIR}/rockdev"
REPO="${GITHUB_REPOSITORY:-dqsq2e2/rk3588-android15}"
BASE_URL="https://github.com/${REPO}/releases/download/android15_base_image"
RKDEV_URL="https://github.com/dqsq2e2/RKdev-boards/releases/download/tvi2211r-emmc-2026-v12.30-r1/tvi2211r-v1-emmc-12.30-r1.zip"

mkdir -p "${OUTPUT_DIR}"
WORK=$(mktemp -d /builder/dualmode.XXXXXXXX 2>/dev/null || mktemp -d /var/tmp/dualmode.XXXXXXXX)
LOOPS=()
cleanup() {
    for m in "${WORK}/mnt"/*; do
        if [ -d "$m" ] && mountpoint -q "$m"; then umount "$m" || true; fi
    done
    for lp in "${LOOPS[@]}"; do
        losetup -d "$lp" 2>/dev/null || true
    done
    rm -rf -- "${WORK}"
}
trap cleanup EXIT

mkdir -p "${WORK}/dl" "${WORK}/ramdisk" "${WORK}/mnt"

echo "=== 1. Gather TVI2211R kernel, DTB, RKdev mainline U-Boot, and Android 15 base partitions ==="
if [ -f /builder/release/Image ] && [ -f /builder/release/rk3588-techvision-tvi2211r.dtb ]; then
    cp -a /builder/release/Image "${WORK}/dl/Image"
    cp -a /builder/release/rk3588-techvision-tvi2211r.dtb "${WORK}/dl/rk3588-techvision-tvi2211r.dtb"
    cp -a /builder/release/boot.img "${WORK}/dl/boot.img"
else
    wget -q -c -O "${WORK}/dl/Image" "https://github.com/${REPO}/releases/download/tvi2211r_kernel/Image"
    wget -q -c -O "${WORK}/dl/rk3588-techvision-tvi2211r.dtb" "https://github.com/${REPO}/releases/download/tvi2211r_kernel/rk3588-techvision-tvi2211r.dtb"
    wget -q -c -O "${WORK}/dl/boot.img" "https://github.com/${REPO}/releases/download/tvi2211r_kernel/boot.img"
fi

wget -q -c -O "${WORK}/dl/rkdev.zip" "${RKDEV_URL}"

for part in misc.img dtbo.img vbmeta.img recovery.img baseparameter.img super.img; do
    wget -q -c -O "${WORK}/dl/${part}" "${BASE_URL}/${part}"
done

echo "=== 2. Build static ARM64 userdata GPT auto-expander & patch Android 15 ramdisk ==="
aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror -static -o "${WORK}/grow-userdata" "${WORKDIR}/update-template/grow-userdata.c"
aarch64-linux-gnu-strip "${WORK}/grow-userdata"

(cd "${WORK}/ramdisk" && gzip -dc "${WORKDIR}/kernel-6.1/ramdisk.img" | cpio -idmu --quiet)
test -x "${WORK}/ramdisk/init"
mv "${WORK}/ramdisk/init" "${WORK}/ramdisk/init.real"
install -m 0750 "${WORK}/grow-userdata" "${WORK}/ramdisk/init"

python3 - "${WORK}/ramdisk/fstab.rk30board" "${WORK}/ramdisk/system/etc/ramdisk/build.prop" <<'PY'
from pathlib import Path
import re, sys

p = Path(sys.argv[1])
s = p.read_text()
s = re.sub(r",inlinecrypt\b", "", s)
s = re.sub(r",fileencryption=[^,\s]+", "", s)
s = re.sub(r",keydirectory=[^,\s]+", "", s)
p.write_text(s)

rp = Path(sys.argv[2])
if rp.is_file():
    rs = rp.read_text()
    rs = re.sub(r"^ro\.product\.bootimage\.brand=.*$", "ro.product.bootimage.brand=Techvision", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.manufacturer=.*$", "ro.product.bootimage.manufacturer=Techvision", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.model=.*$", "ro.product.bootimage.model=TVI2211R", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.device=.*$", "ro.product.bootimage.device=tvi2211r", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.name=.*$", "ro.product.bootimage.name=tvi2211r", rs, flags=re.M)
    for src_tok, dst_tok in (
        ("Alientek", "Techvision"), ("alientek", "techvision"), ("alient", "techvision"),
        ("ATK-DLRK3588", "TVI2211R"), ("ATK_DLRK3588", "tvi2211r"),
    ):
        rs = rs.replace(src_tok, dst_tok)
    rp.write_text(rs)
    print("Updated ramdisk build.prop identity to Techvision TVI2211R")
PY

(cd "${WORK}/ramdisk" && find . | sort | cpio -o -H newc --quiet | gzip -n -9 > "${WORK}/ramdisk.img")

echo "=== 3. Unsparse super.img & adapt partitions (branding, AP6212A Wi-Fi/BT HAL, OP-TEE/FBE, HWC) ==="
simg2img "${WORK}/dl/super.img" "${WORK}/super.raw"

python3 - "${WORK}/super.raw" "${WORK}/lp.env" <<'PY'
import struct, sys
from pathlib import Path
with open(sys.argv[1], "rb") as f:
    f.seek(12288)
    m = f.read(65536)
    _, _, _, hdr_sz = struct.unpack_from("<IHHI", m, 0)
    p_off, p_cnt, p_esz = struct.unpack_from("<III", m, 80)
    e_off, e_cnt, e_esz = struct.unpack_from("<III", m, 92)
    extents = [struct.unpack_from("<QIQI", m, hdr_sz + e_off + i * e_esz) for i in range(e_cnt)]
    lines = []
    targets = ("system", "system_dlkm", "system_ext", "vendor", "vendor_dlkm", "odm", "odm_dlkm", "product")
    for i in range(p_cnt):
        pb = hdr_sz + p_off + i * p_esz
        name = m[pb:pb+36].split(b"\0", 1)[0].decode("ascii", "replace")
        _, first_ext, num_ext, _ = struct.unpack_from("<IIII", m, pb+36)
        if name in targets and num_ext == 1:
            sec_cnt, _, start_sec, _ = extents[first_ext]
            lines.append(f"LP_{name}_OFF={start_sec * 512}")
            lines.append(f"LP_{name}_SZ={sec_cnt * 512}")
    Path(sys.argv[2]).write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
PY
source "${WORK}/lp.env"

BUILD_YMD=$(date +%Y%m%d)

for lp_part in system system_dlkm system_ext odm odm_dlkm product vendor_dlkm; do
    off_var="LP_${lp_part}_OFF"
    sz_var="LP_${lp_part}_SZ"
    if [ -z "${!off_var:-}" ]; then continue; fi
    ploop=$(losetup --find --show --offset "${!off_var}" --sizelimit "${!sz_var}" "${WORK}/super.raw")
    LOOPS+=("$ploop")
    pfs=$(blkid -o value -s TYPE "$ploop" || true)
    if [ "$pfs" = "ext4" ]; then
        mkdir -p "${WORK}/mnt/${lp_part}"
        mount -o rw "$ploop" "${WORK}/mnt/${lp_part}"
        python3 - "${WORK}/mnt/${lp_part}" "${lp_part}" "${BUILD_YMD}" <<'PY'
import re, sys
from pathlib import Path

root = Path(sys.argv[1])
part = sys.argv[2]
ymd = sys.argv[3]

def write_no_grow(path: Path, new_text: str):
    old_bytes = path.read_bytes()
    max_bytes = ((len(old_bytes) + 4095) // 4096) * 4096
    data = new_text.encode()
    if len(data) > max_bytes:
        lines = new_text.splitlines(keepends=True)
        out = []
        excess = len(data) - max_bytes
        for ln in lines:
            if excess > 0 and ln.lstrip().startswith("#"):
                excess -= len(ln.encode())
                continue
            out.append(ln)
        data = "".join(out).encode()
        assert len(data) <= max_bytes, f"{path}: grew past block boundary {len(data)} > {max_bytes}"
    with path.open("r+b") as f:
        f.write(data)
        f.truncate(len(data))

for rel in ("build.prop", "etc/build.prop", "system/build.prop"):
    bp = root / rel
    if not bp.is_file():
        continue
    s = bp.read_text()
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.brand)=.*$", r"\1=Techvision", s, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.manufacturer)=.*$", r"\1=Techvision", s, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.model)=.*$", r"\1=TVI2211R", s, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.device)=.*$", r"\1=tvi2211r", s, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.name)=.*$", r"\1=tvi2211r", s, flags=re.M)
    s2 = re.sub(r"^(ro\.build\.product)=.*$", r"\1=tvi2211r", s, flags=re.M)
    s2 = re.sub(r"^(ro\.build\.display\.id)=.*$", rf"\1=TVI2211R-android-15-v{ymd}", s, flags=re.M)
    for src_tok, dst_tok in (
        ("Alientek", "Techvision"), ("alientek", "techvision"), ("alient", "techvision"),
        ("ATK-DLRK3588", "TVI2211R"), ("ATK_DLRK3588", "tvi2211r"),
    ):
        s2 = s2.replace(src_tok, dst_tok)
    if s2 != s:
        write_no_grow(bp, s2)
        print(f"Patched {part}/{rel} in-place ({len(s)} -> {len(bp.read_bytes())} B)")
PY
        if [ "$lp_part" = "vendor_dlkm" ] && [ -f "${WORK}/mnt/${lp_part}/lib/modules/modules.load" ]; then
            : > "${WORK}/mnt/${lp_part}/lib/modules/modules.load"
        fi
        sync
        umount "${WORK}/mnt/${lp_part}"
        e2fsck -fy "$ploop" || [ "$?" = 1 ]
    fi
    losetup -d "$ploop"
    LOOPS=()
done

if [ -n "${LP_vendor_OFF:-}" ]; then
    vloop=$(losetup --find --show --offset "${LP_vendor_OFF}" --sizelimit "${LP_vendor_SZ}" "${WORK}/super.raw")
    LOOPS+=("$vloop")
    vfs=$(blkid -o value -s TYPE "$vloop" || true)
    echo "Android 15 vendor filesystem: ${vfs}"
    if [ "$vfs" = "ext4" ]; then
        mkdir -p "${WORK}/mnt/vendor"
        mount -o rw "$vloop" "${WORK}/mnt/vendor"
        df -h "${WORK}/mnt/vendor"
        ls -la "${WORK}/mnt/vendor/lib64/libbt-vendor"* "${WORK}/mnt/vendor/etc/firmware/fw_bcm43438"* 2>/dev/null || true

        # Free unused non-TVI firmware blobs so Broadcom libbt-vendor.so & AP6212A blobs fit cleanly
        python3 - "${WORK}/mnt/vendor" <<'PY'
import os, sys
from pathlib import Path
vendor = Path(sys.argv[1])
def free_bytes(path: Path) -> int:
    st = os.statvfs(path)
    return st.f_bavail * st.f_frsize
fw_dir = vendor / "etc/firmware"
if fw_dir.is_dir() and free_bytes(vendor) < 1024 * 1024:
    for pattern in ("fw_bcm43752*", "fw_bcm4359*", "fw_bcm4356*", "fw_bcm43456*", "fw_bcm43455*", "fw_cyw*", "fmacfw_8800*", "rtl8852*"):
        for cand in sorted(fw_dir.glob(pattern)):
            if cand.is_file():
                sz = cand.stat().st_size
                cand.unlink()
                print(f"Freed unused firmware {cand.name} ({sz} B)")
                if free_bytes(vendor) >= 1024 * 1024:
                    break
        if free_bytes(vendor) >= 1024 * 1024:
            break
print(f"Vendor free space: {free_bytes(vendor) // 1024} KiB")
PY

        # Build & install 64-bit Broadcom libbt-vendor.so (android15_base_image only shipped Realtek/SeekWave)
        if [ ! -f "${WORK}/mnt/vendor/lib64/libbt-vendor.so" ]; then
            echo "Building 64-bit Broadcom libbt-vendor.so from Android 15 SDK source via Android NDK"
            NDK_ROOT="${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_HOME:-}}"
            if [ -z "${NDK_ROOT}" ] || [ ! -d "${NDK_ROOT}" ]; then
                NDK_ROOT=$(ls -d /usr/local/lib/android/sdk/ndk/* 2>/dev/null | sort -V | tail -n1 || true)
            fi
            test -n "${NDK_ROOT}" && test -d "${NDK_ROOT}"
            TOOLCHAIN="${NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64/bin"
            NDK_CC=$(ls "${TOOLCHAIN}"/aarch64-linux-android3*-clang 2>/dev/null | sort -V | tail -n1)
            test -x "${NDK_CC}"
            BRCM_BUILD="${WORK}/brcm_bt_build"
            mkdir -p "${BRCM_BUILD}/shim/cutils" "${BRCM_BUILD}/shim/utils"
            cp -a "${WORKDIR}/update-template/libbt-brcm/shim/"* "${BRCM_BUILD}/shim/"
            cat > "${BRCM_BUILD}/shim/cutils/properties.h" <<'H'
#ifndef _SHIM_CUTILS_PROPERTIES_H
#define _SHIM_CUTILS_PROPERTIES_H
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/system_properties.h>
#define PROPERTY_VALUE_MAX PROP_VALUE_MAX
#define PROPERTY_KEY_MAX   PROP_NAME_MAX
static inline int property_get(const char *key, char *value, const char *default_value) {
    int len = __system_property_get(key, value);
    if (len > 0) return len;
    if (default_value) {
        size_t n = strlen(default_value);
        if (n >= PROPERTY_VALUE_MAX) n = PROPERTY_VALUE_MAX - 1;
        memcpy(value, default_value, n);
        value[n] = '\0';
        return (int)n;
    }
    value[0] = '\0';
    return 0;
}
static inline int property_set(const char *key, const char *value) {
    (void)key; (void)value;
    return 0;
}
#endif
H
            cat > "${BRCM_BUILD}/shim/utils/Log.h" <<'H'
#ifndef _SHIM_UTILS_LOG_H
#define _SHIM_UTILS_LOG_H
#include <android/log.h>
#include <signal.h>
#include <stdbool.h>
#include <stdarg.h>
#include <stdint.h>
#include <sys/time.h>
#ifndef LOG_TAG
#define LOG_TAG "bt_vendor"
#endif
#define ALOGV(...) __android_log_print(ANDROID_LOG_VERBOSE, LOG_TAG, __VA_ARGS__)
#define ALOGD(...) __android_log_print(ANDROID_LOG_DEBUG,   LOG_TAG, __VA_ARGS__)
#define ALOGI(...) __android_log_print(ANDROID_LOG_INFO,    LOG_TAG, __VA_ARGS__)
#define ALOGW(...) __android_log_print(ANDROID_LOG_WARN,    LOG_TAG, __VA_ARGS__)
#define ALOGE(...) __android_log_print(ANDROID_LOG_ERROR,   LOG_TAG, __VA_ARGS__)
#endif
H
            BRCM_DIR="${WORKDIR}/update-template/libbt-brcm"
            bash "${BRCM_DIR}/gen-buildcfg.sh" "${BRCM_DIR}/include/vnd_rksdk.txt" "${BRCM_BUILD}/shim/vnd_buildcfg.h"
            sed -i 's|"/dev/ttyS0"|"/dev/ttyS9"|' "${BRCM_BUILD}/shim/vnd_buildcfg.h"
            "${NDK_CC}" -O2 -fPIC -shared -Wno-everything -D_GNU_SOURCE -DANDROID -DHAS_NO_BDROID_BUILDCFG \
                -I"${BRCM_BUILD}/shim" -I"${BRCM_DIR}/include" \
                "${BRCM_DIR}/src/bt_vendor_brcm.c" \
                "${BRCM_DIR}/src/hardware.c" \
                "${BRCM_DIR}/src/userial_vendor.c" \
                "${BRCM_DIR}/src/upio.c" \
                "${BRCM_DIR}/src/conf.c" \
                -L"${WORK}/mnt/vendor/lib64" -lrkwifi-ctrl -llog \
                -Wl,--no-undefined -Wl,-soname,libbt-vendor.so \
                -o "${BRCM_BUILD}/libbt-vendor.so"
            "${TOOLCHAIN}/llvm-strip" --strip-unneeded "${BRCM_BUILD}/libbt-vendor.so"
            install -m 0644 "${BRCM_BUILD}/libbt-vendor.so" "${WORK}/mnt/vendor/lib64/libbt-vendor.so"
            REF_SO="${WORK}/mnt/vendor/lib64/libbt-vendor-realtek.so"
            if [ -f "${REF_SO}" ]; then
                SECTX=$(getfattr --only-values -n security.selinux "${REF_SO}" 2>/dev/null | tr -d "\0" || true)
                if [ -n "${SECTX}" ]; then
                    setfattr -n security.selinux -v "${SECTX}" "${WORK}/mnt/vendor/lib64/libbt-vendor.so" || true
                fi
            fi
            echo "Installed built lib64/libbt-vendor.so ($(stat -c%s "${WORK}/mnt/vendor/lib64/libbt-vendor.so") B)"
            readelf -d "${WORK}/mnt/vendor/lib64/libbt-vendor.so" | grep NEEDED || true
            readelf -Ws "${WORK}/mnt/vendor/lib64/libbt-vendor.so" | grep BLUETOOTH_VENDOR_LIB_INTERFACE
        fi

        python3 - "${WORK}/mnt/vendor" "${WORKDIR}/update-template/firmware" "${BUILD_YMD}" <<'PY'
import os, re, subprocess, sys
from pathlib import Path

vendor = Path(sys.argv[1])
fw_src = Path(sys.argv[2])
ymd = sys.argv[3]

def write_inplace(path: Path, data: bytes):
    with path.open("r+b") as f:
        f.write(data)
        f.truncate(len(data))

def copy_selinux_from(ref: Path, dst: Path):
    try:
        ctx = subprocess.check_output(
            ["getfattr", "--only-values", "-n", "security.selinux", str(ref)],
            stderr=subprocess.DEVNULL,
        )
        if ctx:
            subprocess.run(
                ["setfattr", "-n", "security.selinux", "-v", ctx.decode("utf-8", "ignore").rstrip("\x00"), str(dst)],
                check=False,
            )
    except Exception:
        pass

bt_conf = vendor / "etc/bluetooth/bt_vendor.conf"
if bt_conf.is_file():
    s = bt_conf.read_text()
    s2 = re.sub(r"^UartPort\s*=\s*/dev/ttyS[0-9]+", "UartPort = /dev/ttyS9", s, flags=re.M)
    write_inplace(bt_conf, s2.encode())
    print("Patched bt_vendor.conf -> /dev/ttyS9")

fw_dir = vendor / "etc/firmware"
assert (fw_dir / "fw_bcm43438a1.bin").is_file(), "missing fw_bcm43438a1.bin in base vendor"
fw_ref = fw_dir / "fw_bcm43438a1.bin"
for fname in ("bcm43438a1.hcd", "nvram_ap6212a.txt"):
    src = fw_src / fname
    dst = fw_dir / fname
    if src.is_file():
        data = src.read_bytes()
        if dst.is_file():
            write_inplace(dst, data)
        else:
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(data)
            os.chmod(dst, 0o644)
            copy_selinux_from(fw_ref, dst)
        print(f"Installed {fname} ({len(data)} B)")

insmod_cfg = vendor / "etc/init.insmod.cfg"
if insmod_cfg.is_file():
    write_inplace(insmod_cfg, b"# TVI2211R drivers are built into kernel\n")
    print("Cleared vendor/etc/init.insmod.cfg")

mount_rc = vendor / "etc/init/hw/init.mount_all.rc"
if mount_rc.is_file():
    s = mount_rc.read_text()
    s2 = re.sub(r"^([ \t]*exec_start wait_for_optee)", r"#\1", s, flags=re.M)
    s2 = re.sub(r"^([ \t]*start tee-supplicant)", r"#\1", s2, flags=re.M)
    if s2 != s:
        write_inplace(mount_rc, s2.encode())
        print("Commented out wait_for_optee and tee-supplicant in init.mount_all.rc")

tee_rc = vendor / "etc/init/init.tee-supplicant.rc"
if tee_rc.is_file():
    s = tee_rc.read_text()
    s2 = re.sub(r"^([ \t]*start tee-supplicant)", r"#\1", s, flags=re.M)
    if "disabled" not in s2:
        s2 = re.sub(r"^(service tee-supplicant .*)$", r"\1\n    disabled", s2, flags=re.M)
    if s2 != s:
        write_inplace(tee_rc, s2.encode())
        print("Disabled tee-supplicant respawn in init.tee-supplicant.rc")

fstab = vendor / "etc/fstab.rk30board"
if fstab.is_file():
    s = fstab.read_text()
    s2 = re.sub(r",inlinecrypt\b", "", s)
    s2 = re.sub(r",fileencryption=[^,\s]+", "", s2)
    s2 = re.sub(r",keydirectory=[^,\s]+", "", s2)
    if s2 != s:
        write_inplace(fstab, s2.encode())
        print("Removed FBE/inlinecrypt flags from vendor fstab.rk30board")

bprop = vendor / "build.prop"
if bprop.is_file():
    s = bprop.read_text()
    for key, val in [
        ("ro.product.vendor.brand", "Techvision"),
        ("ro.product.vendor.manufacturer", "Techvision"),
        ("ro.product.vendor.model", "TVI2211R"),
        ("ro.product.vendor.device", "tvi2211r"),
        ("ro.product.vendor.name", "tvi2211r"),
        ("ro.build.display.id", f"TVI2211R-android-15-v{ymd}"),
        ("ro.rk.btchip", "broadcom"),
        ("vendor.hwc.device.primary", "HDMI-A,DSI"),
        ("vendor.hwc.device.extend", "DSI,HDMI-A"),
    ]:
        if re.search(rf"^{re.escape(key)}=", s, flags=re.M):
            s = re.sub(rf"^{re.escape(key)}=.*$", f"{key}={val}", s, flags=re.M)
        else:
            if "# end of file" in s:
                s = s.replace("# end of file", f"{key}={val}\n# end of file", 1)
            else:
                s = s.rstrip("\n") + f"\n{key}={val}\n"
    for src_tok, dst_tok in (
        ("Alientek", "Techvision"), ("alientek", "techvision"), ("alient", "techvision"),
        ("ATK-DLRK3588", "TVI2211R"), ("ATK_DLRK3588", "tvi2211r"),
    ):
        s = s.replace(src_tok, dst_tok)
    write_inplace(bprop, s.encode())
    print("Updated vendor build.prop identity (Techvision TVI2211R), Broadcom BT, and HWC priority")
PY
        sync
        umount "${WORK}/mnt/vendor"
        e2fsck -fy "$vloop" || [ "$?" = 1 ]
    fi
    losetup -d "$vloop"
    LOOPS=()
fi

echo "=== 4. Create dual-mode GPT layout (no RKdev recovery partition) ==="
SUPER_MIB=$(( ($(stat -c '%s' "${WORK}/super.raw") + 1048575) / 1048576 ))

OUT_IMG="${OUTPUT_DIR}/TVI2211R-Android15.img"
DRAFT="${OUT_IMG}.building"
rm -f "${DRAFT}" "${OUT_IMG}"

python3 - "${DRAFT}" "${WORK}/part_map.env" "${SUPER_MIB}" <<'PY'
import subprocess, sys
from pathlib import Path

draft, map_out = map(Path, sys.argv[1:3])
super_mib = int(sys.argv[3])

parts = [
    ("android_boot",   64),
    ("security",        4),
    ("uboot",           4),
    ("trust",           4),
    ("misc",            4),
    ("dtbo",            4),
    ("vbmeta",          1),
    ("boot",           64),
    ("recovery",       96),
    ("backup",          4),
    ("cache",         128),
    ("metadata",       64),
    ("frp",             1),
    ("baseparameter",   1),
    ("super",    super_mib),
    ("userdata",       64),
]
cur = 65536  # 32 MiB
layout = []
for idx, (name, mib) in enumerate(parts, 1):
    sectors = mib * 2048
    start = cur
    end = cur + sectors - 1
    layout.append((idx, name, start, end, sectors))
    cur = end + 1

total_sectors = cur + 2048
subprocess.run(["truncate", "-s", str(total_sectors * 512), str(draft)], check=True)
cmd = ["sgdisk", "-o"]
for idx, name, start, end, _ in layout:
    cmd += ["-n", f"{idx}:{start}:{end}", "-t", f"{idx}:8300", "-c", f"{idx}:{name}"]
cmd.append(str(draft))
subprocess.run(cmd, check=True)

lines = []
for idx, name, start, end, sectors in layout:
    lines.append(f"PART_{name}_START={start}")
    lines.append(f"PART_{name}_SECTORS={sectors}")
map_out.write_text("\n".join(lines) + "\n")
print(f"Created GPT layout: {len(layout)} partitions, total {total_sectors*512/1048576:.1f} MiB")
PY
source "${WORK}/part_map.env"

echo "=== 5. Embed TVI2211R RKdev mainline U-Boot [0x8000, 16 MiB) + redundant env ==="
python3 - "${WORK}/dl/rkdev.zip" "${DRAFT}" <<'PY'
import hashlib, json, subprocess, sys, tempfile, zipfile, zlib
from pathlib import Path

pkg, image = map(Path, sys.argv[1:3])
with zipfile.ZipFile(pkg) as zf:
    manifest_name, = (n for n in zf.namelist() if n.endswith(".json"))
    manifest = json.loads(zf.read(manifest_name))
    layout = manifest["layout"]
    assert (layout["board_id"], layout["revision"], layout["profile"]) == ("tvi2211r", "v1", "emmc")
    loader_start, loader_limit, env_size = 0x8000, 0x1000000, 0x20000
    env_offsets = (loader_limit, loader_limit + env_size)
    parts = json.loads(subprocess.check_output(["sfdisk", "--json", str(image)]))["partitiontable"]["partitions"]
    assert len(parts) >= 1 and parts[0]["start"] == 65536
    extent, = (e for e in manifest["extents"] if e["kind"] == "loader")
    size = extent["length"]
    with zf.open(manifest["image"]["name"]) as s:
        s.seek(loader_start)
        loader = s.read(loader_limit - loader_start)
        bank = s.read(env_size)

assert len(loader) == loader_limit - loader_start and not any(loader[size:])
assert hashlib.sha256(loader[:size]).hexdigest() == extent["sha256"]
assert len(bank) == env_size and zlib.crc32(bank[5:]) == int.from_bytes(bank[:4], "little")
env = dict(r.split(b"=", 1) for r in bank[5:].split(b"\0\0", 1)[0].split(b"\0"))
assert env[b"bootcmd"] == b"rkdevboot" and env[b"rkdev_layout"] == layout["layout_id"].encode("ascii")
env[b"rkdev_targets"] = b"emmc usb sata"
with tempfile.TemporaryDirectory() as td:
    src = Path(td) / "env.txt"
    src.write_bytes(b"\n".join(k + b"=" + v for k, v in env.items()) + b"\n")
    out = Path(td) / "env.bin"
    subprocess.run(["mkenvimage", "-r", "-s", str(env_size), "-o", str(out), str(src)], check=True)
    bank = out.read_bytes()

with image.open("r+b") as target:
    target.seek(loader_start); target.write(loader)
    for off in env_offsets:
        target.seek(off); target.write(bank)
    target.flush()
print(f"Embedded verified TVI2211R RKdev {manifest['sources']['version']} mainline U-Boot {extent['sha256']}")
PY

echo "=== 6. Populate android_boot (p1) with Image, ramdisk.img, DTB, extlinux.conf, boot.scr ==="
CMDLINE="console=ttyFIQ0 earlycon=uart8250,mmio32,0xfeb50000 firmware_class.path=/vendor/etc/firmware init=/init rootwait ro loop.max_part=7 printk.devkmsg=on kvm-arm.mode=none androidboot.console=ttyFIQ0 androidboot.wificountrycode=CN androidboot.hardware=rk30board androidboot.boot_devices=fe2e0000.mmc androidboot.selinux=permissive androidboot.verifiedbootstate=orange androidboot.storagemedia=emmc androidboot.mode=normal androidboot.serialno=TVI2211R0001"
boot_partuuid=$(sgdisk -i 1 "${DRAFT}" | awk '/Partition unique GUID:/ {print tolower($4)}')

ab_loop=$(losetup --find --show --offset $((PART_android_boot_START*512)) --sizelimit $((PART_android_boot_SECTORS*512)) "${DRAFT}")
LOOPS+=("$ab_loop")
mkfs.ext4 -q -F -L TVI2211R_ABOOT "$ab_loop"
mkdir -p "${WORK}/mnt/aboot"
mount "$ab_loop" "${WORK}/mnt/aboot"

install -m 0644 "${WORK}/dl/Image" "${WORK}/mnt/aboot/Image"
install -m 0644 "${WORK}/ramdisk.img" "${WORK}/mnt/aboot/ramdisk.img"
install -m 0644 "${WORK}/dl/rk3588-techvision-tvi2211r.dtb" "${WORK}/mnt/aboot/rk3588-techvision-tvi2211r.dtb"

mkdir -p "${WORK}/mnt/aboot/extlinux"
cat > "${WORK}/mnt/aboot/extlinux/extlinux.conf" <<EOF
TIMEOUT 10
DEFAULT tvi2211r-android15
LABEL tvi2211r-android15
  MENU LABEL Techvision TVI2211R Android 15
  LINUX /Image
  INITRD /ramdisk.img
  FDT /rk3588-techvision-tvi2211r.dtb
  APPEND ${CMDLINE}
EOF

cat > "${WORK}/mnt/aboot/boot.cmd" <<EOF
# TVI2211R dual-mode Android 15 boot script (direct LBA0 p1 or RKdev-mapped p2)
setenv aboot_part
part list \${devtype} \${devnum} tvi_parts || exit 1
for p in \${tvi_parts}; do
    if part uuid \${devtype} \${devnum}:\${p} tvi_cand; then
        if test "\${tvi_cand}" = "${boot_partuuid}"; then
            setenv aboot_part \${p}
        fi
    fi
done
if test -z "\${aboot_part}"; then
    echo "TVI2211R android_boot partition not found"
    exit 1
fi
setenv bootargs "${CMDLINE}"
load \${devtype} \${devnum}:\${aboot_part} \${kernel_addr_r} /Image || exit 1
load \${devtype} \${devnum}:\${aboot_part} \${ramdisk_addr_r} /ramdisk.img || exit 1
setenv initrd_sz \${filesize}
load \${devtype} \${devnum}:\${aboot_part} \${fdt_addr_r} /rk3588-techvision-tvi2211r.dtb || exit 1
booti \${kernel_addr_r} \${ramdisk_addr_r}:\${initrd_sz} \${fdt_addr_r}
EOF
mkimage -C none -A arm -T script -d "${WORK}/mnt/aboot/boot.cmd" "${WORK}/mnt/aboot/boot.scr" >/dev/null
sync
umount "${WORK}/mnt/aboot"
e2fsck -fn "$ab_loop"
losetup -d "$ab_loop"
LOOPS=()

echo "=== 7. Write Android partition payloads ==="
write_raw() {
    local src=$1 start=$2 max_sec=$3
    local sz
    sz=$(stat -c '%s' "$src")
    test "$sz" -le "$((max_sec * 512))"
    dd if="$src" of="${DRAFT}" bs=4M oflag=seek_bytes seek="$((start * 512))" conv=notrunc status=none
}
write_raw "${WORK}/dl/misc.img"          "$PART_misc_START"          "$PART_misc_SECTORS"
write_raw "${WORK}/dl/dtbo.img"          "$PART_dtbo_START"          "$PART_dtbo_SECTORS"
write_raw "${WORK}/dl/vbmeta.img"        "$PART_vbmeta_START"        "$PART_vbmeta_SECTORS"
write_raw "${WORK}/dl/boot.img"          "$PART_boot_START"          "$PART_boot_SECTORS"
write_raw "${WORK}/dl/recovery.img"      "$PART_recovery_START"      "$PART_recovery_SECTORS"
write_raw "${WORK}/dl/baseparameter.img" "$PART_baseparameter_START" "$PART_baseparameter_SECTORS"
write_raw "${WORK}/super.raw"            "$PART_super_START"         "$PART_super_SECTORS"

cloop=$(losetup --find --show --offset $((PART_cache_START*512)) --sizelimit $((PART_cache_SECTORS*512)) "${DRAFT}")
LOOPS+=("$cloop")
mkfs.ext4 -q -F -L cache "$cloop"
losetup -d "$cloop"
LOOPS=()

sgdisk -v "${DRAFT}"
mv -f -- "${DRAFT}" "${OUT_IMG}"
ls -lh "${OUT_IMG}"
