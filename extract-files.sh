#!/bin/bash
#
# Copyright (C) 2023 Paranoid Android
#
# SPDX-License-Identifier: Apache-2.0
#

set -e

### Setup
DUMP=
MY_DIR="."
SRC_ROOT="${MY_DIR}/../../.."
TMP_DIR=$(mktemp -d)
EXTRACT_KERNEL=true
declare -a MODULE_FOLDERS=("vendor_ramdisk" "vendor_dlkm" "system_dlkm")

while [ "${#}" -gt 0 ]; do
    case "${1}" in
        -n | --no-kernel )
                EXTRACT_KERNEL=false
                ;;
        * )
                DUMP="${1}"
                ;;
    esac
    shift
done

[ -f "${MY_DIR}/Module.symvers" ] || touch "${MY_DIR}/Module.symvers"
[ -f "${MY_DIR}/System.map" ] || touch "${MY_DIR}/System.map"

# Check if dump is specified and exists
if [ -z "${DUMP}" ]; then
    echo "Please specify the dump!"
    exit 1
elif [ ! -d "${DUMP}" ]; then
    echo "Unable to find dump at ${DUMP}!"
    exit 1
fi

echo "Extracting files from ${DUMP}:"

### Kernel
if ${EXTRACT_KERNEL}; then
    echo "Extracting boot image.."
    ${SRC_ROOT}/system/tools/mkbootimg/unpack_bootimg.py \
        --boot_img "${DUMP}/boot.img" \
        --out "${TMP_DIR}/boot.out" > /dev/null
    cp -f "${TMP_DIR}/boot.out/kernel" ${MY_DIR}/kernel
    echo "  - kernel"
fi

### DTBS
# Cleanup / Preparation
rm -rf "${MY_DIR}/dtbs"
mkdir "${MY_DIR}/dtbs"

echo "Extracting vendor_boot image..."
${SRC_ROOT}/system/tools/mkbootimg/unpack_bootimg.py \
    --boot_img "${DUMP}/vendor_boot.img" \
    --out "${TMP_DIR}/vendor_boot.out" > /dev/null

curl -sSL "https://raw.githubusercontent.com/PabloCastellano/extract-dtb/master/extract_dtb/extract_dtb.py" > ${TMP_DIR}/extract_dtb.py

# Copy
python3 "${TMP_DIR}/extract_dtb.py" "${TMP_DIR}/vendor_boot.out/dtb" -o "${TMP_DIR}/dtbs" > /dev/null
find "${TMP_DIR}/dtbs" -type f -name "*.dtb" \
    -exec cp {} "${MY_DIR}/dtbs" \; \
    -exec printf "  - dtbs/" \; \
    -exec basename {} \;
cp -f "${DUMP}/dtbo.img" "${MY_DIR}/dtbs/dtbo.img"
echo "  - dtbs/dtbo.img"

### Modules
# Cleanup / Preparation
for MODULE_FOLDER in "${MODULE_FOLDERS[@]}"; do
    rm -rf "${MY_DIR}/${MODULE_FOLDER}"
    mkdir "${MY_DIR}/${MODULE_FOLDER}"
done

# Copy
for MODULE_FOLDER in "${MODULE_FOLDERS[@]}"; do
    MODULE_SRC="${DUMP}/${MODULE_FOLDER}"
    if [ "${MODULE_FOLDER}" == "vendor_ramdisk" ]; then
        lz4 -qd "${TMP_DIR}/vendor_boot.out/vendor_ramdisk00" "${TMP_DIR}/vendor_ramdisk.cpio"
        7z x "${TMP_DIR}/vendor_ramdisk.cpio" -o"${TMP_DIR}/vendor_ramdisk" > /dev/null
        MODULE_SRC="${TMP_DIR}/vendor_ramdisk"
    fi
    [ -d "${MODULE_SRC}" ] || break
    find "${MODULE_SRC}/lib/modules" -type f \
        -exec cp {} "${MY_DIR}/${MODULE_FOLDER}/" \; \
        -exec printf "  - ${MODULE_FOLDER}/" \; \
        -exec basename {} \;
done

# Ensure RTC loads in first-stage init before auto_reboot timer creation
if [ ! -f "${MY_DIR}/vendor_ramdisk/rtc-pm8xxx.ko" ] && [ -f "${MY_DIR}/vendor_dlkm/rtc-pm8xxx.ko" ]; then
    cp -f "${MY_DIR}/vendor_dlkm/rtc-pm8xxx.ko" "${MY_DIR}/vendor_ramdisk/rtc-pm8xxx.ko"
    echo "  - vendor_ramdisk/rtc-pm8xxx.ko (copied from vendor_dlkm)"
fi
if [ -f "${MY_DIR}/vendor_ramdisk/modules.load" ] && ! grep -qx 'rtc-pm8xxx.ko' "${MY_DIR}/vendor_ramdisk/modules.load"; then
    echo 'rtc-pm8xxx.ko' >> "${MY_DIR}/vendor_ramdisk/modules.load"
    echo "  - vendor_ramdisk/modules.load (+rtc-pm8xxx.ko)"
fi

# Fix DT2W on AOD in prebuilt focaltech_ts_i2c.ko:
# In fts_ts_panel_notifier_callback, DRM_PANEL_EVENT_BLANK_LP (3) queues an
# uninitialized suspend_work (+0x1c8), so fts_gesture_suspend() and
# irq_set_irq_wake() never run during AOD. Redirect BLANK_LP to the same
# early_trigger suspend path used by DRM_PANEL_EVENT_BLANK (1).
if [ -f "${MY_DIR}/vendor_dlkm/focaltech_ts_i2c.ko" ]; then
    python3 - "${MY_DIR}/vendor_dlkm/focaltech_ts_i2c.ko" << 'EOF'
import struct
import sys

path = sys.argv[1]
data = bytearray(open(path, "rb").read())

if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
    print(f"  ! skip {path}: not ELF64 little-endian")
    sys.exit(0)

e_shoff = struct.unpack_from("<Q", data, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)

sections = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link, sh_info, sh_addralign, sh_entsize = (
        struct.unpack_from("<IIQQQQIIQQ", data, off)
    )
    sections.append({
        "name_off": sh_name,
        "type": sh_type,
        "offset": sh_offset,
        "size": sh_size,
        "link": sh_link,
        "entsize": sh_entsize,
    })

shstr = sections[e_shstrndx]
def get_str(sec, off):
    start = sec["offset"] + off
    end = data.index(b"\x00", start)
    return data[start:end].decode("ascii", errors="ignore")

sym_info = None
for sec in sections:
    if sec["type"] == 2 and sec["entsize"] >= 24:  # SHT_SYMTAB
        strtab = sections[sec["link"]]
        for off in range(sec["offset"], sec["offset"] + sec["size"], sec["entsize"]):
            st_name, st_info, st_other, st_shndx, st_value, st_size = struct.unpack_from("<IBBHQQ", data, off)
            name = get_str(strtab, st_name)
            if name == "fts_ts_panel_notifier_callback":
                sym_info = (st_shndx, st_value, st_size)
                break
    if sym_info:
        break

if not sym_info:
    print(f"  ! skip {path}: symbol fts_ts_panel_notifier_callback not found")
    sys.exit(0)

shndx, sym_val, sym_size = sym_info
text_off = sections[shndx]["offset"]
fn_file_off = text_off + sym_val

def decode_beq_target(pc, insn):
    imm19 = (insn >> 5) & 0x7FFFF
    if imm19 & 0x40000:
        imm19 -= 0x80000
    return pc + imm19 * 4

patched = False
for rel in range(0, min(sym_size, 0x80) - 20, 4):
    pos = fn_file_off + rel
    i0, i1, i2, i3, i4 = struct.unpack_from("<5I", data, pos)
    if (
        i0 == 0x7100051F                  # cmp w8, #0x1 (BLANK)
        and (i1 & 0xFF00001F) == 0x54000000  # b.eq <blank>
        and i2 == 0xAA0203F3              # mov x19, x2
        and i3 == 0x71000D1F              # cmp w8, #0x3 (BLANK_LP)
        and (i4 & 0xFF00001F) == 0x54000000  # b.eq <lp>
    ):
        pc_i1 = sym_val + rel + 4
        pc_i4 = sym_val + rel + 16
        blank_target = decode_beq_target(pc_i1, i1)
        lp_target = decode_beq_target(pc_i4, i4)

        # Sanity-check target begins with: ldrb w8, [x20, #0xc]; cbz w8, ...
        t0, t1 = struct.unpack_from("<2I", data, text_off + blank_target)
        if t0 != 0x39403288 or (t1 & 0xFF00001F) != 0x34000008:
            print(f"  ! skip {path}: unexpected instructions at blank target 0x{blank_target:x}")
            sys.exit(0)

        delta_words = (blank_target - pc_i4) // 4
        if not (-0x40000 <= delta_words < 0x40000):
            print(f"  ! skip {path}: branch offset out of range")
            sys.exit(0)
        new_i4 = 0x54000000 | ((delta_words & 0x7FFFF) << 5)

        if i4 == new_i4:
            print(f"  - vendor_dlkm/focaltech_ts_i2c.ko (AOD DT2W fix already applied)")
        else:
            struct.pack_into("<I", data, pos + 16, new_i4)
            with open(path, "wb") as f:
                f.write(data)
            print(
                f"  - vendor_dlkm/focaltech_ts_i2c.ko "
                f"(AOD DT2W fix: 0x{pc_i4:x} b.eq 0x{lp_target:x} -> 0x{blank_target:x})"
            )
        patched = True
        break

if not patched:
    print(f"  ! warning: {path} notifier pattern not matched, left untouched")
EOF
fi

# Clear temp dir
rm -rf "${TMP_DIR}"
