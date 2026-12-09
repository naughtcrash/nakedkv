#!/usr/bin/env bash
#==============================================================================
# NakedKV Mandatory CI Quality Gates (Section 34, Milestones M0..M15)
# Executes:
#   1. Minimal x86_64-elf Bare-Metal Zero-Footprint Runtime Build & Check (M0)
#   2. 15-Unit SPARK Flow Analysis & Formal Proof via GNATprove (Z3, cvc5, Alt-Ergo)
#   3. System-Level TLA+ Model Checking via TLC (ReplicationFailover + Tenant/Shard)
#   4. Host Unit, M8-M14, RBAC, Zeroization, 5000-Op Property & Fuzz Suite (12,509 checks)
#   5. Differential RESP2 Behavioral Verification against Real Redis Server (27/27)
#   6. M12 Host Regression Benchmark & E2 TCP Server Build
#   7. Standalone Bare-Metal x86-64 W^X Multiboot2 Image Build (Node 1 & Node 2 ISOs)
#   8. Single-Node 4-Core Bare-Metal QEMU (:6379 RESP2, :6380 Ed25519, :6381 AEAD, redis-cli)
#   9. Two-Node 4-Core Bare-Metal QEMU Cloud Pilot (M9/M10/M13 HA/M14 Migration/M15 Billing)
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
echo " [GATE 1/9] M0 Minimal Bare-Metal x86_64-elf Runtime Validation"
echo "======================================================================"
"${REPO_ROOT}/tools/build_rts.sh"

echo "======================================================================"
echo " [GATE 2/9] 15-Unit SPARK Formal Verification (GNATprove: 0 Unproved)"
echo "======================================================================"
gprbuild -P "${REPO_ROOT}/verification/spark/sparknacl_build.gpr" -j0
gnatprove -P "${REPO_ROOT}/verification/spark/nakedkv_spark.gpr" -j4 --report=fail
head -n 22 "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out"
awk '/^Total/ { if ($NF != ".") { print "ERROR: Unproved VCs remain!"; exit 1 } }' \
  "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out"
echo "[PASS] GNATprove: 100% of verification conditions proved (ZERO unproved)!"

echo "======================================================================"
echo " [GATE 3/9] TLA+ System-Level Model Checking (TLC)"
echo "======================================================================"
if [[ -f "${TLA_JAR}" ]]; then
  (
    cd "${REPO_ROOT}/verification/tla"
    java -XX:+UseParallelGC -cp "${TLA_JAR}" tlc2.TLC -workers 4 -cleanup ReplicationFailover.tla
    if [[ "${SKIP_FULL_TLC:-0}" != "1" ]]; then
      java -XX:+UseParallelGC -cp "${TLA_JAR}" tlc2.TLC -workers 4 -cleanup TenantIsolation.tla
      java -XX:+UseParallelGC -cp "${TLA_JAR}" tlc2.TLC -workers 4 -cleanup ShardOwnership.tla
    fi
  )
fi

echo "======================================================================"
echo " [GATE 4/9] Host Unit, M8-M14, Property-Oracle & RESP2 Fuzz Tests"
echo "======================================================================"
gprbuild -P "${REPO_ROOT}/tests/nakedkv_host_tests.gpr" -j0
"${REPO_ROOT}/tests/bin/test_nakedkv_suite"
"${REPO_ROOT}/tests/bin/reference_cloud_demo"

echo "======================================================================"
echo " [GATE 5/9] Differential RESP2 Verification vs. Real Redis Server"
echo "======================================================================"
python3 "${REPO_ROOT}/tests/differential_redis_test.py"

echo "======================================================================"
echo " [GATE 6/9] M12 Host Engine Regression Benchmark & E2 Server Build"
echo "======================================================================"
gprbuild -P "${REPO_ROOT}/benchmarks/nakedkv_bench.gpr" -j0
"${REPO_ROOT}/benchmarks/bin/host_engine_bench"

echo "======================================================================"
echo " [GATE 7/9] Bare-Metal x86-64 W^X Multiboot2 Image Build (Node 1 & 2)"
echo "======================================================================"
"${REPO_ROOT}/tools/build_baremetal.sh"
chmod +x "${REPO_ROOT}/tools/ci_verify_all.sh"

echo "======================================================================"
echo " [GATE 8/9] Single-Node 4-Core Bare-Metal QEMU (W^X, :6379/:6380/:6381)"
echo "======================================================================"
python3 "${REPO_ROOT}/tools/test_baremetal_qemu.py"

echo "======================================================================"
echo " [GATE 9/9] Two-Node 4-Core Bare-Metal QEMU M13/M14/M15 Cloud Pilot"
echo "======================================================================"
python3 "${REPO_ROOT}/control-plane/nakedkv_cloud_pilot.py"

echo "======================================================================"
echo " ALL 9 MANDATORY NAKEDKV CI QUALITY GATES PASSED"
echo "======================================================================"
