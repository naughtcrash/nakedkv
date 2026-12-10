#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RTS_DIR="${REPO_ROOT}/runtime"
ADAINC="${RTS_DIR}/adainclude"
ADALIB="${RTS_DIR}/adalib"

# Locate x86_64-elf toolchain and reference target-independent pure GNAT specs
X86_TOOLCHAIN_DIR=""
if [[ -d "${HOME}/.local/share/alire/toolchains" ]]; then
  X86_TOOLCHAIN_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_x86_64_elf*" | sort | tail -n 1)"
fi
NATIVE_TOOLCHAIN_DIR=""
if [[ -d "${HOME}/.local/share/alire/toolchains" ]]; then
  NATIVE_TOOLCHAIN_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_native*" | sort | tail -n 1)"
fi

if [[ -n "${X86_TOOLCHAIN_DIR}" ]]; then
  X86_BIN="${X86_TOOLCHAIN_DIR}/bin"
elif command -v x86_64-elf-gcc >/dev/null 2>&1; then
  X86_BIN="$(dirname "$(command -v x86_64-elf-gcc)")"
else
  echo "ERROR: gnat_x86_64_elf toolchain not found" >&2
  exit 1
fi

CC="${X86_BIN}/x86_64-elf-gcc"
AR="${X86_BIN}/x86_64-elf-ar"
RANLIB="${X86_BIN}/x86_64-elf-ranlib"

mkdir -p "${ADAINC}" "${ADALIB}"

# Copy pure target-independent GNAT intrinsic specs (GPL-3.0-or-later WITH GCC-exception-3.1) if not present
if [[ -n "${NATIVE_TOOLCHAIN_DIR}" ]]; then
  SRC_INC="$(find "${NATIVE_TOOLCHAIN_DIR}" -name "interfac.ads" -exec dirname {} \; | head -n 1)"
  for unit in ada.ads interfac.ads a-unccon.ads s-stoele.ads s-stoele.adb s-maccod.ads s-atacco.ads s-atacco.adb s-unstyp.ads; do
    if [[ ! -f "${ADAINC}/${unit}" ]]; then
      cp "${SRC_INC}/${unit}" "${ADAINC}/${unit}"
      chmod 644 "${ADAINC}/${unit}"
    fi
  done
fi

rm -f "${ADALIB}"/*.o "${ADALIB}"/*.ali "${ADALIB}/libgnat.a"

CFLAGS=(-c -gnatg -gnatyN -gnat2022 -O2 -mno-red-zone -fno-pic -fno-pie -ffunction-sections -fdata-sections -nostdinc -I"${ADAINC}")
APP_FLAGS=(-c -gnat2022 -O2 -mno-red-zone -fno-pic -fno-pie -ffunction-sections -fdata-sections -nostdinc "-gnatec=${RTS_DIR}/gnat.adc" -I"${ADAINC}")

echo "[RTS] Compiling GNAT minimal Zero-Footprint runtime units for x86_64-elf..."
(
  cd "${ADALIB}"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/ada.ads"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/system.ads"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/interfac.ads"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/s-stoele.adb"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/s-maccod.ads"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/a-unccon.ads"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/s-unstyp.ads"
  "${CC}" "${CFLAGS[@]}" "${ADAINC}/s-parame.ads"
  "${CC}" "${APP_FLAGS[@]}" "${ADAINC}/last_chance_handler.adb"
  "${CC}" "${CFLAGS[@]}" "-gnatec=${RTS_DIR}/gnat.adc" "${ADAINC}/s-secsta.adb"
  "${CC}" "${APP_FLAGS[@]}" "${ADAINC}/gnat_mem_builtins.adb"

  "${AR}" rcs libgnat.a ./*.o
  "${RANLIB}" libgnat.a
  chmod 444 ./*.ali
)

echo "[RTS] Verifying x86_64-elf-gnatls --RTS=${RTS_DIR}:"
"${X86_BIN}/x86_64-elf-gnatls" -v "--RTS=${RTS_DIR}"
echo "[RTS] Built ${ADALIB}/libgnat.a successfully."
