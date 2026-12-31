//! Comptime SQL text helpers shared by the manifest and the test schema.

const std = @import("std");

/// A single-quoted SQL string literal.
pub fn quoteString(comptime s: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "'";
        for (s) |c| {
            if (c == '\'') {
                out = out ++ "''";
            } else {
                out = out ++ std.fmt.comptimePrint("{c}", .{c});
            }
        }
        break :blk out ++ "'";
    };
}

/// A double-quoted SQL identifier.
pub fn quoteIdent(comptime s: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "\"";
        for (s) |c| {
            if (c == '"') {
                out = out ++ "\"\"";
            } else {
                out = out ++ std.fmt.comptimePrint("{c}", .{c});
            }
        }
        break :blk out ++ "\"";
    };
}
