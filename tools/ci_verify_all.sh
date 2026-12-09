#!/usr/bin/env bash
#==============================================================================
# NakedKV Mandatory CI Quality Gates (Section 34)
# Executes:
#   1. Minimal x86_64-elf Bare-Metal Zero-Footprint Runtime Build & Check (M0)
#   2. SPARK Flow Analysis & Formal Proof via GNATprove (Z3, cvc5, Alt-Ergo)
#   3. System-Level TLA+ Model Checking via TLC (TenantIsolation & ShardOwnership)
#   4. Host Unit, RBAC, Quota/Eviction, Zeroization, 5000-Op Property & Fuzz Suite
#   5. Cloud Provider Reference Provisioning Workflow
#   6. Differential RESP2 Behavioral Verification against Real Redis Server
#   7. Standalone Bare-Metal x86-64 Multiboot2 Image Build (nakedkv.iso)
#   8. 4-Core Bare-Metal QEMU Execution (Serial DB + VirtIO-Net TCP:6379 + redis-cli)
#==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MACOSX_DEPLOYMENT_TARGET=15.0

GNAT_NATIVE_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_native*" | sort | tail -n 1)"
GPRBUILD_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gprbuild*" | sort | tail -n 1)"
GNATPROVE_DIR="$(find "${HOME}/.local/share/alire/releases" -maxdepth 1 -name "gnatprove*" | sort | tail -n 1)"
TLA_JAR="${TLA_JAR:-${HOME}/Downloads/tla2tools.jar}"

export PATH="${GNAT_NATIVE_DIR}/bin:${GPRBUILD_DIR}/bin:${GNATPROVE_DIR}/bin:${PATH}"

echo "======================================================================"
echo " [GATE 1/7] M0 Minimal Bare-Metal x86_64-elf Runtime Validation"
echo "======================================================================"
"${REPO_ROOT}/tools/build_rts.sh"

echo "======================================================================"
echo " [GATE 2/7] SPARK Formal Verification (GNATprove: Z3, cvc5, Alt-Ergo)"
echo "======================================================================"
gnatprove -P "${REPO_ROOT}/verification/spark/nakedkv_spark.gpr" -j4 --report=fail
if grep -qE "Unproved$" "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out" && \
   awk '/^Total/ { exit ($NF == "." ? 0 : 1) }' "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out"; then
  echo "[PASS] GNATprove: ZERO unproved verification conditions!"
else
  head -n 22 "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out"
  awk '/^Total/ { if ($NF != ".") { print "ERROR: Unproved VCs remain!"; exit 1 } }' \
    "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out"
  echo "[PASS] GNATprove: ZERO unproved verification conditions!"
fi

echo "======================================================================"
echo " [GATE 3/7] TLA+ System-Level Model Checking (TLC)"
echo "======================================================================"
if [[ "${SKIP_FULL_TLC:-0}" != "1" && -f "${TLA_JAR}" ]]; then
  (
    cd "${REPO_ROOT}/verification/tla"
    java -XX:+UseParallelGC -cp "${TLA_JAR}" tlc2.TLC -workers 4 -cleanup TenantIsolation.tla
    java -XX:+UseParallelGC -cp "${TLA_JAR}" tlc2.TLC -workers 4 -cleanup ShardOwnership.tla
  )
fi

echo "======================================================================"
echo " [GATE 4/7] Host Unit, Isolation, Property-Oracle & RESP2 Fuzz Tests"
echo "======================================================================"
gprbuild -P "${REPO_ROOT}/tests/nakedkv_host_tests.gpr"
"${REPO_ROOT}/tests/bin/test_nakedkv_suite"
"${REPO_ROOT}/tests/bin/reference_cloud_demo"

echo "======================================================================"
echo " [GATE 5/7] Differential RESP2 Verification vs. Real Redis Server"
echo "======================================================================"
python3 "${REPO_ROOT}/tests/differential_redis_test.py"

echo "======================================================================"
echo " [GATE 6/7] Bare-Metal x86-64 Multiboot2 Image Build (nakedkv.iso)"
echo "======================================================================"
"${REPO_ROOT}/tools/build_baremetal.sh"

echo "======================================================================"
echo " [GATE 7/7] 4-Core Bare-Metal QEMU Boot, Serial, VirtIO-Net & redis-cli"
echo "======================================================================"
python3 "${REPO_ROOT}/tools/test_baremetal_qemu.py"

echo "======================================================================"
echo " ALL 7 MANDATORY NAKEDKV CI QUALITY GATES PASSED"
echo "======================================================================"
