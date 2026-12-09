# NakedKV Redis & Valkey Protocol Compatibility Matrix

Per Section 12 (*"Publish a Redis and Valkey compatibility matrix. Never claim full compatibility based only on SET and GET working"*), this document specifies the exact command-by-command, protocol-framing, and multi-tenant behavioral semantics implemented and verified in NakedKV `0.1.0`.

---

## 1. Wire Protocol Support

| Protocol Feature | Status | Behavioral Notes |
| :--- | :--- | :--- |
| **RESP2 Multibulk Arrays** (`*<N>\r\n$<L>\r\n...`) | **Supported & Proven** | Binary-safe keys (`1..64` bytes) and values (`0..256` bytes), fragment-aware streaming TCP assembly, pipelined frame consumption, proven free of bounds/integer overflow via `gnatprove`. |
| **Inline Console Commands** (`PING\r\n`, `SET k v\r\n`) | **Supported & Proven** | Supported on both Serial `COM1` and TCP `:6379`. |
| **RESP3** (`HELLO 3`, typed maps/attributes) | **Planned (Post-M9)** | Explicitly returns `-ERR unknown or unsupported command` today. |

---

## 2. Command Compatibility Matrix

| Command | Stage | Status | Multi-Tenant / Redis Parity Notes | Differential Oracle Tested? |
| :--- | :---: | :--- | :--- | :---: |
| `PING [message]` | M1 (Stage 1) | **Supported & Proven** | Returns `+PONG\r\n` or bulk `$<len>\r\n<message>\r\n`. | Yes (`redis-server` + `redis-cli`) |
| `AUTH <tenant_id> <secret>` | M1 / M7 | **Supported & Proven** | Multi-tenant 2-argument form binds immutable `(Tenant_ID, Epoch, Cred_Gen, Role)` to connection context. Enforces 5-attempt lockout. | Host Test + Bare-Metal TCP |
| `SET key value [EX s \| PX ms]` | M1 (Stage 1) | **Supported & Proven** | Proven against `Model_Lookup`; enforces tenant memory quota and optional tenant-local eviction (`-OOM` when full under `No_Eviction`). | Yes |
| `GET key` | M1 (Stage 1) | **Supported & Proven** | Binary-safe bulk reply or `$-1\r\n` if missing/expired; proven namespace-isolated. | Yes |
| `DEL key` | M1 (Stage 1) | **Supported & Proven** | Single-key atomic delete (`:1` or `:0`); immediately zeroizes freed key/value memory and releases tenant quota slot. | Yes |
| `EXISTS key` | M1 (Stage 1) | **Supported & Proven** | Single-key existence check (`:1` or `:0`), honoring lazy TTL expiration. | Yes |
| `INCR key` |Stage 2 | **Supported & Proven** | Signed 64-bit decimal increment; initializes missing/expired key to `0` before increment; rejects non-integers and 64-bit signed overflow without UB. | Yes |
| `DECR key` | Stage 2 | **Supported & Proven** | Signed 64-bit decimal decrement with overflow check. | Yes |
| `INCRBY key delta` | Stage 2 | **Supported & Proven** | Signed 64-bit addition (`-9223372036854775808 .. 9223372036854775807`). | Yes |
| `DECRBY key delta` | Stage 2 | **Supported & Proven** | Signed 64-bit subtraction, rejecting `delta = Integer_64'First` negation overflow. | Yes |
| `SETNX key value` | Stage 2 | **Supported & Proven** | Inserts iff key is absent or expired in authenticated tenant's namespace (`:1` or `:0`). | Yes |
| `GETDEL key` | Stage 2 | **Supported & Proven** | Atomically returns current value (or `$-1`) and deletes + zeroizes the slot. | Yes |
| `EXPIRE key seconds` | Stage 2 | **Supported & Proven** | Sets key deadline; `seconds <= 0` immediately deletes & zeroizes live key. | Host Suite |
| `PEXPIRE key ms` | Stage 2 | **Supported & Proven** | Millisecond-precision expiration deadline. | Host Suite |
| `TTL key` | Stage 2 | **Supported & Proven** | Returns `-2` (missing/expired), `-1` (no expiration), or rounded remaining seconds. | Yes |
| `PTTL key` | Stage 2 | **Supported & Proven** | Returns `-2` (missing/expired), `-1` (no expiration), or remaining milliseconds. | Yes |
| `PERSIST key` | Stage 2 | **Supported & Proven** | Clears expiration on live key (`:1`), returning `:0` if missing or already persistent. | Yes |
| `DBSIZE` | Stage 2 | **Supported & Proven** | **Strictly tenant-scoped:** counts live keys belonging ONLY to the authenticated tenant across all logical shards. | Yes |
| `FLUSHDB` | Stage 2 | **Supported & Proven** | **Strictly tenant-scoped & RBAC-gated:** requires `Role_Tenant_Admin`; purges and zeroizes ONLY the authenticated tenant's keys across all shards. | Yes |
| `KEYS`, `SCAN`, `FLUSHALL`, `CONFIG`, `DEBUG`, `SHUTDOWN` | Security Policy | **Explicitly Disabled** | Deterministically rejected with `-ERR command disabled by NakedKV multi-tenant security policy`. | Host Suite |
| `MGET`, `MSET`, Hashes, Lists, Sets, ZSets, `MULTI`/`EXEC`, Pub/Sub | Later Phases | **Not Yet Implemented** | Multi-key cross-shard atomicity must be specified in TLA+ prior to enabling `MGET`/`MSET`. | N/A |
