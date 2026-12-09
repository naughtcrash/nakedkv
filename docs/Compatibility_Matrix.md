# NakedKV Redis & Valkey Protocol Compatibility Matrix

Per Section 12 (*"Publish a Redis and Valkey compatibility matrix. Never claim full compatibility based only on SET and GET working"*), this document specifies the exact command-by-command, transport-port, cluster-routing, and multi-tenant behavioral semantics implemented and verified in NakedKV `0.2.0-M0..M15`.

---

## 1. Network Ports & Wire Framing

| Port / Channel | Framing & Security | Purpose |
| :--- | :--- | :--- |
| **TCP `:6379`** & **Serial `COM1`** | RESP2 Multibulk (`*<N>\r\n$<L>\r\n...`) & Inline Console | Isolated testing & `redis-cli` interoperability (requires `AUTH <tid> <secret>` before data access). |
| **TCP `:6381`** (Production Data Plane) | X25519 ECDH + Ed25519 Server Signature + HKDF-SHA256 + RFC 8439 `ChaCha20-Poly1305` AEAD (`[2B Len \|\| Ciphertext \|\| 16B Tag]`) wrapping RESP2 | Authenticated encrypted production customer connections (Milestone M10). |
| **TCP `:6380`** (Provider Control Plane) | `[2B Frame_Len \|\| 64B Ed25519 Sig \|\| 8B Monotonic Nonce \|\| RESP2 Mgmt Payload]` | Out-of-band cloud provider provisioning, M8 resource policy, M13 HA replication/fencing, M14 sharding/live migration, and billing metrics. |
| **RESP3 (`HELLO 3`)** | Not yet enabled | Explicitly returns `-ERR unknown or unsupported command`. |

---

## 2. Customer Data-Plane Command Matrix (`:6379` & `:6381`)

| Command | Stage | Status | Multi-Tenant / HA / Distributed Semantics | Differential / Cluster Tested? |
| :--- | :---: | :--- | :--- | :---: |
| `PING [message]` | M1 (Stage 1) | **Supported & Proven** | Returns `+PONG\r\n` or bulk `$<len>\r\n<message>\r\n`. | Yes (`redis-server`, `redis-cli`, AEAD `:6381`) |
| `AUTH <tenant_id> <secret>` | M1 / M7 / M10 | **Supported & Proven** | Salted SHA-256 constant-time verification; binds `(Tenant_ID, Epoch, Cred_Gen, Role, Expires_At)` and enforces `Max_Connections` & 5-attempt lockout. | Host + Bare-Metal `:6379`/`:6381` |
| `SET key value [EX s \| PX ms]` | M1 (Stage 1) | **Supported & Proven** | Proven against `Model_Lookup`; enforces quota/eviction, M13 write fencing (`-READONLY` on replica/fenced primary) & primary replication log, and M14 node routing (`-MOVED`/`-TRYAGAIN`). | Yes (`27/27` Redis diff + 2-node HA/Mig) |
| `GET key` | M1 (Stage 1) | **Supported & Proven** | Binary-safe bulk reply or `$-1\r\n` if missing/expired; zero-downtime reads served even during `MIGFREEZE`; redirects remote keys with `-MOVED <node_id>`. | Yes |
| `DEL key` | M1 (Stage 1) | **Supported & Proven** | Single-key atomic delete (`:1` or `:0`); zeroizes freed memory, releases quota slot, logs `ROp_Del` on primary. | Yes |
| `EXISTS key` | M1 (Stage 1) | **Supported & Proven** | Single-key existence check (`:1` or `:0`), honoring lazy TTL expiration and cross-node `-MOVED`. | Yes |
| `INCR` / `DECR` / `INCRBY` / `DECRBY` | Stage 2 | **Supported & Proven** | Signed 64-bit decimal arithmetic; rejects non-integers and 64-bit signed overflow without UB; records updated value to primary replication log. | Yes |
| `SETNX key value` | Stage 2 | **Supported & Proven** | Inserts iff key is absent or expired in authenticated tenant's namespace (`:1` or `:0`); logs to primary stream when `:1`. | Yes |
| `GETDEL key` | Stage 2 | **Supported & Proven** | Atomically returns value (or `$-1`), deletes + zeroizes slot, and logs `ROp_Del` on primary. | Yes |
| `EXPIRE` / `PEXPIRE` / `TTL` / `PTTL` / `PERSIST` | Stage 2 | **Supported & Proven** | Millisecond/second expiration management with overflow-safe rounding. | Yes |
| `DBSIZE` | Stage 2 | **Supported & Proven** | **Strictly tenant-scoped:** counts live keys belonging ONLY to the authenticated tenant across local shards. | Yes |
| `FLUSHDB` | Stage 2 | **Supported & Proven** | **Strictly tenant-scoped & RBAC-gated:** requires `Role_Tenant_Admin`; purges and zeroizes ONLY the authenticated tenant's keys and logs `ROp_Flush_Tenant`. | Yes |
| `KEYS`, `SCAN`, `FLUSHALL`, `CONFIG`, `DEBUG`, `SHUTDOWN` | Security Policy | **Explicitly Disabled** | Deterministically rejected on customer data ports with `-ERR command disabled by NakedKV multi-tenant security policy`. | Host Suite |
| `MGET`, `MSET`, Hashes, Lists, Sets, ZSets, `MULTI`/`EXEC`, Pub/Sub | Future Roadmap | **Not Implemented** | Requires cross-shard / cross-node multi-key transaction TLA+ model before enabling. | N/A |

---

## 3. Signed Cloud Control-Plane Verbs (`:6380` Only)

All `:6380` frames require a valid 64-byte **Ed25519 signature** from the pinned Provider Public Key and a strictly increasing 64-bit `Nonce > Last_Signed_Nonce`:
- **Node & Billing:** `PING`, `NODESTATUS`, `METRICS <tid>`
- **Tenant Lifecycle & M8 Quotas:** `PROVISION <tid> <quota> <ro> <rw> <adm>`, `SUSPEND <tid>`, `RESUME <tid>`, `DELETE <tid>`, `RESIZE <tid> <quota>`, `ROTATE <tid> <ro> <rw> <adm>`, `CONFIGM8 <tid> <weight> <max_conns> <byte_burst>`
- **M13 High Availability:** `SETROLE <STANDALONE|PRIMARY|REPLICA|FENCED> <epoch> <token>`, `FENCE <higher_token>`, `PULLREPL <seq>`, `APPLYREPL <epoch> <token> <seq> <packed_record>`
- **M14 Distributed Sharding & Live Migration:** `SETPARTITIONS <tid> <n0> <n1> <n2> <n3>`, `MIGFREEZE <tid> <target_node>`, `EXPORTSLOT <tid> <global_idx>`, `IMPORTKEY <tid> <packed_kv>`, `MIGCOMPLETE <tid> <target_node>`
