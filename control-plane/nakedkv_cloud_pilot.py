#!/usr/bin/env python3
"""
Milestones M9, M10, M13, M14, M15 — NakedKV External Cloud Control Plane
and Two-Node Bare-Metal x86-64 QEMU Cluster Pilot (Sections 21, 22, 23, 24, 25, 26).

Boots TWO simultaneous 4-core W^X bare-metal NakedKV appliances (Node 1 & Node 2)
with zero guest OS and demonstrates:
  1. M9/M10/M15: Persisted control-plane metadata, Ed25519-signed remote tenant
     provisioning (:6380), M8 resource policies, ChaCha20-Poly1305 AEAD encrypted
     customer sessions (:6381), credential rotation, quota resize, suspend/resume,
     and attributable per-tenant cloud billing metrics.
  2. M13 High Availability: Primary-Replica ordered log replication (PULLREPL ->
     APPLYREPL), replica -READONLY enforcement, monotonic fencing tokens (FENCE),
     split-brain write prevention on deposed primary, and zero-data-loss promotion.
  3. M14 Distributed Operation: Cross-node distributed tenant partitioning with
     smart -MOVED client routing across Node 1 & Node 2, plus live zero-data-loss
     tenant migration (MIGFREEZE -> EXPORTSLOT -> IMPORTKEY -> MIGCOMPLETE + purge).
  4. M9/Section 21 Volatility & Reboot Reconciliation: Cold bare-metal reboot of
     Node 1 followed by automated control-plane reconciliation from persisted JSON.
"""
from __future__ import annotations
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time
from typing import Any


def encode_resp2(args: list[str]) -> bytes:
    parts = [f"*{len(args)}\r\n".encode("ascii")]
    for a in args:
        b = a.encode("utf-8")
        parts.append(f"${len(b)}\r\n".encode("ascii") + b + b"\r\n")
    return b"".join(parts)


def recv_resp2(sock: socket.socket, buf: bytearray) -> bytes:
    while True:
        idx = buf.find(b"\r\n")
        if idx != -1:
            p = buf[0:1]
            if p in (b"+", b"-", b":"):
                out = bytes(buf[: idx + 2])
                del buf[: idx + 2]
                return out
            elif p == b"$":
                ln = int(buf[1:idx].decode("ascii"))
                if ln == -1:
                    out = bytes(buf[: idx + 2])
                    del buf[: idx + 2]
                    return out
                need = idx + 2 + ln + 2
                if len(buf) >= need:
                    out = bytes(buf[:need])
                    del buf[:need]
                    return out
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("Unexpected EOF on bare-metal TCP socket")
        buf.extend(chunk)


def strip_ansi(text: str) -> str:
    return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Z0-9]", "", text)


def parse_bulk_from_hex_resp(resp_hex: str) -> bytes | None:
    raw = bytes.fromhex(resp_hex.strip())
    if raw.startswith(b"$-1\r\n"):
        return None
    if not raw.startswith(b"$"):
        raise RuntimeError(f"Expected bulk RESP2 reply, got {raw!r}")
    idx = raw.index(b"\r\n")
    ln = int(raw[1:idx].decode("ascii"))
    return raw[idx + 2 : idx + 2 + ln]


class BareMetalApplianceNode:
    def __init__(
        self,
        node_id: int,
        iso_path: str,
        ovmf_path: str,
        secure_cli: str,
        resp_port: int,
        mgmt_port: int,
        aead_port: int,
    ) -> None:
        self.node_id = node_id
        self.iso_path = iso_path
        self.ovmf_path = ovmf_path
        self.secure_cli = secure_cli
        self.resp_port = resp_port
        self.mgmt_port = mgmt_port
        self.aead_port = aead_port
        self.nonce = 1
        self.proc: subprocess.Popen[bytes] | None = None
        self._serial_buf = bytearray()
        self._lock = threading.Lock()

    def boot(self) -> None:
        self._serial_buf.clear()
        self.nonce = 1
        fw_args: list[str] = []
        if self.ovmf_path:
            if self.ovmf_path.endswith("OVMF.fd") and os.path.getsize(self.ovmf_path) <= 8 * 1024 * 1024:
                fw_args = ["-bios", self.ovmf_path]
            else:
                fw_args = ["-drive", f"if=pflash,format=raw,readonly=on,file={self.ovmf_path}"]
        cmd = [
            "qemu-system-x86_64",
            "-machine", "pc",
            "-cpu", "qemu64,+rdrand",
            "-smp", "4",
            "-m", "256M",
            *fw_args,
            "-cdrom", self.iso_path,
            "-boot", "d",
            "-netdev",
            (
                f"user,id=n{self.node_id},"
                f"hostfwd=tcp:127.0.0.1:{self.resp_port}-10.0.2.15:6379,"
                f"hostfwd=tcp:127.0.0.1:{self.mgmt_port}-10.0.2.15:6380,"
                f"hostfwd=tcp:127.0.0.1:{self.aead_port}-10.0.2.15:6381"
            ),
            "-device", f"virtio-net-pci,netdev=n{self.node_id},disable-modern=on",
            "-device", "ib700",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            "-display", "none",
            "-serial", "stdio",
            "-monitor", "none",
            "-no-reboot",
        ]
        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )

        def _reader() -> None:
            assert self.proc is not None and self.proc.stdout is not None
            while True:
                b = self.proc.stdout.read(1)
                if not b:
                    break
                with self._lock:
                    self._serial_buf.extend(b)

        threading.Thread(target=_reader, daemon=True).start()
        txt = self.wait_serial("[READY] NakedKV Bare-Metal Appliance Ready", timeout_s=45.0)
        assert f"Cluster Node ID        : {self.node_id}" in txt, (
            f"Expected Cluster Node ID {self.node_id} in boot banner:\n{txt}"
        )
        # Warm QEMU slirp ARP cache with one quick RESP2 PING
        with socket.create_connection(("127.0.0.1", self.resp_port), timeout=5.0) as s:
            buf = bytearray()
            s.sendall(encode_resp2(["PING"]))
            assert recv_resp2(s, buf) == b"+PONG\r\n"

    def serial_text(self) -> str:
        with self._lock:
            raw = bytes(self._serial_buf)
        return strip_ansi(raw.decode("latin1", errors="replace"))

    def wait_serial(self, marker: str, timeout_s: float = 35.0) -> str:
        assert self.proc is not None
        deadline = time.time() + timeout_s
        while time.time() < deadline:
            txt = self.serial_text()
            if marker in txt:
                return txt
            if self.proc.poll() is not None:
                raise RuntimeError(f"Node {self.node_id} exited prematurely:\n{txt}")
            time.sleep(0.05)
        raise TimeoutError(f"Node {self.node_id} timed out waiting for {marker!r}:\n{self.serial_text()}")

    def mgmt(self, *args: str, out_hex: bool = False) -> str:
        n = self.nonce
        self.nonce += 1
        cmd = [self.secure_cli, "mgmt"]
        if out_hex:
            cmd.append("--out-hex")
        cmd.extend(["127.0.0.1", str(self.mgmt_port), str(n), *args])
        return subprocess.check_output(cmd, timeout=25.0, text=True).strip()

    def export_tenant_slots(self, tid: int, expected_keys: int) -> list[str]:
        out = subprocess.check_output(
            [
                self.secure_cli,
                "mgmt-export",
                "127.0.0.1",
                str(self.mgmt_port),
                str(self.nonce),
                str(tid),
                str(expected_keys),
            ],
            timeout=90.0,
            text=True,
        ).strip().splitlines()
        kv_hex_list: list[str] = []
        for line in out:
            if line.startswith("KV_HEX="):
                kv_hex_list.append(line.split("=", 1)[1].strip())
            elif line.startswith("NEXT_NONCE="):
                self.nonce = int(line.split("=", 1)[1].strip())
        return kv_hex_list

    def aead(self, *pipe_cmds: str) -> list[str]:
        out = subprocess.check_output(
            [self.secure_cli, "aead", "127.0.0.1", str(self.aead_port), *pipe_cmds],
            timeout=25.0,
            text=True,
        ).strip()
        return out.splitlines()

    def resp_session(self, *cmds: list[str]) -> list[bytes]:
        replies: list[bytes] = []
        with socket.create_connection(("127.0.0.1", self.resp_port), timeout=15.0) as s:
            buf = bytearray()
            for c in cmds:
                s.sendall(encode_resp2(c))
                replies.append(recv_resp2(s, buf))
        return replies

    def poweroff(self) -> None:
        if self.proc is not None and self.proc.poll() is None:
            try:
                assert self.proc.stdin is not None
                self.proc.stdin.write(b"POWEROFF\r\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=5.0)
            except Exception:
                self.proc.kill()
                self.proc.wait()


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    iso_n1 = os.path.join(repo_root, "boot", "build", "nakedkv.iso")
    iso_n2 = os.path.join(repo_root, "boot", "build", "nakedkv_node2.iso")
    secure_cli = os.path.join(repo_root, "tests", "bin", "nakedkv_secure_cli")
    def resolve_ovmf_path() -> str:
        env_p = os.environ.get("OVMF_PATH", "")
        if env_p.lower() == "bios":
            return ""
        for p in (
            env_p,
            "/opt/homebrew/share/qemu/edk2-x86_64-code.fd",
            "/usr/local/share/qemu/edk2-x86_64-code.fd",
            "/usr/share/ovmf/OVMF.fd",
            "/usr/share/OVMF/OVMF_CODE_4M.fd",
            "/usr/share/OVMF/OVMF_CODE.fd",
            "/usr/share/qemu/OVMF.fd",
        ):
            if p and os.path.exists(p):
                return p
        return ""

    ovmf_path = resolve_ovmf_path()
    state_json_path = os.path.join(repo_root, "experiments", "pilot_control_plane_state.json")

    for p in (iso_n1, iso_n2, secure_cli):
        if not os.path.exists(p):
            print(f"ERROR: Missing required artifact {p}", file=sys.stderr)
            return 1

    node1 = BareMetalApplianceNode(1, iso_n1, ovmf_path, secure_cli, 26379, 26380, 26381)
    node2 = BareMetalApplianceNode(2, iso_n2, ovmf_path, secure_cli, 27379, 27380, 27381)
    nodes = {1: node1, 2: node2}

    control_plane_db: dict[str, Any] = {
        "config_version": 1,
        "cluster_nodes": [
            {"node_id": 1, "mgmt_endpoint": "127.0.0.1:26380", "aead_endpoint": "127.0.0.1:26381"},
            {"node_id": 2, "mgmt_endpoint": "127.0.0.1:27380", "aead_endpoint": "127.0.0.1:27381"},
        ],
        "tenants": {},
        "audit_events": [],
    }

    def persist_cp_state(event: str) -> None:
        control_plane_db["config_version"] += 1
        control_plane_db["audit_events"].append(
            {"version": control_plane_db["config_version"], "event": event}
        )
        os.makedirs(os.path.dirname(state_json_path), exist_ok=True)
        with open(state_json_path, "w", encoding="utf-8") as f:
            json.dump(control_plane_db, f, indent=2)

    try:
        print("[PILOT] Booting two 4-core W^X bare-metal x86-64 NakedKV appliances (Node 1 & Node 2)...")
        t1 = threading.Thread(target=node1.boot)
        t2 = threading.Thread(target=node2.boot)
        t1.start()
        t2.start()
        t1.join()
        t2.join()

        assert node1.mgmt("PING") == "+MGMT_PONG"
        assert node2.mgmt("PING") == "+MGMT_PONG"
        print("[PASS] Both bare-metal nodes online & authenticated via Ed25519 management plane (:6380).")

        # =====================================================================
        # PHASE 1: M9 / M10 / M15 Multi-Customer Cloud Provisioning & AEAD TLS
        # =====================================================================
        # Customer A: AcmeFinTech (Tenant 3, HA Replicated Cache across Node 1 -> Node 2)
        for n in (node1, node2):
            assert n.mgmt("PROVISION", "3", "32", "acme_ro", "acme_rw", "acme_adm") == "+OK"
            assert n.mgmt("CONFIGM8", "3", "10", "8", "65536") == "+OK"
        control_plane_db["tenants"]["3"] = {
            "customer": "AcmeFinTech",
            "profile": "highly_available_cache",
            "quota": 32,
            "nodes": [1, 2],
            "creds": ["acme_ro", "acme_rw", "acme_adm"],
            "weight": 10,
        }
        persist_cp_state("Provisioned Tenant 3 (AcmeFinTech) on Nodes 1 & 2")

        # Customer B: BioGenomics (Tenant 4, Dedicated-Resource Cache on Node 1)
        assert node1.mgmt("PROVISION", "4", "32", "bio_ro", "bio_rw", "bio_adm") == "+OK"
        assert node1.mgmt("CONFIGM8", "4", "5", "8", "65536") == "+OK"
        control_plane_db["tenants"]["4"] = {
            "customer": "BioGenomics",
            "profile": "migratable_performance_cache",
            "quota": 32,
            "nodes": [1],
            "creds": ["bio_ro", "bio_rw", "bio_adm"],
            "weight": 5,
        }
        persist_cp_state("Provisioned Tenant 4 (BioGenomics) on Node 1")

        # Customer C: CloudScaleAI (Tenant 5, Cross-Node Distributed Cache across Node 1 & Node 2)
        for n in (node1, node2):
            assert n.mgmt("PROVISION", "5", "64", "ai_ro", "ai_rw", "ai_adm") == "+OK"
            assert n.mgmt("SETPARTITIONS", "5", "1", "2", "1", "2") == "+OK"
        control_plane_db["tenants"]["5"] = {
            "customer": "CloudScaleAI",
            "profile": "distributed_cache",
            "quota": 64,
            "nodes": [1, 2],
            "partitions": [1, 2, 1, 2],
            "creds": ["ai_ro", "ai_rw", "ai_adm"],
            "weight": 8,
        }
        persist_cp_state("Provisioned Tenant 5 (CloudScaleAI) striped [1,2,1,2]")

        # Verify encrypted ChaCha20-Poly1305 AEAD (:6381) customer workload & lifecycle ops
        bio_aead = node1.aead(
            "AUTH|4|bio_rw",
            "SET|dna:seq:1|ACGTACGT_01",
            "SET|dna:seq:2|TGCATGCA_02",
            "SET|dna:seq:3|GGCCAAUU_03",
            "GET|dna:seq:1",
        )
        assert bio_aead == ["+OK", "+OK", "+OK", "+OK", "$11\\nACGTACGT_01"], f"Bio AEAD: {bio_aead}"

        # Suspend -> verify blocked -> Resume -> Resize -> Credential Rotation
        assert node1.mgmt("SUSPEND", "4") == "+OK"
        susp_rep = node1.aead("AUTH|4|bio_rw")
        assert susp_rep[0].startswith("-"), f"Suspended tenant must fail AUTH, got {susp_rep}"
        assert node1.mgmt("RESUME", "4") == "+OK"
        assert node1.mgmt("RESIZE", "4", "48") == "+OK"
        assert node1.mgmt("ROTATE", "4", "bio_ro_v2", "bio_rw_v2", "bio_adm_v2") == "+OK"
        control_plane_db["tenants"]["4"]["quota"] = 48
        control_plane_db["tenants"]["4"]["creds"] = ["bio_ro_v2", "bio_rw_v2", "bio_adm_v2"]
        persist_cp_state("Rotated credentials & resized Tenant 4 (BioGenomics) to 48 slots")

        old_cred_rep = node1.aead("AUTH|4|bio_rw")
        assert old_cred_rep[0].startswith("-"), "Revoked v1 credential must be rejected"
        new_cred_rep = node1.aead("AUTH|4|bio_rw_v2", "GET|dna:seq:2")
        assert new_cred_rep == ["+OK", "$11\\nTGCATGCA_02"]
        print("[PASS] Phase 1 (M9/M10/M15): 3 customers provisioned, AEAD :6381, suspend/resume, resize & rotation verified.")

        # =====================================================================
        # PHASE 2: M13 High Availability — Replication, Fencing & Failover
        # =====================================================================
        assert node1.mgmt("SETROLE", "PRIMARY", "1", "1") == "+OK"
        assert node2.mgmt("SETROLE", "REPLICA", "1", "1") == "+OK"

        # Verify Replica Node 2 rejects direct customer writes with -READONLY
        ro_check = node2.resp_session(
            ["AUTH", "3", "acme_rw"],
            ["SET", "fin:illegal", "blocked"],
        )
        assert ro_check[0] == b"+OK\r\n" and ro_check[1].startswith(b"-READONLY"), f"Expected -READONLY: {ro_check}"

        # Customer A writes critical financial records to Primary Node 1 over AEAD :6381
        acme_writes = node1.aead(
            "AUTH|3|acme_rw",
            "SET|fin:tx:1001|98500USD",
            "SET|fin:tx:1002|42000USD",
        )
        assert acme_writes == ["+OK", "+OK", "+OK"]

        # Control-plane replication shipper streams Seq 1..2 from Node 1 -> Node 2
        for seq in (1, 2):
            raw_hex = node1.mgmt("PULLREPL", str(seq), out_hex=True)
            pkt = parse_bulk_from_hex_resp(raw_hex)
            assert pkt is not None, f"Expected replication record at seq={seq}"
            apply_res = node2.mgmt("APPLYREPL", "1", "1", str(seq), f"hex:{pkt.hex()}")
            assert apply_res == "+OK", f"Replica APPLYREPL seq={seq} failed: {apply_res}"

        # Trigger HA Failover: Fence deposed Primary Node 1 (Token=2), Promote Node 2 (Epoch=2, Token=2)
        assert node1.mgmt("FENCE", "2") == "+OK"
        assert node2.mgmt("SETROLE", "PRIMARY", "2", "2") == "+OK"
        persist_cp_state("M13 Failover: Fenced Node 1 (token=2), Promoted Node 2 to PRIMARY (epoch=2, token=2)")

        # Verify deposed old primary Node 1 strictly blocks split-brain writes!
        split_brain = node1.resp_session(
            ["AUTH", "3", "acme_rw"],
            ["SET", "fin:tx:1001", "CORRUPT_SPLIT_BRAIN"],
        )
        assert split_brain[1].startswith(b"-READONLY"), f"Fenced primary must reject write: {split_brain}"

        # Verify promoted Primary Node 2 serves all replicated customer data & accepts new writes!
        failover_verify = node2.aead(
            "AUTH|3|acme_rw",
            "GET|fin:tx:1001",
            "GET|fin:tx:1002",
            "SET|fin:tx:1003|77700USD_PostFailover",
            "GET|fin:tx:1003",
        )
        assert failover_verify == [
            "+OK",
            "$8\\n98500USD",
            "$8\\n42000USD",
            "+OK",
            "$21\\n77700USD_PostFailover",
        ], f"Failover data check failed: {failover_verify}"
        print("[PASS] Phase 2 (M13 HA): Replication stream, replica -READONLY, fencing, split-brain prevention & failover verified.")

        # =====================================================================
        # PHASE 3: M14 Cross-Node Distributed Sharding & Live Tenant Migration
        # =====================================================================
        # Re-enable Node 1 as active cluster member at Epoch=3, Token=3 for M14 multi-node sharding
        assert node1.mgmt("SETROLE", "STANDALONE", "3", "3") == "+OK"
        assert node2.mgmt("SETROLE", "STANDALONE", "3", "3") == "+OK"

        # 3A. Cross-Node Sharding for Customer C (CloudScaleAI, Tenant 5, partitions=[1,2,1,2])
        routed_nodes_hit: set[int] = set()

        def distributed_cmd(prefer_node: int, *cmd_args: str) -> bytes:
            cur_n = prefer_node
            for _ in range(3):
                reps = nodes[cur_n].resp_session(["AUTH", "5", "ai_rw"], list(cmd_args))
                assert reps[0] == b"+OK\r\n"
                r = reps[1]
                if r.startswith(b"-MOVED "):
                    cur_n = int(r.decode("ascii").strip().split()[1])
                    continue
                routed_nodes_hit.add(cur_n)
                return r
            raise RuntimeError("Exceeded -MOVED redirect hops")

        for i in range(10):
            k = f"embed:vec:{i}"
            v = f"tensor_payload_{i}"
            assert distributed_cmd(1, "SET", k, v) == b"+OK\r\n"
            # Query deliberately from the opposite node first to exercise -MOVED redirects
            got = distributed_cmd(2, "GET", k)
            assert got == f"${len(v)}\r\n{v}\r\n".encode("ascii")

        assert routed_nodes_hit == {1, 2}, f"Expected keys distributed across both Node 1 & Node 2, got {routed_nodes_hit}"
        print("[PASS] Phase 3A (M14 Sharding): Cross-node distributed tenant striped across Node 1 & Node 2 with -MOVED routing.")

        # 3B. Live Zero-Data-Loss Tenant Migration of Customer B (BioGenomics, Tenant 4) Node 1 -> Node 2
        assert node2.mgmt("PROVISION", "4", "48", "bio_ro_v2", "bio_rw_v2", "bio_adm_v2") == "+OK"
        assert node1.mgmt("MIGFREEZE", "4", "2") == "+OK"

        # Verify frozen source serves zero-downtime GETs while blocking SET writes with -TRYAGAIN
        frozen_rep = node1.resp_session(
            ["AUTH", "4", "bio_rw_v2"],
            ["GET", "dna:seq:1"],
            ["SET", "dna:seq:1", "mutated_during_freeze"],
        )
        assert frozen_rep[1] == b"$11\r\nACGTACGT_01\r\n", f"Expected zero-downtime GET during freeze: {frozen_rep}"
        assert frozen_rep[2].startswith(b"-TRYAGAIN"), f"Expected -TRYAGAIN on SET during migration freeze: {frozen_rep}"

        exported_kvs = node1.export_tenant_slots(tid=4, expected_keys=3)
        assert len(exported_kvs) == 3, f"Expected 3 exported live keys for Tenant 4, got {len(exported_kvs)}"
        for kv_hex in exported_kvs:
            assert node2.mgmt("IMPORTKEY", "4", f"hex:{kv_hex}") == "+OK"

        # Complete migration on source Node 1 (cuts over placement to Node 2 + zeroizes Node 1 shards!)
        assert node1.mgmt("MIGCOMPLETE", "4", "2") == "+OK"
        control_plane_db["tenants"]["4"]["nodes"] = [2]
        persist_cp_state("M14 Live Migration: Migrated Tenant 4 (BioGenomics, 3 keys) Node 1 -> Node 2 & purged source")

        redir_rep = node1.resp_session(["AUTH", "4", "bio_rw_v2"], ["GET", "dna:seq:1"])
        assert redir_rep[1].startswith(b"-MOVED 2"), f"Expected -MOVED 2 after MIGCOMPLETE: {redir_rep}"

        dest_verify = node2.aead(
            "AUTH|4|bio_rw_v2",
            "GET|dna:seq:1",
            "GET|dna:seq:2",
            "GET|dna:seq:3",
        )
        assert dest_verify == [
            "+OK",
            "$11\\nACGTACGT_01",
            "$11\\nTGCATGCA_02",
            "$11\\nGGCCAAUU_03",
        ], f"Migrated keys mismatch on Node 2: {dest_verify}"
        print("[PASS] Phase 3B (M14 Migration): Live tenant migration Node 1 -> Node 2 completed with zero data loss & source purge.")

        # =====================================================================
        # PHASE 4: Billing Telemetry & Bare-Metal Node Reboot Reconciliation
        # =====================================================================
        m_t3_n2 = int(node2.mgmt("METRICS", "3")[1:])
        m_t4_n2 = int(node2.mgmt("METRICS", "4")[1:])
        m_t5_n1 = int(node1.mgmt("METRICS", "5")[1:])
        m_t5_n2 = int(node2.mgmt("METRICS", "5")[1:])
        assert m_t3_n2 >= 4 and m_t4_n2 >= 3 and (m_t5_n1 + m_t5_n2) >= 20
        print(
            f"[BILLING] Attributable Ops -> AcmeFinTech(T3@N2)={m_t3_n2}, "
            f"BioGenomics(T4@N2)={m_t4_n2}, CloudScaleAI(T5@N1+N2)={m_t5_n1 + m_t5_n2}"
        )

        # Reboot Node 1 cleanly and reconcile persisted control-plane configuration!
        print("[PILOT] Cold-rebooting bare-metal Node 1 and reconciling persisted JSON tenant state...")
        node1.poweroff()
        node1.boot()
        with open(state_json_path, "r", encoding="utf-8") as f:
            persisted = json.load(f)

        for tid_str, tcfg in persisted["tenants"].items():
            if 1 in tcfg["nodes"]:
                ro, rw, adm = tcfg["creds"]
                assert node1.mgmt("PROVISION", tid_str, str(tcfg["quota"]), ro, rw, adm) == "+OK"
                if "partitions" in tcfg:
                    p = [str(x) for x in tcfg["partitions"]]
                    assert node1.mgmt("SETPARTITIONS", tid_str, *p) == "+OK"

        # Verify reconciled Tenant 5 works immediately on rebooted Node 1 over AEAD :6381!
        reconciled_aead = node1.aead("AUTH|5|ai_rw", "PING")
        assert reconciled_aead == ["+OK", "+PONG"]
        persist_cp_state("Reconciled bare-metal Node 1 after cold reboot")
        print(f"[PASS] Phase 4 (M9/M15): Bare-metal Node 1 cold reboot & persisted state reconciliation verified ({state_json_path}).")

        print("\n=== ALL M9/M10/M13/M14/M15 MULTI-NODE BARE-METAL CLOUD PILOT TESTS PASSED ===")
        return 0

    finally:
        node1.poweroff()
        node2.poweroff()


if __name__ == "__main__":
    sys.exit(main())
