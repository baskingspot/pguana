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

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("guc defaults are visible", testDefaults, .{}),
        pguana.case("set changes guc values", testSet, .{}),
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
