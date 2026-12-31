//! Comptime SQL text helpers shared by the manifest and the test schema.

const std = @import("std");
const fmt = std.fmt;

/// A single-quoted SQL string literal.
pub fn quoteString(comptime s: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var out: []const u8 = "'";
        for (s) |c| {
            if (c == '\'') {
                out = out ++ "''";
            } else {
                out = fmt.comptimePrint("{s}{c}", .{ out, c });
            }
        }
        break :blk out ++ "'";
    };
}

/// A double-quoted SQL identifier.
pub fn quoteIdent(comptime s: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var out: []const u8 = "\"";
        for (s) |c| {
            if (c == '"') {
                out = out ++ "\"\"";
            } else {
                out = fmt.comptimePrint("{s}{c}", .{ out, c });
            }
        }
        break :blk out ++ "\"";
    };
}
