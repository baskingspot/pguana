# pguana WAL decoding scope

Status: M1 implemented 2026-12-31 (see "Implemented M1" at the end).
Prepared against the pguana checkout's public docs and internal design notes
(read-only), PostgreSQL 18.7 server headers in the dev shell, PostgreSQL
`REL_18_STABLE` source, and a header diff against `master` (19devel) as of
2026-12-31.

**Recommendation in one paragraph.** Build two small public modules:
`pguana.wal` (a live-cluster `XLogReader` primitive that yields typed,
borrowed record and block views) and `pguana.logical` (an output-plugin
wrapper that exports `_PG_output_plugin_init` from the extension manifest and
maps PostgreSQL's C callbacks to Zig callbacks with typed context, options,
relation, tuple, change, and message views). Keep the PostgreSQL C surface in
`pguana.c` as the escape hatch. Ship basic (non-streaming, non-two-phase)
plugins plus raw WAL reading and WAL description in the first milestone;
defer streaming/2PC callback groups, a native slot/consumer API, pgoutput
protocol helpers, offline WAL directory reading, and custom WAL resource
manager registration/writing.

---

## 1. User-facing use cases

| Use case | Who consumes it | PostgreSQL mechanism | pguana deliverable | Milestone |
| --- | --- | --- | --- | --- |
| Logical decoding output plugin | Extension author feeding `pg_logical_slot_get_changes`, `pg_recvlogical`, or a logical replication subscriber | `_PG_output_plugin_init`, `OutputPluginCallbacks`, `OutputPluginPrepareWrite`/`Write`, `LogicalDecodingContext` | `pguana.logical.outputPlugin(State, .{...})` declared in `pguana.extension`, typed callbacks and helpers | M1 (basic callbacks), M2 (streaming, 2PC) |
| Decode WAL into records | Extension functions, background workers, diagnostics code | `XLogReaderState`, `XLogReaderRoutine`, `XLogBeginRead`/`XLogFindNextRecord`/`XLogReadRecord`, `DecodedXLogRecord`, block refs/FPIs, `RmgrTable` | `pguana.wal.Reader`, `Record`, `BlockRef`, `Lsn`, `Xid` | M1 |
| SQL-callable change streams | SQL users who want rows of changes in a query | PostgreSQL's existing `pg_create_logical_replication_slot`, `pg_logical_slot_get_changes` / `peek_changes` / `get_binary_changes` over a plugin | No new runtime: a pguana plugin makes the built-in SQL functions work; docs/example show wrapping them in SQL. A native `Slot`/`Consumer` for Zig code is a later addition | M1 via plugin + SQL; native consumer M3 |
| Tooling / WAL inspection | SQL-callable WAL inspection (`pg_walinspect`-like), debugging, statistics | `XLogReader` + `rm_desc`/`rm_identify` + block refs and FPI restoration | `pguana.wal` primitives plus an example SQL table function | M1 primitives; example in M1/M2; standalone offline tool non-goal |
| Custom WAL resource managers | Extensions that define and write their own WAL records | `RegisterCustomRmgr` during `shared_preload_libraries`; `XLogInsert`; `RmgrData` descriptors | M1 reader must tolerate unknown/custom rmgr IDs safely. Registration/writing/replay/`rm_decode` are deferred | M3 / non-goal for first release |

Notes:

- **Output plugin** is the primary use case. It mirrors `contrib/test_decoding`
  and `pgoutput`: a shared library with `_PG_output_plugin_init` that formats
  changes for a slot consumer. It does not require a SQL extension to be
  installed, but pguana packaging installs it naturally as one.
- **Decoding WAL into records** is orthogonal to logical decoding. It reads
  the current cluster's WAL, needs no replication slot, and works with
  `wal_level = replica` (as `pg_walinspect` does). Logical decoding gives
  commit-ordered, transaction-reassembled changes; raw WAL gives records.
- **SQL-callable change streams** are already supplied by PostgreSQL once a
  plugin exists. A typical SQL wrapper is a thin `.sql` block over
  `pg_logical_slot_get_changes`. pguana should not duplicate that machinery in
  v1; a Zig-native slot/consumer API is only needed for background workers or
  custom writers.
- **Tooling** in pguana is in-backend SQL tooling (like `pg_walinspect`), not a
  standalone frontend binary. A `pg_waldump`-style offline reader needs a
  frontend build/link story pguana does not currently have.
- **Custom resource managers** are relevant mainly as a boundary: WAL readers
  must not assume a built-in rmgr table lookup always succeeds. Defining a
  custom rmgr requires preload-time registration, a globally allocated ID
  (128 is only the experimental ID), crash-recovery correctness, and WAL
  writing—all too large and risky for the first release.

---

## 2. What PostgreSQL actually requires

### 2.1 Library, entry points, loading, and server GUCs

- An output plugin is a shared library whose base name is the plugin name.
  PostgreSQL loads it with `load_external_function(plugin, "_PG_output_plugin_init", false, NULL)`
  and calls `_PG_output_plugin_init(OutputPluginCallbacks *cb)`. It checks
  `Pg_magic_func` like any loadable module. No SQL function or `.control`
  file is required for plugin lookup, but the library must be found through
  `dynamic_library_path` or `$libdir`. pguana already exports `Pg_magic_func`;
  the manifest must export `_PG_output_plugin_init`.
- `LoadOutputPlugin` requires non-null `begin_cb`, `change_cb`, and `commit_cb`.
  All other callbacks are optional; null fields tell PostgreSQL the feature is
  unavailable. If any streaming callback is set, the full required streaming
  group is expected (`stream_start`, `stream_stop`, `stream_abort`,
  `stream_commit`, `stream_change`; message/truncate optional). If any 2PC
  callback is set, the required group (`begin_prepare`, `prepare`,
  `commit_prepared`, `rollback_prepared`) is expected; `stream_prepare` is
  required when streaming and 2PC are both enabled. PostgreSQL computes
  `ctx->streaming` and `ctx->twophase` from non-null callbacks and validates
  missing pieces later in the wrappers.
- `output_plugin_libraries` is new in PG18: a `PGC_SUSET`, `SIGHUP` list GUC
  whose default is `'pgoutput, test_decoding'`. The plugin name stored in the
  slot must exactly match an entry. **All users, including superusers, are
  restricted**; without adding the extension to the list, slot creation and
  decoding fail with `library "..." may not be used as an output plugin`.
  An empty list allows no plugins. Tests and docs must configure this GUC.
- Logical decoding requirements (`CheckLogicalDecodingRequirements`):
  `wal_level >= logical` (default is `replica`, so `wal_level = logical` must
  be set in `postgresql.conf` before starting the cluster), a database
  connection, and a primary that is not in recovery (standby decoding would
  require `wal_level >= logical` on the primary). Slot requirements
  (`CheckSlotRequirements`): `max_replication_slots > 0` (default 10) and
  `wal_level >= replica`; `max_wal_senders > 0` (default 10) is additionally
  needed for the walsender/`pg_recvlogical` path.
- `CheckSlotPermissions` requires the current role to have the `REPLICATION`
  attribute for `pg_create_logical_replication_slot` and all logical decoding
  SQL functions. `pg_create_logical_replication_slot` also rejects creation in
  a transaction that has already performed writes.
- Slot creation (`CREATE_REPLICATION_SLOT ... LOGICAL` or
  `pg_create_logical_replication_slot`) calls `CreateInitDecodingContext` with
  `NIL` options and then `DecodingContextFindStartpoint`; it calls
  `startup_cb(..., is_init = true)` and, later, `shutdown_cb` when the init
  context is freed. Writer callbacks are NULL in the SQL path. **Therefore
  startup with `is_init = true` must tolerate empty options and must not
  write output.** Options arrive only on non-init startup (SQL slot functions
  or `START_REPLICATION`). Defaults are required for any option validated in
  startup.
- When the library is first loaded, PostgreSQL also calls `_PG_init` if
  present. A pguana extension that uses `_PG_init` for preload-only features
  (e.g. `bgworker.requirePreload`) must not fail when loaded on demand as an
  output plugin in a normal backend.

### 2.2 Callback contract and transaction model

| Callback | Required | Summary / pguana notes |
| --- | --- | --- |
| `startup_cb(ctx, options, is_init)` | optional in PG; pguana can require | Called at slot creation (`is_init=true`, no options) and at each decode start (`is_init=false`, plugin options). Sets `ctx->output_plugin_private` and `OutputPluginOptions`. No writes allowed. |
| `begin_cb(ctx, txn)` | yes | Start of every successful committed transaction (even empty ones). |
| `change_cb(ctx, txn, relation, change)` | yes | One row modification (INSERT/UPDATE/DELETE); internal reorder-buffer changes never reach plugins. |
| `truncate_cb(ctx, txn, nrelations, relations[], change)` | no | TRUNCATE; if null, truncates are silently ignored. Receives an array of relations (FK-linked truncates must be handled together). |
| `commit_cb(ctx, txn, commit_lsn)` | yes | End of committed transaction; all its changes occurred between begin and commit. |
| `message_cb(ctx, txn, lsn, transactional, prefix, size, payload)` | no | `pg_logical_emit_message`; `txn` can be NULL for non-transactional messages when no xid is assigned. Payload is length-delimited and may contain NULs. PG19 adds an `xid` argument. |
| `filter_by_origin_cb(ctx, origin_id)` | no | Return `true` to skip changes from that origin, `false` to decode. pguana should name this explicitly (e.g. `skip_origin`) to avoid the inverted-boolean footgun. |
| `shutdown_cb(ctx)` | no | Normal end of decoding ("slot no longer active"), not called on errors. |
| 2PC (`filter_prepare`, `begin_prepare`, `prepare`, `commit_prepared`, `rollback_prepared`) | group | Enables decoding at `PREPARE TRANSACTION`; `filter_prepare` true skips prepare-time decoding. Only active when slot has `two_phase` enabled. Deferred to M2. |
| Streaming (`stream_start/stop/abort/commit/change` + optional message/truncate, plus `stream_prepare` with 2PC) | group | Chunks of in-progress transactions (spilled/streamed); repeated per transaction; deferred to M2. |

Additional semantics:

- Concurrent transactions are decoded in commit order. Only committed
  transactions appear; rolled-back ones never do. Savepoints/subtransactions
  are folded into the top-level transaction in execution order.
- Empty committed transactions still invoke begin/commit; plugins that skip
  them must track per-transaction state.
- `filter_by_origin` and `truncate_cb`/`message_cb` are optional; all other
  required callbacks must be present.
- The SQL interface (`pg_logical_slot_get_changes`) reaches changes only up to
  WAL flushed to disk; commits with `synchronous_commit=off` may not be visible
  immediately.

### 2.3 Producing output

- Output is produced only from `begin_cb`, `change_cb`, `truncate_cb`,
  `commit_cb`, `message_cb`, and streaming callbacks. The wrappers set
  `ctx->accept_writes`; startup, shutdown, origin filter, and progress updates
  set it false. Calling `OutputPluginPrepareWrite` outside a writable callback
  raises an error.
- For every output chunk, call `OutputPluginPrepareWrite(ctx, last_write)`
  before writing to `ctx->out` (a `StringInfo`) and `OutputPluginWrite(ctx,
  last_write)` after. `prepare_write` resets `ctx->out`. A callback may issue
  multiple prepare/write pairs (e.g. test_decoding's lazy BEGIN combined with
  the first change); set `last_write = false` for non-final writes and `true`
  for the final write.
- The SQL writer puts one row per `OutputPluginWrite` into a tuplestore:
  `(lsn, xid, data)`. `pg_logical_slot_get_changes`/`peek_changes` return
  `data text`; `pg_logical_slot_get_binary_changes`/`peek_binary_changes`
  return `data bytea`. The walsender writer sends CopyData frames with
  timestamp/LSN headers and does not enforce `output_type`.
- `OutputPluginOptions.output_type`: zero-initialized default is
  `OUTPUT_PLUGIN_BINARY_OUTPUT`; a plugin that emits text in the server
  encoding must set `OUTPUT_PLUGIN_TEXTUAL_OUTPUT`. SQL text functions reject
  a binary plugin with `logical decoding output plugin "..." produces binary
  output, but function "..." expects textual data`. Assertion-enabled builds
  verify textual output is valid in the database encoding. `receive_rewrites`
  opts into callbacks for heap rewrites during DDL; default false.
- `ctx->out` is a `StringInfo` allocated in the decoding context; use
  `appendBinaryStringInfo`/`appendStringInfoChar` or equivalent Zig helpers,
  not C string formatting, so embedded NULs work in binary output and
  allocation stays in the right memory context. `pg_logical_slot_get_changes`
  enforces the `MaxAllocSize` SQL datum limit per write.

### 2.4 Memory contexts and lifetimes

- `StartupDecodingContext` creates `ctx->context` (an `AllocSet` under the
  caller's current context) and switches to it for `startup_cb`. Plugin state
  that must live for the decoding context belongs in `ctx->context` or a
  child context.
- During begin/change/commit callbacks, the reorder buffer runs inside an
  internal subtransaction (SQL interface) or top-level transaction (walsender),
  so `CurrentMemoryContext` is a transaction/subtransaction context, not
  `ctx->context`. Temporary per-change allocations should go into a plugin
  child context that is reset per change (test_decoding resets a
  `data->context` after each change); otherwise long transactions accumulate
  memory until commit.
- `Relation` (relcache entry), `ReorderBufferChange`, `HeapTuple` data, and
  message payload buffers are borrowed for the duration of the callback only.
  Do not retain them or their pointers. Copy OIDs, names, and payloads you
  need later.
- `Transaction` state (`ReorderBufferTXN`) lives from begin to commit (and
  across streaming/2PC calls in later milestones); `txn->output_plugin_private`
  is the plugin's per-transaction slot. For prepared transactions, memory that
  must survive across prepare and commit-prepared callbacks must be in
  `ctx->context`, not the transaction context.
- `ctx->out` and its buffer are owned by PostgreSQL; the buffer is reset on
  each prepare. Data passed to `OutputPluginWrite` is copied/sent by the
  writer; do not keep slices into `ctx->out` after the next prepare.
- `FreeDecodingContext` calls `shutdown_cb`, frees reorder/snapshot/reader
  structures, and deletes `ctx->context` on the normal path. On an error the
  SQL interface rethrows; transaction abort resets the per-query context, so
  memory in `ctx->context` is eventually reclaimed, but `shutdown_cb` is not
  called. Cleanup for process-global caches must use a memory-context reset
  callback (as pgoutput does for its relation sync cache) or avoid globals.

### 2.5 Error handling and longjmp

- Each callback wrapper installs an `ErrorContextCallback` naming the slot,
  plugin, callback, and LSN, and sets output state. Errors from callbacks
  propagate via `ereport(ERROR)`. The SQL interface wraps decoding in
  `PG_TRY`/`PG_CATCH` and rethrows after clearing caches; walsender reports
  the error to the client. A plugin must not swallow PostgreSQL errors.
- Any direct `pguana.c` call may longjmp over Zig frames. As elsewhere in
  pguana, idiomatic wrappers must use `pguana.guard.call` around fallible C
  calls so `ereport` returns `error.PgError`, Zig `defer`s run, and the error
  reaches the callback boundary, where the wrapper calls `err.rethrow`.
  Catch-and-continue requires a subtransaction; it is not a safe way to handle
  ordinary decoding errors.
- Callback trampolines must restore anything PostgreSQL expects (notably
  `CurrentMemoryContext` if they switched it) **before** calling
  `pguana_raise_slot`/`err.rethrow`, because that longjmps out of Zig and
  skips trampoline defers. Structure wrapper cleanup explicitly rather than
  with defers that run after rethrow.
- `shutdown_cb` runs on the normal cleanup path; it should be simple and
  non-allocating. A startup error aborts slot creation/decoding.
- `pguana.err` already carries SQLSTATE/message/detail/hint through a 512-byte
  slot; wrappers should keep error messages short. Option validation errors
  should use `invalid_parameter_value`; corrupted WAL/FPI errors can use
  `data_corrupted` or `internal_error` with details.

### 2.6 Options, GUCs, and privileges

- Plugin options arrive as `ctx->output_plugin_options`, a `List *` of
  `DefElem` constructed from:
  - SQL `pg_logical_slot_get_changes(slot, upto_lsn, upto_nchanges, 'opt', 'value', ...)`
    (alternating text names/values),
  - `START_REPLICATION SLOT ... LOGICAL ... (opt 'value', ...)` / `pg_recvlogical -o name=value`.
  Values are strings; an option may have no value (`elem->arg == NULL` in
  replication protocol; test_decoding treats that as true for boolean flags).
  The SQL helper rejects odd-length arrays and NULLs. `is_init=true` startup
  receives `NIL` (see 2.1). pguana needs a shim helper to read `DefElem`
  names/values safely without translating `lfirst`/`strVal` macros.
- Server GUCs that matter to tests and users:
  - `wal_level = logical` (postmaster; default `replica`)
  - `max_replication_slots` (default 10), `max_wal_senders` (default 10)
  - `output_plugin_libraries` (PG18+, SIGHUP, default `pgoutput, test_decoding`)
  - `logical_decoding_work_mem` (default 64MB; spill/stream threshold)
  - `max_slot_wal_keep_size` (default -1 = unlimited WAL retention by slots)
  - `wal_sender_timeout` (default 60s; relevant to `pg_recvlogical`)
  - `debug_logical_replication_streaming` (debugging streaming; later)
- Plugin-specific GUCs are defined by the extension itself (`DefineCustom*Variable`
  in `_PG_init`); pguana has no GUC wrapper yet, so that stays `pguana.c` for
  now. Slot options are the portable per-stream configuration mechanism.
- Security: output plugins run inside a backend with server privileges and
  receive arbitrary WAL data. Do not use SECURITY DEFINER wrappers around WAL
  inspection or change streams without restricting EXECUTE. `pg_walinspect`'s
  SQL script revokes EXECUTE from PUBLIC and grants it to
  `pg_read_server_files`; pguana examples should use ordinary `.sql` blocks
  for grants/revokes. `REPLICATION` privilege already gates slot functions.
  pguana must not add any path that bypasses `output_plugin_libraries` or slot
  permission checks.

### 2.7 Low-level WAL reading interfaces

- `XLogReaderState` is allocated by `XLogReaderAllocate(wal_segment_size,
  waldir, XLogReaderRoutine *, private_data)` in the current memory context;
  free with `XLogReaderFree`. `wal_segment_size` must come from the server
  GUC (`c.wal_segment_size`), not be hardcoded. `XLogReaderRoutine` carries
  `page_read`, `segment_open`, and `segment_close`. The routine is copied into
  the reader; `private_data` is a persistent pointer and must outlive the
  reader.
- In a backend, the simplest live reader uses:
  - `read_local_xlog_page_no_wait` (returns available WAL only; sets
    `ReadLocalXLogPageNoWaitPrivate.end_of_wal` at the end), or
  - `read_local_xlog_page` (waits for future WAL in a sleep/interrupt loop),
  with `wal_segment_open`/`wal_segment_close` and `wal_segment_size`. The
  `private_data` for no-wait **must** point to a
  `ReadLocalXLogPageNoWaitPrivate`; it is how the caller distinguishes
  end-of-WAL from a read error when `XLogReadRecord` returns NULL.
- Position with `XLogBeginRead` (exact record boundary) or
  `XLogFindNextRecord` (find first valid record at/after an arbitrary LSN and
  rewind to it). `XLogFindNextRecord` returns invalid on failure. Then call
  `XLogReadRecord(state, &errormsg)` until NULL; a non-NULL record is stored in
  `state->record` (`DecodedXLogRecord`). PG18 also has
  `XLogNextRecord`/`XLogReadAhead`/`XLogReleasePreviousRecord` for queued
  reading; the simple `XLogReadRecord` loop is enough for M1.
- Records expose `lsn`, `next_lsn`, `header` (`xl_tot_len`, `xl_prev`, `xl_xid`,
  `xl_info`, `xl_rmid`), `record_origin`, `toplevel_xid`, `main_data`/len, and
  `blocks[]` (`DecodedBkpBlock`: locator, fork, blockno, flags, FPI metadata,
  block data). Access via `XLogRecGet*` macros/functions; these are macros in
  the header and version-sensitive struct fields (e.g. PG19 removes
  `data_bufsz`), so a small set of shim accessors is safer than direct field
  poking. Full-page images are compressed/holey: expose metadata and a
  `RestoreBlockImage(record, block_id, page)` wrapper, not raw bytes as a page.
- `RmgrTable[]` is indexed by `RmgrId`; PG18 has `RmgrData` with `rm_name`,
  `rm_redo`, `rm_desc`, `rm_identify`, `rm_startup`, `rm_cleanup`, `rm_mask`,
  `rm_decode`. `GetRmgr` is static inline and raises `RmgrNotFound` for an
  unknown ID; a reader inspecting WAL must check `rm_name != NULL` and handle
  unknown/custom rmgr IDs without raising. `pg_walinspect` calls
  `desc.rm_identify`/`desc.rm_desc` for descriptions and uses a per-record
  temporary child memory context that is reset each iteration.
- A raw reader does **not** reserve WAL. Checkpoints can recycle segments
  while it reads; `wal_segment_open` raises if a segment is gone. The reader
  is for live inspection, not durable replication; durable consumption uses a
  replication slot.
- `pg_waldump` is the frontend pattern: custom `page_read` using `WALRead` and
  its own segment open/close for an arbitrary `wal` directory, `XLogFindNextRecord`,
  then the same `XLogReadRecord` loop. `pg_walinspect` is the in-backend SQL
  pattern: `read_local_xlog_page_no_wait` + `wal_segment_open`/`close`,
  `GetFlushRecPtr`/`GetXLogReplayRecPtr` bounds, `InitMaterializedSRF`, temp
  context per tuple, `CHECK_FOR_INTERRUPTS`, and `XLogReaderFree`. Both are
  models for pguana's `pguana.wal`.
- Custom WAL resource manager registration:
  `RegisterCustomRmgr(id, &data)` only works while
  `process_shared_preload_libraries_in_progress` is true; IDs must be in
  128..255 (128 is only the experimental ID); names must be unique; the
  descriptor supplies redo/desc/identify/etc. Writing custom WAL needs
  `XLogInsert` setup and is outside the first release.

### 2.8 Testing surfaces and cluster configuration

- SQL-level testing of a plugin for committed changes:
  - `SELECT pg_create_logical_replication_slot('slot', 'plugin');`
  - run DML/TRUNCATE and `SELECT pg_logical_emit_message(true, 'prefix', 'payload');`
  - `SELECT lsn, xid, data FROM pg_logical_slot_get_changes('slot', NULL, NULL, 'opt', 'val');`
  - `pg_logical_slot_peek_changes` for non-consuming assertions,
  - `pg_logical_slot_get_binary_changes`/`peek_binary_changes` for bytea,
  - `SELECT pg_drop_replication_slot('slot');`
- `pg_recvlogical` (present in the PG18 dev shell, `pg_config --bindir`)
  exercises the walsender/streaming protocol:
  `pg_recvlogical -h <socket> -p <port> -d <db> -U postgres --slot=s --create-slot -P plugin`,
  then `pg_recvlogical ... --start -f - -E <lsn>` around DML. It needs
  `wal_level=logical`, `max_wal_senders > 0`, `output_plugin_libraries`
  containing the plugin, and a REPLICATION-capable role; initdb `-A trust`
  ephemeral clusters satisfy auth over the Unix socket.
- Ephemeral cluster config needed for logical decoding tests:
  `wal_level = logical`, `output_plugin_libraries = '<extension-name>'` (plus
  `test_decoding` if a test compares with it), optionally
  `logical_decoding_work_mem`. No `shared_preload_libraries` is required for
  output plugins (unless the same extension registers hooks/bgworkers).
  `pguana.tests` already writes `.postgresql_conf` to `pguana_test.conf` and
  passes it to the cluster before start, so in-backend tests can run with a
  logical cluster without new cluster machinery.
- **In-backend case limitation:** `pguana test` runs each case as
  `BEGIN; SELECT pguana_test.tN(); ROLLBACK;` in its own connection. A test
  case cannot commit the DML it performs, so logical decoding cannot see
  changes made inside the case. Workable patterns:
  - Use `.setup` (runs once in an autocommit statement) to create a slot
    **before** doing DML, then commit DML; cases use `peek`/`get` on that
    slot and assert output. Slot creation before writes avoids the
    "transaction that has performed writes" restriction.
  - Better for full end-to-end output diffs: use regression SQL, where each
    statement is autocommitted.
- **Regress runner gap:** `pguana regress` currently starts its ephemeral
  cluster with `extra_conf = ""` and does not read `pguana_test.conf` or any
  extension config. Logical decoding regression tests need `wal_level=logical`
  and `output_plugin_libraries` at cluster start. The runner should read an
  extension-provided file (e.g. `tests/regress/postgresql.conf`) and pass it
  before start. In-backend tests have no such gap.
- Regression expectations: LSNs and xids vary between fresh clusters. Project
  stable columns (`SELECT data ... ORDER BY ...`), or compare normalized
  values; avoid printing `pg_create_logical_replication_slot`'s LSN.
- CI feasibility: yes for PG18 ephemeral clusters. `just example` and `just
  regress` already iterate all `examples/*/`, so new examples are picked up
  automatically. Each example's `.so` is on `dynamic_library_path` (normal
  build `zig-out/lib`, test build `zig-out/test/lib`), and the control file is
  found through `extension_control_path`. Only the regress config gap and
  expected-output stability need work. Automated `pg_recvlogical` coverage is
  best added after M1 (CLI integration/background process is not part of the
  current test runner); M1 can document the manual command.

---

## 3. Primitive-first layering

pguana's contract: expose the lowest useful primitive first; conveniences
compose over it; no privileged or hidden paths; `pguana.c` is the escape
hatch, not the product. All WAL/logical features must be ordinary extension
code over public PostgreSQL server APIs, with permissions and GUCs enforced by
PostgreSQL. Examples and tests must not call `pguana.c`; when a repeated raw-C
pattern appears, add a wrapper.

| Layer | Module / surface | Contents | Milestone |
| --- | --- | --- | --- |
| 0. Raw C | `pguana.c` | Translated WAL/logical headers (`xlogreader.h`, `xlogrecord.h`, `xlog.h`, `xlog_internal.h`, `xlogutils.h`, `rmgr.h`, `logical.h`, `output_plugin.h`, `reorderbuffer.h`, `slot.h`, `commands/defrem.h`, `utils/rel.h`, `utils/pg_lsn.h`, etc.). Escape hatch; unsafe for longjmp. | M1 |
| 1. Primitives | `pguana.wal`, `pguana.logical` core | `wal.Reader`/`Record`/`BlockRef` (bytes, headers, block data, FPI restore, rmgr describe/identify); output plugin bridge exporting `_PG_output_plugin_init`; raw callback dispatch; output writer (`prepareWrite`/`append`/`write`); `Lsn`/`Xid` SQL value types. | M1 |
| 2. Conveniences | `pguana.logical` higher level | Typed state + lifecycle, options iterator/parsers, `Relation` metadata, `Tuple` typed column access (reusing `types.decodeDatum`), `Change`/`Message`/`Truncate` views, `emit`/`emitFmt`, compile-time callback validation, WAL record description helper. | M1 |
| 3. Higher-level consumers | later modules | `pguana.logical.Slot`/`Consumer` for background-worker or Zig-driven decoding; streaming/2PC callback groups; `logicalproto` pgoutput helpers; offline WAL directory reader; custom rmgr registration/writing. | M2/M3 |

### What lives in Zig vs. the C shim

- **Zig**: manifest integration and validation; exporting
  `_PG_output_plugin_init`; callback trampolines; state allocation/lookup;
  typed `Context`/`Transaction`/`Relation`/`Tuple`/`Change`/`Message` views;
  options getters/parsers; output writer over `StringInfo` using
  `appendBinaryStringInfo`/`appendStringInfoChar`; `guard.call` around
  fallible C calls; WAL `Reader` lifecycle and record view assembly; version
  gates via `if (comptime pguana.pg_version >= 190000)`.
- **C shim** (macros, static inlines, varargs, setjmp, and ABI isolation):
  - `XLogRec*` accessors that are macros or version-sensitive fields
    (`XLogRecGetInfo/Xid/Rmid/Data`, block refs, block data, FPI restore
    wrapper, record header access). This isolates PG19 field removals like
    `DecodedBkpBlock.data_bufsz` and `ReorderBufferTXN.xact_time`.
  - `XLogFindNextRecord` wrapper with a stable signature (PG19 adds an
    `errormsg` out-param), and reader allocation/begin/read helpers if needed.
  - Safe rmgr lookup (`RmgrTable[rmid].rm_name != NULL` check, no
    `RmgrNotFound` raise), `rm_identify`/`rm_desc` invocation.
  - `DefElem`/`List` option extraction (`strVal`/`IsA`/list traversal macros),
    since `lfirst`, `strVal`, etc. do not translate.
  - `LSNGetDatum`/`DatumGetLSN` and `TransactionIdGetDatum` wrappers for the
    new SQL value types.
  - Existing `pguana_try`/guard, error slot, and `CHECK_FOR_INTERRUPTS`-style
    helper if plugin callbacks need a public interrupt check.
- **No C shim needed**: `OutputPluginPrepareWrite`/`OutputPluginWrite`,
  `appendBinaryStringInfo`, `resetStringInfo`, `read_local_xlog_page*`,
  `wal_segment_open`/`close`, `XLogReaderAllocate`/`Free`,
  `RestoreBlockImage`, `get_namespace_name`, `MemoryContextRegisterResetCallback`
  are real exported functions/fields translated into `pguana.c`.

---

## 4. Proposed Zig API surface

Names below are a concrete proposal; exact spellings can change in review.
Raw escape-hatch access is always available through `.raw` fields and
`pguana.c`.

### 4.1 Shared value types

```zig
// pguana (root exports)
pub const Lsn = struct {
    value: u64,
    pub const pguana_sql_name = "pg_lsn";
    pub fn from(value: u64) Lsn;
    pub fn format(self: Lsn, buf: []u8) []const u8; // "X/Y"
    pub fn parse(text: []const u8) err.Error!Lsn;
};

pub const Xid = struct {
    value: u32,
    pub const pguana_sql_name = "xid";
};
```

These need encode/decode/oid support in `types.zig` (and shim datum helpers)
so SQL inspection functions can return `pg_lsn`/`xid` columns. If scope must
shrink, `Lsn` is required for M1; `Xid` can be deferred with `data`-only
regression checks, but adding both is small and makes examples idiomatic.

### 4.2 `pguana.wal`

```zig
pub const wal = struct {
    pub const page_size = c.BLCKSZ; // 8192, from translated headers

    pub const Fork = enum(u8) { main = 0, fsm = 1, vm = 2, init = 3 };

    pub const RelFileLocator = struct {
        spc_oid: pguana.Oid,
        db_oid: pguana.Oid,
        rel_number: u32, // RelFileNumber (not an OID)
    };

    pub const Reader = struct {
        pub const Mode = enum { available, wait };
        pub const Options = struct {
            start_lsn: pguana.Lsn,
            mode: Mode = .available,
        };

        pub fn init(options: Options) err.Error!Reader;
        pub fn deinit(self: *Reader) void;

        // XLogFindNextRecord: position at first valid record >= lsn; returns it.
        pub fn seek(self: *Reader, lsn: pguana.Lsn) err.Error!pguana.Lsn;
        // Returns null at end of available WAL (Mode.available) or on a
        // clean end; read/parse errors return error.PgError or a data error.
        pub fn next(self: *Reader) err.Error!?Record;

        pub fn currentLsn(self: *const Reader) pguana.Lsn;
        pub fn raw(self: *Reader) *c.XLogReaderState;
    };

    pub fn currentLsn() pguana.Lsn; // flush ptr, or replay ptr on standby

    pub const Record = struct {
        // Borrowed from the reader until the next next()/seek()/deinit().
        lsn: pguana.Lsn,
        end_lsn: pguana.Lsn,
        prev_lsn: pguana.Lsn,
        total_len: u32,
        xid: pguana.Xid,
        rmid: u8,
        info: u8,
        origin_id: u32,
        top_level_xid: pguana.Xid,
        main_data: []const u8,

        pub fn maxBlockId(self: Record) ?u8;
        pub fn block(self: Record, id: u8) ?BlockRef;
        pub fn blocks(self: Record) BlockIter; // yields in-use refs only

        pub fn restoreImage(
            self: Record,
            block_id: u8,
            out: *[page_size]u8,
        ) err.Error!void;

        pub fn rmgrName(self: Record) ?[]const u8; // null for unknown rmgr
        pub fn recordType(self: Record) ?[]const u8; // rm_identify or null
        pub fn description(
            self: Record,
            allocator: std.mem.Allocator,
        ) err.Error![]const u8; // rm_desc; temp context, copied result
    };

    pub const BlockRef = struct {
        id: u8,
        locator: RelFileLocator,
        fork: Fork,
        blockno: u32,
        flags: u8,
        has_image: bool,
        apply_image: bool,
        has_data: bool,
        image: ?Image,
        data: ?[]const u8, // block payload, borrowed
    };

    pub const Image = struct {
        len: u16,
        hole_offset: u16,
        hole_length: u16,
        bimg_info: u8,
        pub fn hasHole(self: Image) bool;
        pub fn compression(self: Image) enum { none, pglz, lz4, zstd };
    };
};
```

Behavior notes:

- `Reader.init` validates `start_lsn` (at minimum `>= XLOG_BLCKSZ`; pg_walinspect
  rejects below the first page) and rejects `InvalidXLogRecPtr`/unreadable
  starts with `invalid_parameter_value` or the captured `PgError`.
  `available` mode uses `read_local_xlog_page_no_wait` and a heap/context-
  allocated `ReadLocalXLogPageNoWaitPrivate`; `wait` mode uses
  `read_local_xlog_page` (for background workers later; M1 can ship
  `available` only if scope needs trimming, but exposing both is cheap).
- `Reader` owns a memory context (child of the caller's current context) and
  allocates the reader state, private data, and routine storage there;
  `deinit` calls `XLogReaderFree` and deletes the context. Record/block views
  are invalid after `next()`/`seek()`/`deinit()`.
- `next` wraps `XLogReadRecord` with `guard.call`; on NULL it checks the
  no-wait private `end_of_wal` flag and returns `null` or raises an error with
  PostgreSQL's `errmsg`/`errormsg`. A corrupted record error leaves the reader
  unusable; document that callers should stop.
- `blocks()`/`block()` use shim accessors for `XLogRecHasBlockRef`,
  `XLogRecMaxBlockId`, and block tag/data functions, so PG19 field changes do
  not leak.
- `restoreImage` uses `RestoreBlockImage`; `false` becomes a Zig error built
  from the reader's `errormsg_buf` (or `error.PgError` if the call raises).
- `rmgrName`/`recordType` return null for unknown/custom rmgr IDs or a null
  `rm_identify`; `description` tolerates a null `rm_desc` (empty string) and
  allocates via a temporary child context so `rm_desc` scratch allocations do
  not leak into the caller's context.
- SQL inspection example (`.sql` block / `pguana.Table` function):
  `wal_records(start_lsn pg_lsn, end_lsn pg_lsn)` loops `Reader.next`,
  skips records past `end_lsn`, materializes rows into a `Table(Row)` with
  `lsn`, `end_lsn`, `xid`, `rmgr`, `record_type`, `description`, `block
  count`, etc. Unlike `pg_walinspect`, `description` is optional per record.

### 4.3 `pguana.logical` output plugin

Manifest integration:

```zig
pub const extension = pguana.extension(.{
    .output_plugin = pguana.logical.outputPlugin(MyState, .{
        .startup = onStartup,
        .begin = onBegin,
        .change = onChange,
        .truncate = onTruncate, // optional
        .commit = onCommit,
        .message = onMessage, // optional
        .skip_origin = onSkipOrigin, // optional; true skips
        .shutdown = onShutdown, // optional
    }),
    .functions = .{ /* optional SQL functions */ },
    .sql = .{ /* optional grants/wrappers */ },
});
```

`pguana.extension` validates that `.output_plugin` is the single declaration
type from `logical.outputPlugin`, rejects duplicate/conflicting
`_PG_output_plugin_init` exports, calls its `exportSymbols()` to export
`_PG_output_plugin_init`, and emits no generated SQL for the plugin itself.
Plugins are named by the shared library base name (normally the extension
name), so docs state slot/`pg_recvlogical` `-P` plugin name = extension name.
`_PG_init` may coexist but must not assume preload (see 2.1).

Callback configuration type (M1):

```zig
pub const logical = struct {
    pub const OutputType = enum { binary, textual };

    pub const OutputOptions = struct {
        output_type: OutputType = .binary,
        receive_rewrites: bool = false,
    };

    // config fields in outputPlugin(State, config);
    // callback error unions are optional: T or E!T, void or E!void.
    // .startup(ctx, opts, is_init) -> State (or E!State)     required
    // .begin(state, ctx, txn) -> void                        required
    // .change(state, ctx, txn, relation, change) -> void     required
    // .commit(state, ctx, txn, commit_lsn) -> void           required
    // .truncate(state, ctx, txn, relations, info) -> void    optional
    // .message(state, ctx, message) -> void                  optional
    // .skip_origin(state, ctx, origin_id: u32) -> bool       optional
    // .shutdown(state, ctx) -> void                          optional
};
```

Compile-time validation: required callbacks present; arity/types match;
unknown config fields are compile errors; M1 rejects streaming/2PC fields with
a clear "not supported yet" error (M2 adds them). Startup's returned `State`
is allocated in `ctx->context` by the wrapper and stored in
`ctx->output_plugin_private`; callbacks get a stable `*State`. `startup` is
always called, including `is_init = true` with empty options.

Core types (rough signatures):

```zig
pub const Context = struct {
    raw: *c.LogicalDecodingContext,

    pub fn options(self: *Context) Options; // ctx->output_plugin_options
    pub fn slotName(self: *Context) []const u8;
    pub fn memoryContext(self: *Context) pguana.MemoryContext; // ctx->context
    pub fn allocator(self: *Context) std.mem.Allocator; // pinned to ctx->context

    // Only valid inside writable callbacks (begin/change/truncate/commit/message).
    pub fn prepareWrite(self: *Context, last_write: bool) err.Error!void;
    pub fn append(self: *Context, bytes: []const u8) err.Error!void;
    pub fn appendByte(self: *Context, byte: u8) err.Error!void;
    pub fn appendFmt(
        self: *Context,
        comptime fmt: []const u8,
        args: anytype,
    ) err.Error!void;
    pub fn write(self: *Context, last_write: bool) err.Error!void;

    // Convenience for the common single-write callback.
    pub fn emit(self: *Context, bytes: []const u8) err.Error!void;
    pub fn emitFmt(
        self: *Context,
        comptime fmt: []const u8,
        args: anytype,
    ) err.Error!void;
};

pub const Option = struct {
    name: []const u8,
    value: ?[]const u8, // null for a flag with no value
};

pub const Options = struct {
    pub fn len(self: Options) usize;
    pub fn get(self: Options, name: []const u8) err.Error!?Option;
    pub fn getString(self: Options, name: []const u8) err.Error!?[]const u8;
    pub fn getBool(
        self: Options,
        name: []const u8,
        default: bool,
    ) err.Error!bool;
    pub fn getInt(self: Options, name: []const u8, default: i64) err.Error!i64;
    pub fn iterator(self: Options) Iterator;
    pub fn rejectUnknown(self: Options, allowed: []const []const u8) err.Error!void;
};

pub const Transaction = struct {
    raw: *c.ReorderBufferTXN,

    pub fn xid(self: Transaction) pguana.Xid;
    pub fn topLevelXid(self: Transaction) pguana.Xid;
    pub fn gid(self: Transaction) ?[]const u8;
    pub fn firstLsn(self: Transaction) pguana.Lsn;
    pub fn finalLsn(self: Transaction) pguana.Lsn;
    pub fn endLsn(self: Transaction) pguana.Lsn;
    pub fn originId(self: Transaction) u32;
    pub fn originLsn(self: Transaction) pguana.Lsn;
    pub fn xactTime(self: Transaction) pguana.TimestampTz; // meaning per callback
    pub fn private(self: Transaction) ?*anyopaque;
    pub fn setPrivate(self: Transaction, ptr: ?*anyopaque) void;
};

pub const Relation = struct {
    raw: c.Relation,

    pub fn oid(self: Relation) pguana.Oid;
    pub fn relNumber(self: Relation) u32;
    pub fn name(self: Relation) []const u8;
    pub fn namespaceOid(self: Relation) pguana.Oid;
    pub fn schemaName(self: Relation) err.Error![]const u8; // allocates in current context
    pub fn columnCount(self: Relation) usize;
    pub fn columnName(self: Relation, col: usize) ?[]const u8; // null for dropped
    pub fn columnType(self: Relation, col: usize) err.Error!pguana.Oid;
    pub fn isRewrite(self: Relation) bool;
};

pub const Tuple = struct {
    raw: c.HeapTuple,
    desc: c.TupleDesc,

    pub const Field = struct {
        datum: c.Datum,
        is_null: bool,
        unchanged_toast: bool,
    };

    pub fn datum(self: Tuple, col: usize) err.Error!Field;
    pub fn get(self: Tuple, comptime T: type, col: usize) err.Error!T;
    pub fn getByName(
        self: Tuple,
        comptime T: type,
        name: []const u8,
    ) err.Error!T;
    pub fn columnCount(self: Tuple) usize;
    pub fn columnName(self: Tuple, col: usize) ?[]const u8;
    pub fn columnText(self: Tuple, col: usize) err.Error!?[]const u8;
    pub fn isUnchangedToast(self: Tuple, col: usize) err.Error!bool;
};

pub const ChangeKind = enum { insert, update, delete };

pub const Change = struct {
    raw: *const c.ReorderBufferChange,
    kind: ChangeKind,
    lsn: pguana.Lsn,
    origin_id: u32,

    pub fn oldTuple(self: Change) ?Tuple;
    pub fn newTuple(self: Change) ?Tuple;
    pub fn relationLocator(self: Change) wal.RelFileLocator;
};

pub const TruncateInfo = struct {
    raw: *const c.ReorderBufferChange,
    pub fn cascade(self: TruncateInfo) bool;
    pub fn restartSequences(self: TruncateInfo) bool;
};

pub const Message = struct {
    lsn: pguana.Lsn,
    transactional: bool,
    prefix: []const u8,
    payload: []const u8, // explicit length; may contain NULs
    txn: ?Transaction,
    xid: ?pguana.Xid, // PG19+; on PG18 null unless a version-safe source exists
};
```

Implementation details worth fixing in the plan:

- `Tuple` should reuse `types.decodeDatum` and the existing trigger tuple
  access code (extract a shared read-only tuple view if clean; do not change
  `TriggerTuple` semantics). **Unchanged TOAST:** decoded update tuples can
  carry `VARATT_IS_EXTERNAL_ONDISK` datums for unchanged toasted columns.
  Check this before detoasting/decoding: `Field.unchanged_toast` is true,
  `get`/`columnText` raise a clear `feature_not_supported` error (or expose
  the marker and let callers branch); `isUnchangedToast` returns the flag.
  Never call an output function on an unchanged on-disk TOAST pointer.
- Dropped columns behave like `TriggerTuple`: `columnName` returns null, and
  callers skip them. `get` uses `heap_getattr` + `types.decodeDatum`.
- `columnText` should use `getTypeOutputInfo`/`OidOutputFunctionCall` (as
  test_decoding does) rather than relying on `SPI_getvalue`, and guard the
  call. `schemaName` uses `get_namespace_name` through `guard.call`.
- `Change.oldTuple`/`newTuple` can be null (no tuple data logged, DELETE
  without replica identity, UPDATE old key only when logged). `oldTuple` for
  UPDATE/DELETE may contain nulls for non-key columns. Document it.
- `Change.kind` maps only the three public actions; internal reorder-buffer
  actions should not reach `change_cb`; treat unexpected values as an internal
  error rather than `unreachable`.
- `Context.allocator` is pinned to `ctx->context`; temporary formatting should
  use a user-owned scratch context reset per change. Document the test_decoding
  pattern and add an example. `append`/`emit` use `guard.call` around
  `appendBinaryStringInfo` and `OutputPluginPrepareWrite`/`Write`; format with
  Zig's `std` then append bytes (no C varargs).
- `Options` getters: missing returns default/null; present with no value is
  `true` for booleans and an `invalid_parameter_value` error for string/int;
  values parsed with PostgreSQL's `parse_bool` semantics (`true/false`, `on/off`,
  `yes/no`, `1/0`); duplicate names documented as last-wins (or rejected)
  consistently; unknown-option rejection uses `iterator`.
- `_PG_output_plugin_init` only fills callback pointers (zero-initialized,
  then assign supported callbacks); it must not allocate, throw, or touch
  options. Required callbacks absent is a compile-time error in pguana.

Example skeleton:

```zig
const MyState = struct {
    include_xids: bool,
    scratch: pguana.MemoryContext,
};

fn onStartup(
    ctx: *logical.Context,
    opts: *logical.OutputOptions,
    is_init: bool,
) !MyState {
    opts.output_type = .textual;
    const options = ctx.options();
    if (!is_init) try options.rejectUnknown(&.{"include-xids"});
    return .{
        .include_xids = if (is_init) true else try options.getBool("include-xids", true),
        .scratch = pguana.palloc.createContext("plugin scratch"),
    };
}

fn onBegin(state: *MyState, ctx: *logical.Context, txn: logical.Transaction) !void {
    if (state.include_xids) {
        try ctx.emitFmt("BEGIN {d}", .{txn.xid().value});
    } else {
        try ctx.emit("BEGIN");
    }
}

fn onChange(
    state: *MyState,
    ctx: *logical.Context,
    txn: logical.Transaction,
    rel: logical.Relation,
    change: logical.Change,
) !void {
    _ = txn;
    const old = pguana.palloc.switchTo(state.scratch);
    defer {
        _ = pguana.palloc.switchTo(old);
        pguana.palloc.resetContext(state.scratch);
    }
    // Format one line into ctx with rel.name(), rel.schemaName(), change.newTuple().
    var out = std.Io.Writer.Allocating.init(pguana.allocator);
    // ... build text ...
    try ctx.emit(out.written());
}

fn onCommit(
    state: *MyState,
    ctx: *logical.Context,
    txn: logical.Transaction,
    commit_lsn: pguana.Lsn,
) !void {
    _ = state;
    _ = commit_lsn;
    try ctx.emitFmt("COMMIT {d}", .{txn.xid().value});
}
```

(The exact scratch-context/allocation pattern is illustrative; the example
should be leak-free and handle errors before `err.rethrow` as described in
2.5. Note that pguana `switchTo`/`resetContext` helpers already exist.)

### 4.4 SQL-callable change streams in M1

No new pguana runtime is required: once an extension declares a plugin,
SQL users can create a slot naming the extension (once
`output_plugin_libraries` includes it) and call PostgreSQL's SQL functions.
Docs and `examples/logical` should show:

```sql
SELECT pg_create_logical_replication_slot('notes_slot', 'logical');

-- after committed DML:
SELECT lsn, xid, data
FROM pg_logical_slot_get_changes('notes_slot', NULL, NULL, 'include-xids', '1');

-- or a thin SQL wrapper:
CREATE FUNCTION notes_changes()
RETURNS TABLE (lsn pg_lsn, xid xid, data text)
LANGUAGE sql
AS $$
  SELECT lsn, xid, data
  FROM pg_logical_slot_peek_changes('notes_slot', NULL, NULL, 'include-xids', '1')
$$;
REVOKE EXECUTE ON FUNCTION notes_changes() FROM PUBLIC;
```

The example's regression tests should use `get_changes`/`peek_changes` and
`get_binary_changes`, plus `pg_logical_emit_message` for the message callback.
A Zig-native `Slot`/`Consumer` (acquire/create/drop/advance, decode loop with
custom writer, background-worker use) is M3 because it requires careful slot
ownership, locking, resource-owner, and error-recovery work that built-in SQL
already handles.

---

## 5. Milestones

### M1 — minimal first milestone (first release scope)

Deliver basic WAL reading plus basic logical decoding output plugins:

1. **Headers / bindings.** Add WAL and logical-decoding server headers to
   `include/pguana.h` (or verify they translate cleanly; measure build cost):
   `access/xlog.h`, `access/xlogreader.h`, `access/xlogrecord.h`,
   `access/xlog_internal.h`, `access/xlogutils.h`, `access/rmgr.h`,
   `replication/logical.h`, `replication/output_plugin.h`,
   `replication/reorderbuffer.h`, `replication/slot.h`,
   `replication/origin.h`, `commands/defrem.h`, `utils/rel.h`,
   `utils/pg_lsn.h`, plus any transitive headers required by translate-c.
   Do not add `access/xloginsert.h`/`logicalproto.h` yet.
2. **Shim helpers.** XLog record/block/rmgr accessors; XLogFindNextRecord
   stable wrapper; DefElem option extraction; Lsn/Xid datum helpers; safe
   interrupt helper if needed. Keep macros and PG-version differences behind
   this boundary.
3. **`pguana.wal`.** `Lsn`/`Xid` SQL types; `Reader` (`available` mode, optional
   `wait`), `Record`, `BlockRef`, FPI restore, rmgr name/identify/description,
   unknown/custom rmgr tolerance; memory context ownership; tests.
4. **`pguana.logical` basic plugin API.** Manifest `.output_plugin`,
   `outputPlugin(State, .{...})`, exported `_PG_output_plugin_init`;
   `startup`, `begin`, `change`, `truncate`, `commit`, `message`,
   `skip_origin`, `shutdown`; `Context` writer/options/allocator;
   `OutputOptions`; `Options`; `Transaction`, `Relation`, `Tuple` (including
   unchanged TOAST handling), `Change`, `TruncateInfo`, `Message`. No
   streaming or 2PC callbacks yet (compile error if requested). Include the
   PG19-shape compatibility work that touches M1 APIs: a version-gated message
   trampoline (`Message.xid` is nullable on PG18 and populated on PG19), stable
   `XLogFindNextRecord` shim, and shim accessors for transaction time/origin
   fields whose struct layouts differ in PG19.
5. **Examples.**
   - `examples/logical`: test_decoding-like text plugin with
     `include-xids`/`skip-empty-xacts`-style options, exercising all basic
     callbacks and tuple column decoding; `.sql` block with a thin SQL change
     wrapper and REVOKE/GRANT; regression test using
     `pg_logical_slot_get_changes`/`peek_changes`/`get_binary_changes` and
     `pg_logical_emit_message`; in-backend test with `.postgresql_conf`
     (`wal_level = logical`, `output_plugin_libraries = 'logical'`) using
     `.setup` to create a slot and committed DML.
   - `examples/walinspect` (small): `wal_records(start_lsn, end_lsn)` SQL table
     function using `pguana.wal`, plus an in-backend/regression test that
     captures LSNs, does DML (and optionally `CHECKPOINT` for an FPI), and
     asserts rmgr names, block refs, and restored image / description; uses
     default `wal_level=replica`.
6. **Test/CLI plumbing.** Extend `pguana regress` to read an extension config
   file for the ephemeral cluster (e.g. `tests/regress/postgresql.conf`) so
   logical tests can set `wal_level` and `output_plugin_libraries` before
   start. Verify `pguana.tests` `.postgresql_conf` path in CI. Document manual
   `pg_recvlogical` checks; automated `pg_recvlogical` smoke test is a stretch
   or early-M2 item.
7. **Docs/CHANGELOG.** Update README "Not implemented" / "What is in it",
   guide's C API/hooks area with WAL & logical decoding chapter, API docs from
   `root.zig` doc comments, CHANGELOG under Unreleased. Note
   `output_plugin_libraries`, `wal_level`, extension-name plugin convention,
   options passing at start vs slot creation, SQL grants, and limits.

CI feasibility is good on PG18 today: ephemeral clusters already exist;
logical tests just need per-extension config before start. `just example`
and `just regress` auto-discover the new example directories; `just ci` will
run them. If the CI dev shell has only PG18, add a PG19 build/test job in M2
once the PG19 package is available; M1's headers/shims should compile on both.

### M2 — logical decoding completeness and PG19 parity

- Streaming callback group (`stream_start/stop/abort/commit/change` plus
  optional message/truncate, and `stream_prepare` with 2PC) and two-phase
  callback group (`begin_prepare`, `prepare`, `commit_prepared`,
  `rollback_prepared`, optional `skip_prepare`); compile-time validation of
  required groups; docs for streaming/2PC transaction state lifetimes.
- PG19 feature parity and CI: optional `filter_by_rlocator` callback;
  `CreateInitDecodingContext`/`CheckLogicalDecodingRequirements` changes when
  a consumer layer exists; a full PG19 test matrix once PG19 is in the dev
  shell/CI (M1 already carries the message-xid trampoline and reader/txn
  accessor shims).
- `Context.onReset`/reset-callback helper for error-path cleanup of
  process-global caches; optional `CHECK_FOR_INTERRUPTS` helper.
- `pg_recvlogical` integration test/CLI helper (start ephemeral cluster with
  logical config, create slot via `pg_recvlogical`, DML, receive with
  `--endpos`), plus optional `output_plugin_libraries` docs for dev cluster
  (`zig build run`/`start` convenience config).
- Performance pass: benchmark plugin callback overhead on a representative
  change stream; avoid per-change context/format allocations where practical;
  benchmark `wal.Reader.next` row throughput.

### M3 — later / optional

- `pguana.logical.Slot`/`Consumer` (native slot create/acquire/release/drop/
  advance and decoding loop with custom writers for background workers or
  Zig-side queues). Requires careful slot locking/resource-owner/error
  lifecycle and tests.
- `logicalproto` wrapper (pgoutput-compatible messages / logical replication
  wire helpers) if users need to speak the replication protocol, not just
  custom plugin formats.
- Offline WAL reader (`pg_waldump`-style arbitrary directory/archive) via
  custom `page_read`/segment callbacks; standalone frontend tool if pguana
  grows a frontend story.
- Custom WAL resource manager support: preload-only registration wrapper,
  `XLogInsert` writing primitives, `rm_decode` integration; requires
  crash-recovery/restart tests and ID allocation guidance.
- Built-in rmgr payload decoding helpers (heap/btree/etc.) if demand exists;
  inherently version-specific.

---

## 6. Hard parts and risks

### 6.1 PostgreSQL 18/19 compatibility (concrete changes)

The output plugin callback struct and several reader APIs changed between
PG18 and current master (19devel). pguana builds one PostgreSQL major per
build (the current checkout accepts 18/19), so the plan is a recompile per
major plus localized version gates, not one binary across majors. Specific
differences to isolate:

- **`OutputPluginCallbacks` layout:** PG19 adds
  `LogicalDecodeFilterByRelFileLocatorCB filter_by_rlocator_cb` after
  `filter_by_origin_cb`. Field-by-name assignment and zero-init in Zig handle
  this when compiled against PG19 headers; document that a PG18-built `.so`
  must not be loaded into PG19 (PostgreSQL's module magic embeds
  `Pg_abi_values.version = PG_VERSION_NUM / 100`, so cross-major binaries are
  rejected, but pguana still compiles and tests one major per build). Expose
  the new callback in M2.
- **Message callback signatures:** PG19 adds `TransactionId xid` to
  `LogicalDecodeMessageCB` and `LogicalDecodeStreamMessageCB` (between `txn`
  and `message_lsn`). C function pointer types differ; use version-gated Zig
  trampolines (`if (comptime pguana.pg_version >= 190000)`) or two exported
  trampoline variants. Public `Message.xid` is optional/null on PG18.
- **`RepOriginId` renamed `ReplOriginId`** (same width) in
  `output_plugin.h`/`reorderbuffer.h`/`xlogreader.h`; keep the public API as
  `u32`/opaque and access via shim.
- **`XLogFindNextRecord`** gains a `char **errormsg` parameter in PG19; wrap
  with a shim stable signature or comptime branch. PG19 also adds
  `XLogReaderRegisterResetCallback`; not required for M1's explicit
  `XLogReaderFree`.
- **Reader struct fields:** PG19 removes `DecodedBkpBlock.data_bufsz` (replaces
  it with assert-only `handled`), adds zstd/reset fields to `XLogReaderState`,
  and widens `WALReadError` fields. Do not expose those structs' layouts in
  the public API; use shim accessors/our own types.
- **`ReorderBufferTXN.xact_time`** becomes an anonymous union in PG19 (field
  name disappears); `.xactTime()` must go through a shim accessor.
  `ReorderBufferMessageCB` gains xid.
- **Consumer-side signature changes:** PG19 changes
  `CheckLogicalDecodingRequirements(bool repack)` and adds `bool for_repack` to
  `CreateInitDecodingContext`, and changes `LogicalReplicationSlotHasPendingWal`
  to `LogicalReplicationSlotCheckPendingWal`. Only relevant when pguana adds
  a native consumer/slot API; shim/version-gate then.
- **Behavioral additions:** PG18's `output_plugin_libraries` allowlist is
  enforced at `StartupDecodingContext`; keep tests/docs current across
  versions. PG19 adds/changes logging levels for decoding start
  (`LogicalDecodingLogLevel`); no API impact.
- **WAL/rmgr payloads and `RmgrData`** are internal; do not promise record
  payload compatibility or assume `RmgrTable` layout across majors beyond
  what the compiled headers expose.

### 6.2 Memory and context lifetime

- Wrong-context allocation is the most likely plugin bug: state/options/caches
  allocated in `CurrentMemoryContext` during a callback live in the
  transaction context, not `ctx->context`; long transactions leak until commit,
  and prepared/streaming state may die too early. Push `ctx.context` /
  allocator explicitly; use a per-change scratch child context and reset it.
- Borrowed views (`Relation`, `Tuple`, `Change`, `Message`, `Record`,
  `BlockRef`, payloads) must not outlive their callback/`next()`. Document on
  every type; pguana cannot make Zig enforce it without copying. Copy by
  default in high-level convenience methods if needed.
- `ctx->out` buffer must not be freed/reset by the plugin; only PostgreSQL
  resets it. If a plugin switches to a scratch context, reset it *after*
  `OutputPluginWrite` (or ensure output buffer allocations stay in
  `ctx->context`); test_decoding resets its format context before
  `OutputPluginWrite` because the output buffer's chunk context stays in
  `ctx->context`, but that pattern is easy to get wrong—pguana docs should
  recommend resetting scratch after write/prepare next time.
- Error paths do not call `shutdown_cb`; cleanup must be context-owned or use
  reset callbacks. `CurrentMemoryContext` must be restored before longjmping
  from a callback wrapper.

### 6.3 Error longjmp and error-slot behavior

- Direct `pguana.c` calls can longjmp over Zig frames; every fallible call in
  wrappers must use `guard.call` or be known non-raising. `OutputPluginWrite`/
  `PrepareWrite`, `appendBinaryStringInfo`, `RestoreBlockImage`-adjacent
  functions, catalog lookups, and output functions can raise.
- `guard.call` catches `PgError` and returns it; do not swallow it and continue
  decoding. Propagate to the callback boundary and `err.rethrow`. If a user
  callback catches a guarded error and wants to keep going, use a
  subtransaction and understand decoding state; not a supported plugin pattern
  for M1.
- The error context stack installed by PostgreSQL's callback wrappers must
  remain intact; `pguana_try` saves/restores it. Re-raising at the boundary
  with `err.rethrow` adds a new `ereport` under the same PG context, so errors
  show slot/plugin/callback/LSN context.
- Zig panics in callback code use `pguana.panic`, which raises XX000 if an
  exception frame is active; keep `_PG_output_plugin_init` allocation-free and
  panic-free; startup/shutdown errors should be ordinary Zig errors.

### 6.4 Binary vs text, encoding, and replication protocol

- `output_type` defaults to binary when zero-initialized; forgetting to set
  textual yields SQL errors on `pg_logical_slot_get_changes` and assertion
  failures if text is invalid. Text output must be valid in the server
  encoding; binary output can contain arbitrary bytes/NULs and needs
  `pg_logical_slot_get_binary_changes` or walsender consumers.
- `pg_logical_slot_get_changes` returns server-encoding text; client encoding
  conversion happens on the wire. `pg_recvlogical` writes raw payload bytes;
  binary plugins need a binary-aware consumer. pgoutput is a binary protocol
  with its own versioning (`proto_version`, `publication_names`); pguana M1
  does not implement or validate that protocol. A plugin that wants logical
  replication subscribers must emit the protocol exactly, including relation
  messages and transaction boundaries—out of scope until `logicalproto`
  helpers exist.
- `pg_recvlogical`/walsender adds its own framing/keepalive/status handling;
  plugin output chunks are opaque payloads. Tests should not assume SQL writer
  behavior applies to the walsender (e.g. `last_write` affects walsender LSN
  fields; SQL writer ignores it except row boundaries).

### 6.5 WAL format and raw-reader stability

- WAL is a version-specific internal format. `pguana.wal` should parse only the
  record envelope generically (header, main data, block refs, FPI metadata) and
  delegate rmgr-specific description/identification to the server's own
  `RmgrTable`. Do not reimplement built-in rmgr payload layouts in pguana.
- Unknown/custom rmgr IDs can appear in WAL even if not registered in the
  current backend; `GetRmgr` raises for them. Reader/description must check
  `rm_name` first and return null/empty gracefully. `rm_desc`/`rm_identify`
  may be NULL for custom managers.
- Reading WAL without a slot can hit recycled/removed segments; `wal_segment_open`
  raises ERROR, surfaced via guard. `XLogFindNextRecord` can scan forward
  over corruption/invalid data; returning invalid should be a clear error.
- FPI bytes are not a page; only `RestoreBlockImage` reconstructs holes and
  decompresses (pglz/lz4/zstd depending on build). Raw metadata must expose
  compression/hole flags without promising a usable page; restored pages are
  `BLCKSZ` and can be checked with block metadata.
- `XLogReaderState` is single-threaded backend state; do not share readers or
  record views across threads/processes. `wal_segment_size` can vary per
  cluster; always read the server GUC. `XLogReaderAllocate` returns NULL on
  OOM; wrap as `error.OutOfMemory`.

### 6.6 Security and privileges

- `output_plugin_libraries` is a real deployment barrier, not a formality:
  docs/tests must show adding the plugin to the list and reloading/restarting;
  pguana must not look for a bypass. `REPLICATION` role grants slot access;
  WAL inspection SQL functions should revoke PUBLIC EXECUTE and grant only to
  appropriate roles (`pg_read_server_files`, as `pg_walinspect` does).
- Plugin options are untrusted strings from users with REPLICATION; validate
  and never interpolate them into SQL, file paths, or dynamic library names.
  Plugins run with backend privileges; examples should not create SECURITY
  DEFINER wrappers around slot/WAL access.
- WAL data and logical changes can contain sensitive table contents; slot
  outputs and WAL inspection functions are data-exfiltration surfaces. Do not
  generate SQL functions with PUBLIC EXECUTE in examples without a warning and
  revoke/grant template.
- Custom rmgr/WAL writing would be privileged and crash-recovery-sensitive;
  deferred for security/reliability reasons as well as scope.

### 6.7 Testing and CI risks

- Regress runner currently discards extra config; without fixing it,
  `wal_level=logical` tests cannot run in `zig build regress`. Test runner
  already supports `.postgresql_conf` via `pguana_test.conf`.
- In-backend cases roll back their transactions; logical change tests must use
  `.setup` (slot before writes) or regression SQL. Do not attempt to commit
  inside a case; `pguana.txn.transaction` is not valid nested in the runner's
  transaction.
- Expected outputs must avoid LSNs and volatile xids; use `data`/boolean/
  normalized projections and `ORDER BY`. `pg_create_logical_replication_slot`
  returns an LSN; select `slot_name` only or use a boolean wrapper.
- Slot persistence and WAL retention: persistent slots keep WAL until dropped;
  tests should drop slots or rely on per-run ephemeral clusters. Temporary
  slots are an option for SQL tests; `pg_create_logical_replication_slot` has
  `temporary` argument. `max_slot_wal_keep_size=-1` is dangerous outside tests.
- `wal_level`, `wal_segment_size`, `max_replication_slots`, and
  `output_plugin_libraries` are postmaster/SIGHUP settings, not runtime
  `SET`s; cluster must start with them. `just example` starts fresh clusters
  per example so per-example `.postgresql_conf` is isolated.
- `pg_recvlogical` automation needs process orchestration; keep it optional/
  M2 and verify `pg_recvlogical` exists in CI's PG install (present in dev
  shell). `pg_hba` trust from `initdb -A trust` permits local replication on
  the standard ephemeral setup (verify before relying on TCP; prefer Unix
  socket).
- CI timing: logical slot creation (`DecodingContextFindStartpoint`) can wait
  for a running-xacts WAL record; usually quick on an idle ephemeral cluster.
  Add generous waits only if flaky; use `synchronous_commit` default on so
  commits are flushed before decoding reads.

### 6.8 Performance

- Per-change overhead matters for logical decoding. Avoid allocating a new
  context/formatting buffer per column; use stack buffers/`std.fmt` into a
  reusable buffer or scratch context reset per change. `guard.call` installs a
  setjmp frame per fallible C call; keep it at C-call granularity (not per
  byte/column where avoidable), and benchmark.
- `Context.emit`/`append` should call `appendBinaryStringInfo` once per chunk
  where possible; avoid formatting through C varargs. `wal.Reader` exposes
  borrowed views; copying should be explicit (`description` allocates only
  when asked). SQL inspection should reset a per-record temp context like
  pg_walinspect and call `CHECK_FOR_INTERRUPTS`.
- `pguana.allocator` uses NO_OOM palloc paths returning errors instead of
  longjmp; output buffer growth through `appendBinaryStringInfo` can still
  `ereport` on MaxAllocSize/OOM, so guard it and surface errors cleanly.

---

## 7. Explicit non-goals and limits for the first release

M1 will not include:

- Streaming callbacks (`stream_*`) or two-phase decoding callbacks
  (`begin_prepare`/`prepare`/`commit_prepared`/`rollback_prepared`/
  `filter_prepare`). Plugins with these fields are compile errors until M2.
  Slots created with `two_phase`/streaming options simply don't get those
  callbacks from pguana plugins yet (PostgreSQL falls back for prepared
  transactions; streaming is unavailable).
- A native slot/consumer API, background-worker logical decoding/apply,
  queueing/acknowledgement helpers (`ReplicationSlotAcquire` etc.), or
  synchronization of slot state. Use PostgreSQL SQL functions in M1.
- pgoutput-compatible protocol output, logical replication subscriber/apply
  support, or `logicalproto` wrappers.
- Offline WAL directory/archive reading, timeline/segment file parsing from
  Zig, a standalone `pg_waldump`-like CLI, or frontend builds. `pguana.wal`
  reads the live server's WAL through `XLogReader`; SQL inspection is
  in-backend.
- Custom WAL resource manager registration, WAL writing (`XLogInsert`),
  custom redo/`rm_decode`, or WAL consistency mask support. Readers handle
  unknown/custom rmgr IDs gracefully, but pguana does not define them.
- Decoding built-in rmgr payload formats into semantic objects (e.g. parsing
  heap/btree record bodies); pguana exposes envelope/block/description/FPI
  through PostgreSQL APIs and leaves payload interpretation to users or
  higher layers.
- Standby logical decoding support/tests, synchronous replication/confirm
  workflow integration, failover slots, slot synchronization, or tablesync.
- Plugin-defined GUC helpers (use `pguana.c` for `DefineCustom*Variable` now),
  and a generic `pguana.guc` module.
- Cross-major binary compatibility (a PG18-built binary in PG19 or vice
  versa), PG17 or earlier, or Windows. M1 keeps headers/shims compatible with
  both PG18 and PG19; a full PG19 CI test matrix lands in M2 if the dev
  shell/CI only carries PG18 during M1.
- Built-in pguana extension SQL functions for slots/changes; examples show the
  SQL wrapper pattern instead. No automatic slot creation/management by pguana.

---

## 8. Decisions to confirm

1. **Module names and state model:** `pguana.wal` + `pguana.logical`, and
   explicit `State` parameter to callbacks (`fn (state, ctx, ...)`) rather than
   a generic `Context(State)`. Recommendation: explicit state; simpler and
   matches existing non-generic pguana APIs.
2. **M1 vs M2 streaming/2PC:** recommendation is to defer both callback groups
   to M2; they are mechanical wrappers but require careful transaction-state
   lifetime tests (the PG18/19 message/trampoline and reader compatibility
   shims are small enough to land in M1).
3. **Regress config mechanism:** recommendation is
   `tests/regress/postgresql.conf` read by `pguana regress` and passed to
   `Ephemeral.start`; alternatively generate one shared config file for normal
   and test builds. Need to choose before logical regression tests can land.
4. **Value types:** add `pguana.Lsn` (+ `pguana.Xid`) in M1; `Lsn` is required
   for idiomatic SQL inspection and stable tests, `Xid` is small and useful for
   change-stream rows. If M1 must shrink, keep `Lsn` and use text/bigint for
   xids in examples.
5. **Examples:** `examples/logical` (plugin + SQL wrapper + regress/backend
   tests) and `examples/walinspect` (read-side SQL function + tests).
   `pg_recvlogical` automation can be M2.

---

## 9. References examined

- pguana: `README.md`, `docs/content/_index.md` (guide), `docs/slop/api.md`
  (design), `AGENTS.md`, `include/pguana.h`, `src/shim.c`, `src/root.zig`,
  `src/ext.zig`, `src/guard.zig`, `src/palloc.zig`, `src/txn.zig`, `src/err.zig`,
  `src/tests.zig`, `src/cli/cluster.zig`, `src/cli/test_runner.zig`,
  `src/cli/regress.zig`, `build.zig`.
- PostgreSQL 18.7 installed headers: `replication/output_plugin.h`,
  `replication/logical.h`, `replication/reorderbuffer.h`,
  `replication/slot.h`, `replication/logicalproto.h`, `access/xlogreader.h`,
  `access/xlogrecord.h`, `access/xlog_internal.h`, `access/xlogutils.h`,
  `access/rmgr.h`, `access/xlog.h`, `access/xlogdefs.h`, `access/xlogrecovery.h`,
  `commands/defrem.h`, `nodes/parsenodes.h`, `nodes/pg_list.h`,
  `lib/stringinfo.h`, `utils/pg_lsn.h`, `utils/rel.h`, `catalog/pg_type_d.h`.
- PostgreSQL REL_18_STABLE source: `src/backend/replication/logical/logical.c`,
  `src/backend/replication/logical/logicalfuncs.c`,
  `src/backend/replication/logical/reorderbuffer.c`,
  `src/backend/replication/logical/decode.c`,
  `src/backend/replication/walsender.c`,
  `src/backend/replication/slot.c`, `src/backend/replication/slotfuncs.c`,
  `src/backend/access/transam/xlogreader.c`,
  `src/backend/access/transam/xlogutils.c`,
  `src/backend/access/transam/rmgr.c`, `src/backend/utils/misc/guc_tables.c`,
  `src/backend/replication/pgoutput/pgoutput.c`,
  `contrib/test_decoding/test_decoding.c`,
  `contrib/pg_walinspect/pg_walinspect.c`,
  `src/bin/pg_waldump/pg_waldump.c`,
  `doc/src/sgml/logicaldecoding.sgml`, `doc/src/sgml/config.sgml`.
- PostgreSQL `master` (19devel) header diffs: `output_plugin.h`, `logical.h`,
  `reorderbuffer.h`, `xlogreader.h`, `xlogutils.h`.

## Implemented M1 (2026-12-31)

- `pguana.wal` (`src/wal.zig`): `Reader` (`init`, `deinit`, `seek`, `next`,
  `currentLsn`, `raw`; `.available` and `.wait` modes), `Record` (header
  fields, `main_data`, `blocks`, `block`, `maxBlockId`, `restoreImage`,
  `rmgrName`, `recordType`, `description`), `BlockRef`, `Image`, `Fork`,
  `RelFileLocator`, and `currentLsn`/`flushLsn`/`replayLsn`. All
  `XLogRec*` macros and PG19 field changes are behind shim accessors
  (`pguana_wal_*`, `pguana_rmgr_*`), including `XLogFindNextRecord`'s PG19
  `errormsg` argument and `XLogReaderFree`/`XLogReadRecord` behavior.
- `pguana.logical` (`src/logical.zig`): `outputPlugin(State, config)` for the
  manifest `.output_plugin`, exporting `_PG_output_plugin_init`. Required
  callbacks `.startup`, `.begin`, `.change`, `.commit`; optional `.truncate`,
  `.message`, `.skip_origin`, `.shutdown`. `OutputOptions`, `Context`
  (options, slot name, context allocator, prepare/append/appendFmt/write/emit),
  `Options` (get/getString/getBool/getInt/rejectUnknown/iterator),
  `Transaction`, `Relation`, `Tuple`, `Change`, `TruncateInfo`, `Message`.
  Errors cross the boundary through `err.rethrow`; state is allocated in
  `ctx->context`.
- `pguana.Lsn` (`pg_lsn`) and `pguana.Xid` (`xid`) value types with datum
  shims and SQL type/OID mapping.
- CLI: dev cluster reads project-root `postgresql.conf`, regression cluster
  reads `tests/regress/postgresql.conf`.
- Examples: `examples/walinspect` (`wal_current_lsn`, `wal_records` table
  function with in-backend tests and regression) and `examples/logical` (a
  text/binary output plugin with options, trigger-free change decoding,
  in-backend tests and regression). Both pass PostgreSQL 18 and 19.
- Differences from the draft: PostgreSQL 18 and 19 message callbacks have the
  same signature (no xid argument), so `Message` carries `txn: ?Transaction`;
  `restoreImage` is implemented but not exercised by the examples; streaming
  and two-phase callbacks remain deferred (M2); M3 (native slot/consumer,
  offline WAL reader, custom rmgr) remains deferred.
