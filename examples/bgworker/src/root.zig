//! bgworker: a background worker registered from `_PG_init`, in the shape of
//! pgrx's bgworker example.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");
const raw = pguana.raw;

pub const extension = pguana.extension(.{
    .functions = .{
        .bgworker_loaded = pguana.function(bgworkerLoaded, .{}),
    },
    .sql = .{
        pguana.sql(
            "CREATE TABLE bgworker_log (" ++
                "id serial8 NOT NULL PRIMARY KEY, " ++
                "note text" ++
                ");",
            .{ .name = "bgworker_log", .bootstrap = true },
        ),
    },
    .init = init,
    .exports = .{
        .background_worker_main = pguana.symbol(backgroundWorkerMain),
    },
});

pub const tests = pguana.tests(.{
    .postgresql_conf = &.{"shared_preload_libraries = 'bgworker'"},
    .cases = .{
        pguana.case("worker is running", testWorkerRunning, .{}),
        pguana.case("worker writes rows", testWorkerWrites, .{}),
    },
});

fn bgworkerLoaded() bool {
    return true;
}

fn setCString(buf: []u8, text: []const u8) void {
    @memset(buf, 0);
    const n = @min(text.len, buf.len - 1);
    @memcpy(buf[0..n], text[0..n]);
}

fn init() void {
    if (!raw.process_shared_preload_libraries_in_progress) {
        pguana.err.rethrow(pguana.err.raise(
            .raise_exception,
            "bgworker must be loaded via shared_preload_libraries",
            .{},
        ));
    }
    var worker: raw.BackgroundWorker = std.mem.zeroes(raw.BackgroundWorker);
    setCString(&worker.bgw_name, "pguana background worker");
    setCString(&worker.bgw_type, "pguana background worker");
    worker.bgw_flags = raw.BGWORKER_SHMEM_ACCESS | raw.BGWORKER_BACKEND_DATABASE_CONNECTION;
    worker.bgw_start_time = @intCast(raw.BgWorkerStart_RecoveryFinished);
    worker.bgw_restart_time = 1;
    setCString(&worker.bgw_library_name, "bgworker");
    setCString(&worker.bgw_function_name, "background_worker_main");
    worker.bgw_main_arg = raw.Int32GetDatum(42);
    worker.bgw_notify_pid = 0;
    raw.RegisterBackgroundWorker(&worker);
}

fn backgroundWorkerMain(arg: raw.Datum) callconv(.c) void {
    _ = arg;
    raw.BackgroundWorkerUnblockSignals();
    raw.BackgroundWorkerInitializeConnection("postgres", null, 0);
    while (true) {
        _ = raw.WaitLatch(
            raw.MyLatch,
            raw.WL_LATCH_SET | raw.WL_TIMEOUT | raw.WL_EXIT_ON_PM_DEATH,
            100,
            raw.PG_WAIT_EXTENSION,
        );
        if (raw.WL_LATCH_SET & 1 != 0) raw.ResetLatch(raw.MyLatch);
        if (raw.ConfigReloadPending != 0) {
            raw.ConfigReloadPending = 0;
            raw.ProcessConfigFile(raw.PGC_SIGHUP);
        }
        if (raw.InterruptPending != 0) raw.ProcessInterrupts();
        tick();
    }
}

fn tick() void {
    raw.StartTransactionCommand();
    raw.PushActiveSnapshot(raw.GetTransactionSnapshot());
    const ok = insertTick();
    raw.PopActiveSnapshot();
    if (ok) {
        raw.CommitTransactionCommand();
    } else {
        raw.AbortCurrentTransaction();
    }
}

fn insertTick() bool {
    var conn = pguana.spi.connect() catch {
        pguana.err.clear();
        return false;
    };
    _ = conn.exec("INSERT INTO bgworker_log (note) VALUES ($1)", .{"tick"}) catch {
        conn.finish();
        pguana.err.clear();
        return false;
    };
    conn.finish();
    return true;
}

fn testWorkerRunning() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'pguana background worker'",
        .{},
    );
    try testing.expect(rows.next());
    const count = try rows.row().get(i64, 0);
    try testing.expect(count >= 1);
}

fn testWorkerWrites() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        raw.PushActiveSnapshot(raw.GetTransactionSnapshot());
        const fresh = struct {
            fn read() !i64 {
                var inner = try pguana.spi.connect();
                defer inner.finish();
                var rows = try inner.query("SELECT count(*) FROM bgworker_log", .{});
                if (!rows.next()) return error.MissingRow;
                return rows.row().get(i64, 0);
            }
        }.read();
        raw.PopActiveSnapshot();
        if ((fresh catch 0) > 0) return;
        raw.pg_usleep(50_000);
    }
    return error.WorkerNeverWrote;
}
