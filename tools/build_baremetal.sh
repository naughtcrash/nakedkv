#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RTS_DIR="${REPO_ROOT}/runtime"
BUILD_DIR="${REPO_ROOT}/boot/build"
OBJ_DIR="${BUILD_DIR}/obj"
ISO_ROOT="${BUILD_DIR}/isoroot"

X86_TOOLCHAIN_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_x86_64_elf*" | sort | tail -n 1)"
if [[ -z "${X86_TOOLCHAIN_DIR}" ]]; then
  echo "ERROR: gnat_x86_64_elf toolchain not found." >&2
  exit 1
fi

X86_BIN="${X86_TOOLCHAIN_DIR}/bin"
CC="${X86_BIN}/x86_64-elf-gcc"
LD="${X86_BIN}/x86_64-elf-ld"
GNATBIND="${X86_BIN}/x86_64-elf-gnatbind"

# Ensure minimal Zero-Footprint bare-metal runtime is up to date
"${REPO_ROOT}/tools/build_rts.sh" >/dev/null

rm -rf "${BUILD_DIR}"
mkdir -p "${OBJ_DIR}" "${ISO_ROOT}/boot/grub"

echo "[BARE-METAL] Assembling Multiboot2 entry & SMP AP trampoline..."
"${CC}" -c -O2 -mno-red-zone -fno-pic -fno-pie \
  "${REPO_ROOT}/boot/multiboot2_entry.S" \
  -o "${OBJ_DIR}/multiboot2_entry.o"

SRC_INCLUDES=(
  "-I${REPO_ROOT}/tenancy"
  "-I${REPO_ROOT}/crypto"
  "-I${REPO_ROOT}/auth"
  "-I${REPO_ROOT}/sharding"
  "-I${REPO_ROOT}/scheduler"
  "-I${REPO_ROOT}/metrics"
  "-I${REPO_ROOT}/memory"
  "-I${REPO_ROOT}/engine"
  "-I${REPO_ROOT}/protocol"
  "-I${REPO_ROOT}/workers"
  "-I${REPO_ROOT}/management"
  "-I${REPO_ROOT}/arch/x86_64"
  "-I${REPO_ROOT}/drivers"
  "-I${REPO_ROOT}/network"
  "-I${REPO_ROOT}/boot"
)

ADA_FLAGS=(
  -c -gnat2022 -O2
  -mno-red-zone -fno-pic -fno-pie
  -ffunction-sections -fdata-sections
  "--RTS=${RTS_DIR}"
  "-gnatec=${RTS_DIR}/gnat.adc"
  "${SRC_INCLUDES[@]}"
)

ADA_UNITS=(
  "${REPO_ROOT}/tenancy/nakedkv_types.adb"
  "${REPO_ROOT}/crypto/nakedkv_hash.adb"
  "${REPO_ROOT}/tenancy/nakedkv_tenancy.adb"
  "${REPO_ROOT}/auth/nakedkv_auth.adb"
  "${REPO_ROOT}/sharding/nakedkv_sharding.adb"
  "${REPO_ROOT}/scheduler/nakedkv_scheduler.adb"
  "${REPO_ROOT}/metrics/nakedkv_metrics.adb"
  "${REPO_ROOT}/memory/nakedkv_memory.adb"
  "${REPO_ROOT}/engine/nakedkv_engine.adb"
  "${REPO_ROOT}/protocol/nakedkv_resp.adb"
  "${REPO_ROOT}/workers/nakedkv_workers.adb"
  "${REPO_ROOT}/management/nakedkv_mgmt.adb"
  "${REPO_ROOT}/arch/x86_64/nakedkv_x86_io.adb"
  "${REPO_ROOT}/arch/x86_64/nakedkv_serial.adb"
  "${REPO_ROOT}/arch/x86_64/nakedkv_platform.adb"
  "${REPO_ROOT}/drivers/nakedkv_pci.adb"
  "${REPO_ROOT}/drivers/nakedkv_virtio_net.adb"
  "${REPO_ROOT}/network/nakedkv_bare_net.adb"
  "${REPO_ROOT}/boot/nakedkv_kernel.adb"
)

echo "[BARE-METAL] Compiling verified SPARK engine & x86-64 hardware layers..."
(
  cd "${OBJ_DIR}"
  for unit in "${ADA_UNITS[@]}"; do
    "${CC}" "${ADA_FLAGS[@]}" "${unit}"
  done

  echo "[BARE-METAL] Running x86_64-elf-gnatbind (-n freestanding elaboration)..."
  "${GNATBIND}" -n "--RTS=${RTS_DIR}" "${SRC_INCLUDES[@]}" nakedkv_kernel.ali
  "${CC}" "${ADA_FLAGS[@]}" b~nakedkv_kernel.adb
)

LIBGCC="$("${CC}" -mno-red-zone -print-libgcc-file-name)"

echo "[BARE-METAL] Linking standalone ELF64 machine image (nakedkv.elf)..."
"${LD}" -T "${REPO_ROOT}/boot/linker.ld" --gc-sections -nostdlib \
  -o "${BUILD_DIR}/nakedkv.elf" \
  "${OBJ_DIR}"/*.o \
  "${RTS_DIR}/adalib/libgnat.a" \
  "${LIBGCC}"

echo "[BARE-METAL] Verifying Multiboot2 header compliance..."
x86_64-elf-grub-file --is-x86-multiboot2 "${BUILD_DIR}/nakedkv.elf"
echo "  -> Multiboot2 header VALID."

cp "${BUILD_DIR}/nakedkv.elf" "${ISO_ROOT}/boot/nakedkv.elf"
cat > "${ISO_ROOT}/boot/grub/grub.cfg" << 'EOF'
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console
set timeout=0
set default=0

menuentry "NakedKV Bare-Metal Appliance" {
    multiboot2 /boot/nakedkv.elf
    boot
}
EOF

echo "[BARE-METAL] Creating bootable Multiboot2 appliance image (nakedkv.iso)..."
x86_64-elf-grub-mkrescue -o "${BUILD_DIR}/nakedkv.iso" "${ISO_ROOT}" 2>/dev/null

ls -lh "${BUILD_DIR}/nakedkv.elf" "${BUILD_DIR}/nakedkv.iso"
echo "[BARE-METAL] Build succeeded: ${BUILD_DIR}/nakedkv.iso"
