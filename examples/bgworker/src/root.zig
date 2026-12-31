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

fn init() !void {
    pguana.bgworker.requirePreload("bgworker");
    var worker: raw.BackgroundWorker = std.mem.zeroes(raw.BackgroundWorker);
    _ = try std.mem.printSentinel(&worker.bgw_name, "{s}", .{"pguana background worker"}, 0);
    _ = try std.mem.printSentinel(&worker.bgw_type, "{s}", .{"pguana background worker"}, 0);
    worker.bgw_flags = raw.BGWORKER_SHMEM_ACCESS | raw.BGWORKER_BACKEND_DATABASE_CONNECTION;
    worker.bgw_start_time = @intCast(raw.BgWorkerStart_RecoveryFinished);
    worker.bgw_restart_time = 1;
    _ = try std.mem.printSentinel(&worker.bgw_library_name, "{s}", .{"bgworker"}, 0);
    _ = try std.mem.printSentinel(&worker.bgw_function_name, "{s}", .{"background_worker_main"}, 0);
    worker.bgw_main_arg = raw.Int32GetDatum(42);
    worker.bgw_notify_pid = 0;
    raw.RegisterBackgroundWorker(&worker);
}

fn backgroundWorkerMain(arg: raw.Datum) callconv(.c) void {
    _ = arg;
    raw.BackgroundWorkerUnblockSignals();
    raw.BackgroundWorkerInitializeConnection("postgres", null, 0);
    while (true) {
        pguana.bgworker.wait(100);
        pguana.txn.transaction(insertTick) catch {
            pguana.err.clear();
        };
    }
}

fn insertTick() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO bgworker_log (note) VALUES ($1)", .{"tick"});
}

fn testWorkerRunning() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const count = (try conn.queryOne(
        i64,
        "SELECT count(*) FROM pg_stat_activity " ++
            "WHERE backend_type = 'pguana background worker'",
        .{},
    )) orelse 0;
    try testing.expect(count >= 1);
}

fn readLogCount() !i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return (try conn.queryOne(i64, "SELECT count(*) FROM bgworker_log", .{})) orelse 0;
}

fn testWorkerWrites() !void {
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        const count = blk: {
            var snapshot = pguana.txn.freshSnapshot();
            defer snapshot.end();
            break :blk readLogCount() catch 0;
        };
        if (count > 0) return;
        raw.pg_usleep(50_000);
    }
    return error.WorkerNeverWrote;
}
