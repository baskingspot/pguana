//! gucs: typed custom GUCs declared in a pguana manifest.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

const Mode = enum { off, warn, on };

const verbose_guc = pguana.guc.boolean(.{
    .name = "pguana_gucs.enabled",
    .short = "Enable verbose output",
    .long = "Show extra detail from guc_snapshot().",
    .default = false,
});

const limit_guc = pguana.guc.integer(.{
    .name = "pguana_gucs.row_limit",
    .short = "Example row limit",
    .min = 0,
    .max = 100,
    .default = 10,
});

const ratio_guc = pguana.guc.real(.{
    .name = "pguana_gucs.ratio",
    .short = "Example real value",
    .min = 0,
    .max = 1,
    .default = 0.5,
});

const label_guc = pguana.guc.string(.{
    .name = "pguana_gucs.display_label",
    .short = "Example label",
    .long = "A free-form label returned by guc_snapshot().",
    .default = "initial",
});

const mode_guc = pguana.guc.enumType(Mode, .{
    .name = "pguana_gucs.mode",
    .short = "Example mode",
    .values = &.{ .off, .warn, .on },
    .default = .off,
});

pub const extension = pguana.extension(.{
    .gucs = .{
        .verbose = verbose_guc,
        .limit = limit_guc,
        .ratio = ratio_guc,
        .label = label_guc,
        .mode = mode_guc,
    },
    .functions = .{
        .guc_snapshot = pguana.function(gucSnapshot, .{}),
        .guc_limit = pguana.function(gucLimit, .{
            .volatility = .stable,
            .parallel = .safe,
        }),
        .guc_int = pguana.function(gucInt, .{
            .args = .{"name"},
            .volatility = .stable,
        }),
        .guc_text = pguana.function(gucText, .{
            .args = .{"name"},
            .volatility = .stable,
        }),
        .guc_scoped_work_mem = pguana.function(gucScopedWorkMem, .{
            .args = .{"kilobytes"},
        }),
    },
});

fn gucSnapshot() ![]const u8 {
    const verbose = if (verbose_guc.get()) "on" else "off";
    return pguana.allocator.print(
        "{s}|{d}|{d:.2}|{s}|{s}",
        .{
            verbose,
            limit_guc.get(),
            ratio_guc.get(),
            label_guc.get(),
            @tagName(mode_guc.get()),
        },
    );
}

fn gucLimit() i32 {
    return limit_guc.get();
}

fn gucInt(name: []const u8) !i32 {
    return pguana.guc.get(i32, name);
}

fn gucText(name: []const u8) ![]const u8 {
    return pguana.guc.get([]const u8, name);
}

fn gucScopedWorkMem(kilobytes: i32) ![]const u8 {
    const before = try pguana.guc.get(i32, "work_mem");
    var outer: pguana.GucScope = .init();
    defer outer.end();
    try outer.set(i32, "work_mem", kilobytes);
    const outer_value = try pguana.guc.get(i32, "work_mem");

    var inner: pguana.GucScope = .init();
    defer inner.end();
    try inner.set(i32, "work_mem", kilobytes + 1024);
    const inner_value = try pguana.guc.get(i32, "work_mem");

    inner.end();
    const restored = try pguana.guc.get(i32, "work_mem");
    outer.end();
    const after = try pguana.guc.get(i32, "work_mem");
    return pguana.allocator.print(
        "{d}|{d}|{d}|{d}|{d}",
        .{ before, outer_value, inner_value, restored, after },
    );
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("guc defaults are visible", testDefaults, .{}),
        pguana.case("set changes guc values", testSet, .{}),
        pguana.case("reads typed existing settings", testReadSettings, .{}),
        pguana.case("nested work_mem scopes restore", testWorkMemScopes, .{}),
        pguana.case("finish preserves SQL changes but restores overrides", testFinish, .{}),
        pguana.case("optional tuning can be declined", testOptionalTuning, .{}),
        pguana.case("ordinary SET replaces a saved override", testSetAfterSave, .{}),
        pguana.case("superuser scope matches SET", testSuperuser, .{}),
        pguana.case("scoped search_path resolves and restores", testSearchPathScopes, .{}),
        pguana.case("scope restores on unexpected error", testUnexpectedErrorRestores, .{}),
        pguana.case("subtransaction rollback restores scope", testSubtransactionRollback, .{}),
        pguana.case("rejects wrong setting type", testWrongType, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "is not an integer",
            },
        }),
        pguana.case("unknown setting raises undefined_object", testUnknownSetting, .{
            .expect_error = .{
                .sqlstate = .undefined_object,
                .message_contains = "unrecognized configuration parameter",
            },
        }),
        pguana.case("unknown scoped setting raises undefined_object", testUnknownScopedSetting, .{
            .expect_error = .{
                .sqlstate = .undefined_object,
                .message_contains = "unrecognized configuration parameter",
            },
        }),
    },
});

fn testDefaults() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const snapshot = (try conn.queryOne([]const u8, "SELECT guc_snapshot()", .{})).?;
    try testing.expectEqualStrings("off|10|0.50|initial|off", snapshot);
    const limit = (try conn.queryOne(i32, "SELECT guc_limit()", .{})).?;
    try testing.expectEqual(@as(i32, 10), limit);
}

fn testSet() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SET pguana_gucs.enabled = on", .{});
    _ = try conn.exec("SET pguana_gucs.row_limit = 25", .{});
    _ = try conn.exec("SET pguana_gucs.ratio = 0.75", .{});
    _ = try conn.exec("SET pguana_gucs.display_label = 'changed'", .{});
    _ = try conn.exec("SET pguana_gucs.mode = 'on'", .{});
    const snapshot = (try conn.queryOne([]const u8, "SELECT guc_snapshot()", .{})).?;
    try testing.expectEqualStrings("on|25|0.75|changed|on", snapshot);
    const limit = (try conn.queryOne(i32, "SELECT guc_limit()", .{})).?;
    try testing.expectEqual(@as(i32, 25), limit);
}

fn queryWorkMem(conn: *pguana.Conn) !i32 {
    return (try conn.queryOne(
        i32,
        "SELECT setting::int FROM pg_settings WHERE name = 'work_mem'",
        .{},
    )).?;
}

fn testReadSettings() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const work_mem = try queryWorkMem(&conn);
    try testing.expectEqual(work_mem, try pguana.guc.get(i32, "work_mem"));
    const search_path = (try conn.queryOne(
        []const u8,
        "SELECT current_setting('search_path')",
        .{},
    )).?;
    try testing.expectEqualStrings(search_path, try pguana.guc.get([]const u8, "search_path"));
    const seqscan = (try conn.queryOne(
        bool,
        "SELECT current_setting('enable_seqscan')::boolean",
        .{},
    )).?;
    try testing.expectEqual(seqscan, try pguana.guc.get(bool, "enable_seqscan"));
    const page_cost = (try conn.queryOne(
        f64,
        "SELECT current_setting('random_page_cost')::float8",
        .{},
    )).?;
    try testing.expectEqual(page_cost, try pguana.guc.get(f64, "random_page_cost"));

    var scope: pguana.GucScope = .init();
    defer scope.end();
    try scope.set(bool, "enable_seqscan", !seqscan);
    try testing.expectEqual(!seqscan, try pguana.guc.get(bool, "enable_seqscan"));
    try scope.set(f64, "random_page_cost", 1.5);
    try testing.expectEqual(@as(f64, 1.5), try pguana.guc.get(f64, "random_page_cost"));
    scope.end();
    try testing.expectEqual(seqscan, try pguana.guc.get(bool, "enable_seqscan"));
    try testing.expectEqual(page_cost, try pguana.guc.get(f64, "random_page_cost"));
}

fn testSuperuser() !void {
    const before = try pguana.guc.get(i32, "log_min_duration_statement");
    {
        var scope: pguana.GucScope = .init();
        defer scope.end();
        try scope.set(i32, "log_min_duration_statement", 321);
        try testing.expectEqual(321, try pguana.guc.get(i32, "log_min_duration_statement"));
    }
    try testing.expectEqual(before, try pguana.guc.get(i32, "log_min_duration_statement"));
}

fn testWorkMemScopes() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const baseline = try queryWorkMem(&conn);
    try testing.expectEqual(baseline, try pguana.guc.get(i32, "work_mem"));

    var outer: pguana.GucScope = .init();
    defer outer.end();
    try outer.set(i32, "work_mem", baseline + 1024);
    try testing.expectEqual(baseline + 1024, try pguana.guc.get(i32, "work_mem"));
    try testing.expectEqual(baseline + 1024, try queryWorkMem(&conn));
    {
        var inner: pguana.GucScope = .init();
        defer inner.end();
        try inner.set(i32, "work_mem", baseline + 2048);
        try testing.expectEqual(baseline + 2048, try pguana.guc.get(i32, "work_mem"));
        try testing.expectEqual(baseline + 2048, try queryWorkMem(&conn));
    }
    try testing.expectEqual(baseline + 1024, try pguana.guc.get(i32, "work_mem"));
    try testing.expectEqual(baseline + 1024, try queryWorkMem(&conn));
    outer.end();
    try testing.expectEqual(baseline, try pguana.guc.get(i32, "work_mem"));
    try testing.expectEqual(baseline, try queryWorkMem(&conn));
}

fn testSearchPathScopes() !void {
    const baseline = try pguana.guc.get([]const u8, "search_path");
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE SCHEMA pguana_guc_one", .{});
    _ = try conn.exec("CREATE SCHEMA pguana_guc_two", .{});
    _ = try conn.exec("CREATE TABLE pguana_guc_one.probe (source text)", .{});
    _ = try conn.exec("CREATE TABLE pguana_guc_two.probe (source text)", .{});
    _ = try conn.exec("CREATE TABLE public.probe (source text)", .{});
    _ = try conn.exec("INSERT INTO pguana_guc_one.probe VALUES ('one')", .{});
    _ = try conn.exec("INSERT INTO pguana_guc_two.probe VALUES ('two')", .{});
    _ = try conn.exec("INSERT INTO public.probe VALUES ('public')", .{});
    try testing.expectEqualStrings(
        "public",
        (try conn.execRowsOne([]const u8, "SELECT source FROM probe", .{})).?,
    );

    var outer: pguana.GucScope = .init();
    defer outer.end();
    try outer.set([]const u8, "search_path", "pguana_guc_one, public");
    try testing.expectEqualStrings(
        "one",
        (try conn.execRowsOne([]const u8, "SELECT source FROM probe", .{})).?,
    );
    {
        var inner: pguana.GucScope = .init();
        defer inner.end();
        try inner.set([]const u8, "search_path", "pguana_guc_two, public");
        try testing.expectEqualStrings(
            "two",
            (try conn.execRowsOne([]const u8, "SELECT source FROM probe", .{})).?,
        );
    }
    try testing.expectEqualStrings(
        "one",
        (try conn.execRowsOne([]const u8, "SELECT source FROM probe", .{})).?,
    );
    outer.end();
    try testing.expectEqualStrings(
        "public",
        (try conn.execRowsOne([]const u8, "SELECT source FROM probe", .{})).?,
    );
    try testing.expectEqualStrings(baseline, try pguana.guc.get([]const u8, "search_path"));
}

fn failInsideScope() !void {
    var scope: pguana.GucScope = .init();
    defer scope.end();
    try scope.set(i32, "work_mem", 24 * 1024);
    return pguana.raise(.raise_exception, "unexpected failure inside scope", .{});
}

fn testUnexpectedErrorRestores() !void {
    const baseline = try pguana.guc.get(i32, "work_mem");
    try testing.expectError(error.PgError, failInsideScope());
    try testing.expectEqualStrings(
        "unexpected failure inside scope",
        pguana.currentError().message,
    );
    pguana.clearError();
    try testing.expectEqual(baseline, try pguana.guc.get(i32, "work_mem"));
}

const FailScopedSet = struct {
    kilobytes: i32,

    pub fn call(self: FailScopedSet) !void {
        var inner: pguana.GucScope = .init();
        defer inner.end();
        try inner.set(i32, "work_mem", self.kilobytes);
        return pguana.raise(.raise_exception, "subtransaction set failed", .{});
    }
};

fn testSubtransactionRollback() !void {
    const baseline = try pguana.guc.get(i32, "work_mem");
    var outer: pguana.GucScope = .init();
    defer outer.end();
    try outer.set(i32, "work_mem", baseline + 1024);
    const failed = pguana.subtransaction(FailScopedSet{ .kilobytes = baseline + 2048 });
    try testing.expectError(error.PgError, failed);
    pguana.clearError();
    try testing.expectEqual(baseline + 1024, try pguana.guc.get(i32, "work_mem"));
    outer.end();
    try testing.expectEqual(baseline, try pguana.guc.get(i32, "work_mem"));
}

fn testWrongType() !void {
    _ = try pguana.guc.get(i32, "search_path");
}

fn testUnknownSetting() !void {
    _ = try pguana.guc.get(i32, "pguana_gucs.no_such_setting");
}

fn testUnknownScopedSetting() !void {
    var scope: pguana.GucScope = .init();
    defer scope.end();
    try scope.set(i32, "no_such_setting", 1024);
}

fn testFinish() !void {
    const before = try pguana.guc.get(bool, "enable_sort");
    var outer: pguana.GucScope = .init();
    defer outer.end();
    try outer.set(i32, "statement_timeout", 0);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var inner: pguana.GucScope = .init();
    defer inner.end();
    try inner.set(bool, "enable_sort", !before);
    _ = try conn.exec("SET LOCAL statement_timeout = '42s'", .{});
    try testing.expectEqual(!before, try pguana.guc.get(bool, "enable_sort"));
    try inner.finish();
    try testing.expectEqual(before, try pguana.guc.get(bool, "enable_sort"));
    try testing.expectEqual(42000, try pguana.guc.get(i32, "statement_timeout"));
}

fn testOptionalTuning() !void {
    const before = try pguana.guc.get(i32, "work_mem");
    var scope: pguana.GucScope = .init();
    defer scope.end();
    try testing.expect(!try scope.trySet(i32, "work_mem", -1));
    try testing.expectEqual(before, try pguana.guc.get(i32, "work_mem"));
    try testing.expect(try scope.trySet(i32, "work_mem", 8192));
    try testing.expectEqual(8192, try pguana.guc.get(i32, "work_mem"));
    scope.end();
    try testing.expectEqual(before, try pguana.guc.get(i32, "work_mem"));
}

fn testSetAfterSave() !void {
    var outer: pguana.GucScope = .init();
    defer outer.end();
    try outer.set(i32, "work_mem", 4096);
    var inner: pguana.GucScope = .init();
    defer inner.end();
    try inner.set(i32, "work_mem", 8192);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SET work_mem = '12MB'", .{});
    try inner.finish();
    try testing.expectEqual(12288, try pguana.guc.get(i32, "work_mem"));
}
