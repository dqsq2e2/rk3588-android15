#!/bin/bash
set -euo pipefail

WORKDIR="$(pwd)"
PACK_DIR="${WORKDIR}/RKTools/linux/Linux_Pack_Firmware/rockdev"
IMG_DIR="${PACK_DIR}/Image"
OUTPUT_DIR="${WORKDIR}/rockdev"
REPO="${GITHUB_REPOSITORY:-dqsq2e2/rk3588-android15}"
BASE_URL="${BASE_URL:-https://github.com/${REPO}/releases/download/android15_base_image}"
KERNEL_URL="${KERNEL_URL:-https://github.com/${REPO}/releases/download/atk-dlrk3588_kernel}"

mkdir -p "${OUTPUT_DIR}" "${IMG_DIR}"
chmod +x "${PACK_DIR}/afptool" "${PACK_DIR}/rkImageMaker" "${PACK_DIR}/gen-package-file.sh" "${PACK_DIR}/mkupdate.sh"

WORK="$(mktemp -d /builder/a15pack.XXXXXXXX 2>/dev/null || mktemp -d /var/tmp/a15pack.XXXXXXXX)"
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

echo "=== 1. Gather Android 15 base partitions & freshly built kernel artifacts ==="
for f in MiniLoaderAll.bin parameter.txt uboot.img misc.img dtbo.img vbmeta.img recovery.img baseparameter.img super.img; do
    if [ ! -f "${IMG_DIR}/${f}" ]; then
        wget -q -c -O "${IMG_DIR}/${f}" "${BASE_URL}/${f}"
    fi
done

if [ -f /builder/release/boot.img ]; then
    cp -f /builder/release/boot.img "${IMG_DIR}/boot.img"
elif [ -f "${WORKDIR}/kernel-6.1/boot.img" ]; then
    cp -f "${WORKDIR}/kernel-6.1/boot.img" "${IMG_DIR}/boot.img"
else
    wget -q -c -O "${IMG_DIR}/boot.img" "${KERNEL_URL}/boot.img"
fi

MOD_SRC=""
if [ -f /builder/release/wifi-modules.tar.gz ]; then
    mkdir -p "${WORK}/mods"
    tar -xzf /builder/release/wifi-modules.tar.gz -C "${WORK}/mods"
    MOD_SRC="${WORK}/mods"
elif [ -d "${WORKDIR}/wifi-modules" ]; then
    MOD_SRC="${WORKDIR}/wifi-modules"
else
    if wget -q -O "${WORK}/wifi-modules.tar.gz" "${KERNEL_URL}/wifi-modules.tar.gz" 2>/dev/null; then
        mkdir -p "${WORK}/mods"
        tar -xzf "${WORK}/wifi-modules.tar.gz" -C "${WORK}/mods"
        MOD_SRC="${WORK}/mods"
    fi
fi

if [ -n "${MOD_SRC}" ] && ls "${MOD_SRC}"/*.ko >/dev/null 2>&1; then
    echo "=== 2. Refresh matching kernel modules in super.img (vendor_dlkm) ==="
    simg2img "${IMG_DIR}/super.img" "${WORK}/super.raw"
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
    for i in range(p_cnt):
        pb = hdr_sz + p_off + i * p_esz
        name = m[pb:pb+36].split(b"\0", 1)[0].decode("ascii", "replace")
        _, first_ext, num_ext, _ = struct.unpack_from("<IIII", m, pb+36)
        if name == "vendor_dlkm" and num_ext == 1:
            sec_cnt, _, start_sec, _ = extents[first_ext]
            lines.append(f"LP_vendor_dlkm_OFF={start_sec * 512}")
            lines.append(f"LP_vendor_dlkm_SZ={sec_cnt * 512}")
    Path(sys.argv[2]).write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
PY
    source "${WORK}/lp.env"
    if [ -n "${LP_vendor_dlkm_OFF:-}" ]; then
        vloop="$(losetup --find --show --offset "${LP_vendor_dlkm_OFF}" --sizelimit "${LP_vendor_dlkm_SZ}" "${WORK}/super.raw")"
        LOOPS+=("${vloop}")
        mkdir -p "${WORK}/mnt/vendor_dlkm"
        mount -o rw "${vloop}" "${WORK}/mnt/vendor_dlkm"
        df -h "${WORK}/mnt/vendor_dlkm"
        python3 - "${MOD_SRC}" "${WORK}/mnt/vendor_dlkm/lib/modules" <<'PY'
import os, shutil, subprocess, sys
from pathlib import Path

mod_src = Path(sys.argv[1])
mod_dst = Path(sys.argv[2])

ref_ko = next(mod_dst.glob("*.ko"), None)
sectx = ""
if ref_ko:
    try:
        sectx = subprocess.check_output(
            ["getfattr", "--only-values", "-n", "security.selinux", str(ref_ko)],
            stderr=subprocess.DEVNULL,
        ).decode("utf-8", "ignore").rstrip("\x00")
    except Exception:
        pass

# Remove all pre-existing .ko files first so old vermagic modules are never left behind
for old_ko in list(mod_dst.glob("*.ko")):
    old_ko.unlink()

# Prioritize ATK-DLRK3588 primary modules first, then remaining out-of-tree modules that fit
priority = ["r8168.ko", "8733bu.ko", "8852be.ko"]
available = {p.name: p for p in sorted(mod_src.glob("*.ko"))}
order = [n for n in priority if n in available] + [n for n in sorted(available) if n not in priority]

installed = []
for name in order:
    src = available[name]
    sz = src.stat().st_size
    st = os.statvfs(mod_dst)
    avail_bytes = st.f_bavail * st.f_frsize
    if sz + 32768 > avail_bytes:
        print(f"SKIP {name} ({sz} B): insufficient space in vendor_dlkm ({avail_bytes} B free)")
        continue
    dst = mod_dst / name
    shutil.copyfile(src, dst)
    os.chmod(dst, 0o644)
    if sectx:
        subprocess.run(["setfattr", "-n", "security.selinux", "-v", sectx, str(dst)], check=False)
    installed.append(name)
    print(f"Updated vendor_dlkm/lib/modules/{name} ({sz} B)")

ml = mod_dst / "modules.load"
if ml.is_file():
    existing = [ln.strip() for ln in ml.read_text().splitlines() if ln.strip()]
    kept = [n for n in existing if n in installed] + [n for n in installed if n not in existing]
    ml.write_text("\n".join(kept) + "\n")
    print("Updated modules.load:", kept)
PY
        df -h "${WORK}/mnt/vendor_dlkm"
        sync
        umount "${WORK}/mnt/vendor_dlkm"
        e2fsck -fy "${vloop}" || [ "$?" = 1 ]
        losetup -d "${vloop}"
        LOOPS=()
        echo "Re-sparsifying updated super.img..."
        img2simg "${WORK}/super.raw" "${IMG_DIR}/super.img"
        rm -f "${WORK}/super.raw"
    fi
fi

echo "=== 3. Pack Rockchip update.img ==="
ls -lh "${IMG_DIR}"
cd "${PACK_DIR}"
./mkupdate.sh rk3588 Image
mv -f "${PACK_DIR}/update.img" "${OUTPUT_DIR}/ATK-DLRK3588-Android15-update.img"
ls -lh "${OUTPUT_DIR}/ATK-DLRK3588-Android15-update.img"
