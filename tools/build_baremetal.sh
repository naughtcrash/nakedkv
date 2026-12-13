#!/usr/bin/env bash
#==============================================================================
# Build NakedKV Standalone Bare-Metal Appliance Images Powered by NakedCore
#   - Target 1 (mandatory): x86_64 (PVH + UEFI/BIOS Multiboot2 Node 1 & 2 ISOs)
#   - Target 2 (automatic when gnat_aarch64_elf is present): aarch64 (QEMU virt)
#==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAKEDCORE_DIR="${REPO_ROOT}/vendor/nakedcore"
BUILD_DIR="${REPO_ROOT}/boot/build"
ISO_ROOT1="${BUILD_DIR}/isoroot_node1"
ISO_ROOT2="${BUILD_DIR}/isoroot_node2"

if [[ ! -f "${NAKEDCORE_DIR}/nakedcore.gpr" ]]; then
  echo "ERROR: vendor/nakedcore submodule not initialized. Run: git submodule update --init --recursive" >&2
  exit 1
fi

GPRBUILD_DIR=""
if [[ -d "${HOME}/.local/share/alire/toolchains" ]]; then
  GPRBUILD_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gprbuild*" | sort | tail -n 1)"
fi
[[ -n "${GPRBUILD_DIR}" ]] && export PATH="${GPRBUILD_DIR}/bin:${PATH}"

build_arch_target() {
  local arch="$1"
  local triple="${arch}-elf"
  local rts_dir="${NAKEDCORE_DIR}/runtime"
  local out_dir="${BUILD_DIR}"

  if [[ "${arch}" == "aarch64" ]]; then
    rts_dir="${NAKEDCORE_DIR}/runtime_aarch64"
    out_dir="${BUILD_DIR}/aarch64"
  fi

  local tc_dir=""
  if [[ -d "${HOME}/.local/share/alire/toolchains" ]]; then
    tc_dir="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_${arch}_elf*" | sort | tail -n 1)"
  fi
  if [[ -n "${tc_dir}" ]]; then
    export PATH="${tc_dir}/bin:${PATH}"
  fi

  if ! command -v "${triple}-gcc" >/dev/null 2>&1; then
    return 1
  fi

  echo "[BARE-METAL:${arch}] Building NakedCore SMP-safe freestanding runtime..."
  "${NAKEDCORE_DIR}/tools/build_rts.sh" "${arch}" >/dev/null

  mkdir -p "${out_dir}"
  echo "[BARE-METAL:${arch}] Compiling NakedKV + SPARKNaCl 4.0.1 + NakedCore..."
  gprbuild -p -P "${REPO_ROOT}/boot/nakedkv_baremetal.gpr" \
    "--target=${triple}" \
    "--RTS=${rts_dir}" \
    -XNAKEDCORE_TARGET=baremetal \
    "-XNAKEDCORE_ARCH=${arch}" \
    -XNAKEDCORE_PROFILE=multitenant \
    -XNC_MOD_MEMORY=true \
    -XNC_MOD_MULTICORE=true \
    -XNC_MOD_NETWORKING=true \
    -XNC_MOD_TENANCY=true \
    -j0

  echo "[BARE-METAL:${arch}] Running NakedCore mechanical zero-OS & W^X ELF64 audit..."
  python3 "${NAKEDCORE_DIR}/tools/audit_baremetal_elf.py" "${out_dir}/nakedkv.elf"

  if [[ "${arch}" == "aarch64" ]]; then
    if command -v aarch64-elf-objcopy >/dev/null 2>&1; then
      aarch64-elf-objcopy -O binary "${out_dir}/nakedkv.elf" "${out_dir}/nakedkv.img"
    fi
    ls -lh "${out_dir}/nakedkv.elf"
  fi
}

has_arch_toolchain() {
  local arch="$1"
  if command -v "${arch}-elf-gcc" >/dev/null 2>&1; then
    return 0
  fi
  if [[ -d "${HOME}/.local/share/alire/toolchains" ]] && \
     find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_${arch}_elf*" | grep -q .; then
    return 0
  fi
  return 1
}

rm -rf "${BUILD_DIR}"
mkdir -p "${ISO_ROOT1}/boot/grub" "${ISO_ROOT2}/boot/grub"

# 1. Build x86_64 Bare-Metal Image & Node 1 / Node 2 Multiboot2 ISOs
if ! has_arch_toolchain "x86_64"; then
  echo "ERROR: gnat_x86_64_elf toolchain not found." >&2
  exit 1
fi
build_arch_target "x86_64"

GRUB_FILE="$(command -v x86_64-elf-grub-file || command -v grub-file || true)"
GRUB_MKRESCUE="$(command -v x86_64-elf-grub-mkrescue || command -v grub-mkrescue || true)"
if [[ -z "${GRUB_FILE}" || -z "${GRUB_MKRESCUE}" ]]; then
  echo "ERROR: grub-file / grub-mkrescue not found." >&2
  exit 1
fi

"${GRUB_FILE}" --is-x86-multiboot2 "${BUILD_DIR}/nakedkv.elf"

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

menuentry "NakedKV Bare-Metal Appliance on NakedCore (Node ${node_id})" {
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

echo "[BARE-METAL:x86_64] Packaging bootable Multiboot2 appliance ISOs (Node 1 & Node 2)..."
build_node_iso 1 "${ISO_ROOT1}" "${BUILD_DIR}/nakedkv.iso"
build_node_iso 2 "${ISO_ROOT2}" "${BUILD_DIR}/nakedkv_node2.iso"
ls -lh "${BUILD_DIR}/nakedkv.elf" "${BUILD_DIR}/nakedkv.iso" "${BUILD_DIR}/nakedkv_node2.iso"

# 2. Build ARM64 (aarch64) Bare-Metal Image when aarch64-elf toolchain is available
if has_arch_toolchain "aarch64"; then
  build_arch_target "aarch64"
  if [[ -x "${REPO_ROOT}/tests/bin/nakedkv_image_signer" ]]; then
    "${REPO_ROOT}/tests/bin/nakedkv_image_signer" \
      "${BUILD_DIR}/aarch64/nakedkv.elf" 2 "${BUILD_DIR}/aarch64/nakedkv.elf.manifest"
  fi
else
  echo "[BARE-METAL:aarch64] Toolchain gnat_aarch64_elf not present (skipping ARM64 target)."
fi

echo "[BARE-METAL] NakedCore-powered build succeeded."
