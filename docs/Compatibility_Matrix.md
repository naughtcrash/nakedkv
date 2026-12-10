# NakedKV Redis & Valkey Protocol Compatibility Matrix

Per Section 12 (*"Publish a Redis and Valkey compatibility matrix. Never claim full compatibility based only on SET and GET working"*), this document specifies the exact command-by-command, protocol-version (`RESP2` and `RESP3`), transport-port, cluster-routing, and multi-tenant behavioral semantics implemented and verified in NakedKV `0.3.0-M0..M15`.

---

## 1. Network Ports & Wire Framing (`RESP2` & `RESP3`)

| Port / Channel | Framing & Security | Purpose |
| :--- | :--- | :--- |
| **TCP `:6379`** & **Serial `COM1`** | `RESP2` (`*`, `$`, `+`, `-`, `:`) & `RESP3` (`%` Maps, `_` Null, `#t`/`#f` Booleans via `HELLO 3`) | Isolated testing & `redis-cli` interoperability (requires `AUTH <tid> <secret>` or `HELLO 3 AUTH <tid> <secret>` before data access). |
| **TCP `:6381`** (Production Data Plane) | X25519 ECDH + Ed25519 Server Signature + HKDF-SHA256 + RFC 8439 `ChaCha20-Poly1305` AEAD (`[2B Len \|\| Ciphertext \|\| 16B Tag]`) wrapping `RESP2` / `RESP3` | Authenticated encrypted production customer connections (Milestone M10). |
| **TCP `:6380`** (Provider Control Plane) | `[2B Frame_Len \|\| 64B Ed25519 Sig \|\| 8B Monotonic Nonce \|\| RESP2 Mgmt Payload]` | Out-of-band cloud provider provisioning, M8 resource policy, signed software updates (`VERIFYUPDATE`), M13 HA replication/fencing, M14 sharding/live migration, and billing metrics. |

---

## 2. Customer Data-Plane Command Matrix (`:6379` & `:6381`, `86/86` Differential Parity vs `redis-server 8.10.2`)

| Command Family / Verb | Stage | Status | Multi-Tenant / Protocol / HA Semantics | Verified Against Real Redis? |
| :--- | :---: | :--- | :--- | :---: |
| `HELLO [2 \| 3 [AUTH <tid> <secret>]]` | `RESP3` | **Supported & Proven** | Switches per-connection wire encoding between `RESP2` (`$-1\r\n`, `*14\r\n...`) and `RESP3` (`_\r\n`, `%7\r\n...` typed map); supports inline salted SHA-256 authentication. | Yes (`RESP2` & `RESP3` null/map parity) |
| `PING [message]` | Stage 1 | **Supported & Proven** | Returns `+PONG\r\n` or bulk `$<len>\r\n<message>\r\n`. | Yes |
| `AUTH <tenant_id> <secret>` | Stage 1 / M10 | **Supported & Proven** | Salted SHA-256 constant-time verification; binds `(Tenant_ID, Epoch, Cred_Gen, Role, Expires_At)` and enforces `Max_Connections` & 5-attempt lockout. | Host + Bare-Metal `:6379`/`:6381` |
| `SET`, `GET`, `DEL`, `EXISTS` | Stage 1 | **Supported & Proven** | Proven against `Model_Lookup`; enforces `-WRONGTYPE`, quota/eviction, `RESP2` (`$-1\r\n`) vs `RESP3` (`_\r\n`) null encoding, M13 `-READONLY` fencing, and M14 `-MOVED`/`-TRYAGAIN` routing. | Yes |
| `INCR`, `DECR`, `INCRBY`, `DECRBY` | Stage 2 | **Supported & Proven** | Signed 64-bit decimal arithmetic; rejects non-integers, `-WRONGTYPE`, and 64-bit signed overflow without UB. | Yes |
| `SETNX`, `GETDEL`, `TYPE` | Stage 2 | **Supported & Proven** | Conditional insert, atomic get-and-delete with zeroization, and canonical type inspection (`string`, `hash`, `list`, `set`, `zset`, `none`). | Yes |
| `EXPIRE`, `PEXPIRE`, `TTL`, `PTTL`, `PERSIST` | Stage 2 | **Supported & Proven** | Millisecond/second expiration management across string KV slots with overflow-safe rounding. | Yes |
| `MSET k1 v1 [k2 v2 ...]`, `MGET k1 [k2 ...]` | Stage 3 | **Supported & Proven** | Cross-shard all-or-nothing `MSET` (pre-validates tenant quota headroom & shard capacity before committing, matching `MultiKeyTransactions.tla`) and cross-shard `MGET` (`RESP2`/`RESP3` null-aware). | Yes |
| **Hashes:** `HSET`, `HGET`, `HDEL`, `HEXISTS`, `HLEN` | Stage 3 | **Supported & Proven** | Tenant-isolated, quota-charged hash maps (`16` fields/hash); enforces `-WRONGTYPE` against string/list/set/zset keys and zeroizes freed fields/containers. | Yes |
| **Lists:** `LPUSH`, `RPUSH`, `LPOP`, `RPOP`, `LLEN` | Stage 3 | **Supported & Proven** | Tenant-isolated, quota-charged double-ended lists; automatically deletes & zeroizes container when final element is popped (`TYPE -> none`). | Yes |
| **Sets:** `SADD`, `SREM`, `SISMEMBER`, `SCARD` | Stage 3 | **Supported & Proven** | Tenant-isolated, quota-charged unique member sets; auto-reclaims & zeroizes empty set container. | Yes |
| **Sorted Sets:** `ZADD`, `ZREM`, `ZSCORE`, `ZCARD`, `ZRANK` | Stage 3 | **Supported & Proven** | Tenant-isolated, quota-charged 64-bit integer-scored sorted sets maintaining ascending `(Score, Member_Lexicographical)` order (`0`-based `ZRANK`). | Yes |
| **Transactions:** `MULTI`, `EXEC`, `DISCARD` | Stage 3 | **Supported & Proven** | Per-connection bounded transaction queue (`8` commands/txn); queues validated commands with `+QUEUED\r\n` and executes atomically on `EXEC` as `*<N>\r\n...` multibulk array. | Yes |
| **Pub/Sub:** `SUBSCRIBE`, `UNSUBSCRIBE`, `PUBLISH`, `POLLSUB` | Stage 3 | **Supported & Proven** | Strictly tenant-scoped channel broker (`(Tenant_ID, Channel)`): `PUBLISH` in Tenant $A$ is formally proven never to reach subscribers in Tenant $B$ ($B \neq A$). | Yes (`SUBSCRIBE`/`UNSUBSCRIBE`/`PUBLISH` frames) |
| `DBSIZE`, `FLUSHDB` | Stage 2/3 | **Supported & Proven** | **Strictly tenant-scoped:** `DBSIZE` sums string + structured keys for the authenticated tenant; `FLUSHDB` (`Role_Tenant_Admin`) purges & zeroizes only that tenant's KV, structures, and Pub/Sub state. | Yes |
| `KEYS`, `SCAN`, `FLUSHALL`, `CONFIG`, `DEBUG`, `SHUTDOWN` | Security Policy | **Explicitly Disabled** | Deterministically rejected on customer ports with `-ERR command disabled by NakedKV multi-tenant security policy`. | Host Suite |

---

## 3. Signed Cloud Control-Plane Verbs (`:6380` Only)

All `:6380` frames require a valid 64-byte **Ed25519 signature** from the pinned Provider Public Key and a strictly increasing 64-bit `Nonce > Last_Signed_Nonce`:
- **Node, Signed Updates & Billing:** `PING`, `NODESTATUS`, `METRICS <tid>`, `VERIFYUPDATE <208_hex_char_signed_manifest>` (Ed25519 + SHA-256 ELF manifest + monotonic `Build_Seq > Installed_Seq` anti-rollback)
- **Tenant Lifecycle & M8 Quotas:** `PROVISION <tid> <quota> <ro> <rw> <adm>`, `SUSPEND <tid>`, `RESUME <tid>`, `DELETE <tid>`, `RESIZE <tid> <quota>`, `ROTATE <tid> <ro> <rw> <adm>`, `CONFIGM8 <tid> <weight> <max_conns> <byte_burst>`
- **M13 High Availability:** `SETROLE <STANDALONE|PRIMARY|REPLICA|FENCED> <epoch> <token>`, `FENCE <higher_token>`, `PULLREPL <seq>`, `APPLYREPL <epoch> <token> <seq> <packed_record>`
- **M14 Distributed Sharding & Live Migration:** `SETPARTITIONS <tid> <n0> <n1> <n2> <n3>`, `MIGFREEZE <tid> <target_node>`, `EXPORTSLOT <tid> <global_idx>`, `IMPORTKEY <tid> <packed_kv>`, `MIGCOMPLETE <tid> <target_node>`
