#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RTS_DIR="${REPO_ROOT}/runtime"
BUILD_DIR="${REPO_ROOT}/boot/build"
OBJ_DIR="${BUILD_DIR}/obj"
ISO_ROOT1="${BUILD_DIR}/isoroot_node1"
ISO_ROOT2="${BUILD_DIR}/isoroot_node2"

X86_TOOLCHAIN_DIR=""
if [[ -d "${HOME}/.local/share/alire/toolchains" ]]; then
  X86_TOOLCHAIN_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_x86_64_elf*" | sort | tail -n 1)"
fi
if [[ -n "${X86_TOOLCHAIN_DIR}" ]]; then
  X86_BIN="${X86_TOOLCHAIN_DIR}/bin"
elif command -v x86_64-elf-gcc >/dev/null 2>&1; then
  X86_BIN="$(dirname "$(command -v x86_64-elf-gcc)")"
else
  echo "ERROR: gnat_x86_64_elf toolchain not found." >&2
  exit 1
fi

GRUB_FILE="$(command -v x86_64-elf-grub-file || command -v grub-file || true)"
GRUB_MKRESCUE="$(command -v x86_64-elf-grub-mkrescue || command -v grub-mkrescue || true)"
if [[ -z "${GRUB_FILE}" || -z "${GRUB_MKRESCUE}" ]]; then
  echo "ERROR: grub-file / grub-mkrescue not found." >&2
  exit 1
fi
CC="${X86_BIN}/x86_64-elf-gcc"
LD="${X86_BIN}/x86_64-elf-ld"
GNATBIND="${X86_BIN}/x86_64-elf-gnatbind"

"${REPO_ROOT}/tools/build_rts.sh" >/dev/null

rm -rf "${BUILD_DIR}"
mkdir -p "${OBJ_DIR}" "${ISO_ROOT1}/boot/grub" "${ISO_ROOT2}/boot/grub"

echo "[BARE-METAL] Assembling Multiboot2 W^X entry & SMP AP trampoline..."
"${CC}" -c -O2 -mno-red-zone -fno-pic -fno-pie \
  "${REPO_ROOT}/boot/multiboot2_entry.S" \
  -o "${OBJ_DIR}/multiboot2_entry.o"

SRC_INCLUDES=(
  "-I${REPO_ROOT}/tenancy"
  "-I${REPO_ROOT}/crypto"
  "-I${REPO_ROOT}/crypto/sparknacl"
  "-I${REPO_ROOT}/auth"
  "-I${REPO_ROOT}/sharding"
  "-I${REPO_ROOT}/scheduler"
  "-I${REPO_ROOT}/metrics"
  "-I${REPO_ROOT}/memory"
  "-I${REPO_ROOT}/engine"
  "-I${REPO_ROOT}/protocol"
  "-I${REPO_ROOT}/replication"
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

SPARKNACL_UNITS=(
  "${REPO_ROOT}/crypto/sparknacl/sparknacl.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-utils.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-car.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-core.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-stream.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-mac.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-scalar.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-hashing.ads"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-hashing-sha2_common.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-hashing-sha256.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-hashing-sha512.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-hkdf.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-secretbox.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-cryptobox.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-sign-utils.adb"
  "${REPO_ROOT}/crypto/sparknacl/sparknacl-sign.adb"
)

ADA_UNITS=(
  "${REPO_ROOT}/tenancy/nakedkv_types.adb"
  "${REPO_ROOT}/crypto/nakedkv_hash.adb"
  "${REPO_ROOT}/crypto/nakedkv_crypto.adb"
  "${REPO_ROOT}/tenancy/nakedkv_tenancy.adb"
  "${REPO_ROOT}/auth/nakedkv_auth.adb"
  "${REPO_ROOT}/sharding/nakedkv_sharding.adb"
  "${REPO_ROOT}/sharding/nakedkv_placement.adb"
  "${REPO_ROOT}/scheduler/nakedkv_scheduler.adb"
  "${REPO_ROOT}/metrics/nakedkv_metrics.adb"
  "${REPO_ROOT}/memory/nakedkv_memory.adb"
  "${REPO_ROOT}/engine/nakedkv_engine.adb"
  "${REPO_ROOT}/engine/nakedkv_structures.adb"
  "${REPO_ROOT}/engine/nakedkv_pubsub.adb"
  "${REPO_ROOT}/protocol/nakedkv_resp.adb"
  "${REPO_ROOT}/replication/nakedkv_replication.adb"
  "${REPO_ROOT}/workers/nakedkv_workers.adb"
  "${REPO_ROOT}/management/nakedkv_mgmt.adb"
  "${REPO_ROOT}/arch/x86_64/nakedkv_x86_io.adb"
  "${REPO_ROOT}/arch/x86_64/nakedkv_serial.adb"
  "${REPO_ROOT}/arch/x86_64/nakedkv_platform.adb"
  "${REPO_ROOT}/drivers/nakedkv_pci.adb"
  "${REPO_ROOT}/drivers/nakedkv_virtio_net.adb"
  "${REPO_ROOT}/drivers/nakedkv_e1000.adb"
  "${REPO_ROOT}/drivers/nakedkv_nic.adb"
  "${REPO_ROOT}/drivers/nakedkv_watchdog.adb"
  "${REPO_ROOT}/network/nakedkv_bare_net.adb"
  "${REPO_ROOT}/boot/nakedkv_kernel.adb"
)

echo "[BARE-METAL] Compiling SPARKNaCl 4.0.1, verified SPARK engine & x86-64 layers..."
(
  cd "${OBJ_DIR}"
  for unit in "${SPARKNACL_UNITS[@]}" "${ADA_UNITS[@]}"; do
    "${CC}" "${ADA_FLAGS[@]}" "${unit}"
  done

  echo "[BARE-METAL] Running x86_64-elf-gnatbind (-n freestanding elaboration)..."
  "${GNATBIND}" -n "--RTS=${RTS_DIR}" "${SRC_INCLUDES[@]}" nakedkv_kernel.ali
  "${CC}" "${ADA_FLAGS[@]}" b~nakedkv_kernel.adb
)

LIBGCC="$("${CC}" -mno-red-zone -print-libgcc-file-name)"

echo "[BARE-METAL] Linking standalone W^X ELF64 machine image (nakedkv.elf)..."
"${LD}" -T "${REPO_ROOT}/boot/linker.ld" --gc-sections -nostdlib \
  -o "${BUILD_DIR}/nakedkv.elf" \
  "${OBJ_DIR}"/*.o \
  "${RTS_DIR}/adalib/libgnat.a" \
  "${LIBGCC}"

echo "[BARE-METAL] Verifying Multiboot2 header & zero-OS ELF64 W^X compliance..."
"${GRUB_FILE}" --is-x86-multiboot2 "${BUILD_DIR}/nakedkv.elf"
python3 "${REPO_ROOT}/tools/audit_baremetal_elf.py" "${BUILD_DIR}/nakedkv.elf"

if [[ -x "${REPO_ROOT}/tests/bin/nakedkv_image_signer" ]]; then
  "${REPO_ROOT}/tests/bin/nakedkv_image_signer" \
    "${BUILD_DIR}/nakedkv.elf" 2 "${BUILD_DIR}/nakedkv.elf.manifest"
fi

build_node_iso() {
  local node_id="$1"
  local iso_root="$2"
  local out_iso="$3"

  cp "${BUILD_DIR}/nakedkv.elf" "${iso_root}/boot/nakedkv.elf"
  cat > "${iso_root}/boot/grub/grub.cfg" << EOF
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console
set timeout=0
set default=0

menuentry "NakedKV Bare-Metal Appliance (Node ${node_id})" {
    multiboot2 /boot/nakedkv.elf node=${node_id}
    boot
}
EOF
  "${GRUB_MKRESCUE}" -o "${out_iso}" "${iso_root}" 2>/dev/null
  if [[ ! -s "${out_iso}" ]]; then
    echo "ERROR: Failed to generate ${out_iso} (ensure xorriso and mtools are installed)." >&2
    exit 1
  fi
}

echo "[BARE-METAL] Creating bootable Multiboot2 appliance images (Node 1 & Node 2)..."
build_node_iso 1 "${ISO_ROOT1}" "${BUILD_DIR}/nakedkv.iso"
build_node_iso 2 "${ISO_ROOT2}" "${BUILD_DIR}/nakedkv_node2.iso"

ls -lh "${BUILD_DIR}/nakedkv.elf" "${BUILD_DIR}/nakedkv.iso" "${BUILD_DIR}/nakedkv_node2.iso"
echo "[BARE-METAL] Build succeeded."
