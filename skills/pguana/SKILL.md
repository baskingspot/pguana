---
name: pguana
description: Write and test server-side PostgreSQL extensions with pguana. Use when the user wants a Postgres extension in Zig, a pgrx port to Zig, or help with pguana functions, triggers, SPI or backend tests. Exclude client applications, database drivers, SQL migrations and Rust-only changes.
---

# PostgreSQL extensions in Zig

For an existing extension, read `build.zig` and the module it builds. Keep the dependency pin. For a port, preserve SQL names, defaults, NULL behavior, SQLSTATEs and side effects in tests. Preserve comments that explain Postgres invariants. Design the Zig code around those contracts, not the source language's file layout.

Load only what the task needs:

- Empty directory only: [Start a project](references/start.md).
- SPI, triggers, hooks, memory contexts or errors: [Backend rules](references/backend.md).
- Missing API detail: search the [guide](https://baskingspot.dev/pguana/guide/) for the symbol and read that section only. Prefer a local copy. Check the pinned package if versions differ. Skip full guide and README reads for a single function.

## Declare the SQL surface

- Register each function once under `pub const extension = pguana.extension(.{ ... })`. Map the SQL name to `pguana.function(implementation, .{ .args = .{"arg_name"} })`. The manifest replaces `#[pg_extern]`.
- Map `integer` to `i32`, `bigint` to `i64`, `text` to `[]const u8` and SQL NULL to `?T`. An optional argument disables inferred `STRICT` for the whole function. Handle each null explicitly. An optional result alone does not change strictness.
- Keep writes volatile and parallel unsafe. Declare `.immutable` only for results that depend solely on the inputs.
- Use `pguana.allocator` for backend allocations, never `std.heap.c_allocator`. For an explicit lifetime, use `ctx.allocator()` from a `pguana.MemoryContext`. For `!?[]const u8`, use `return try pguana.allocator.print("{s}", .{value});` so Zig coerces the payload after `try`. Never retain slices past their context reset.
- Return `!T` for fallible functions. Use `return pguana.raise(.invalid_parameter_value, "message", .{});` for SQLSTATE 22023. Ordinary Zig errors become `XX000`.

## Review the implementation

- For each new helper, check the pinned Zig standard library and pguana first. For example, use `std.mem.sliceTo` for a bounded NUL-terminated buffer. Keep SQL behavior separate from buffer management.
- For each setting or build flag, test the behavior it controls in both states. Never ship an inert switch.
- Prefer public pguana types and operations. For unusual server internals, isolate `pguana.c` behind a typed function. Explain the version and lifetime assumptions. Never write `[*c]` or substitute numeric constants for PostgreSQL names.
- In long loops, call `try pguana.checkForInterrupts();` between batches. Propagate cancellation.
- If you encounter raw Postgres calls, [check the error boundary](references/backend.md#postgres-errors) before relying on `defer`. A Postgres `ERROR` can skip Zig cleanup. Use `pguana.guard.call` at the fallible call site.

## Verify through SQL

1. Run `zig build schema`. Check argument order, `STRICT`, volatility and DDL order. End every `pguana.sql` statement with `;`. The generator joins blocks without a terminator.
2. Add a `pguana.case` under `pub const tests = pguana.tests(.{ .cases = .{ ... } })`. Call the SQL function through SPI. For expected errors use `.expect_error = .{ .sqlstate = .invalid_parameter_value, .message_contains = "message" }` and let the error propagate.
3. Run `zig build test`. Check host and backend counts. If Zig skips a file with host tests, add `test { _ = @import("names.zig"); }` to the root with the correct path. The block itself counts as one test. Keep Zig `test` blocks pure. Even an unexecuted branch that calls `pguana.raise` can cause undefined symbols in the host test binary. Test that path inside Postgres.
4. If the project has `tests/regress/sql`, run `zig build regress`. For a release, run `zig build package` for each target Postgres major. Check the library, control file and SQL under `dist/`.

Report the commands and results. If you cannot run Postgres, name the untested SQL behavior.
