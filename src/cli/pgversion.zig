//! PostgreSQL version parsing shared by the build helper and the CLI.

const std = @import("std");
const ascii = std.ascii;

pub const min_major: u32 = 18;
pub const max_major: u32 = 19;

/// The message used when pg_config reports an unsupported major. The build
/// helper and the CLI both prefix it with `pguana: `.
pub const unsupported_format = "supports PostgreSQL 18 and 19; `{s}` reports {s}";

/// The first run of digits in the version text, such as the 18 in
/// "PostgreSQL 18.7".
pub fn parseMajor(version: []const u8) ?u32 {
    var start: ?usize = null;
    for (version, 0..) |byte, index| {
        if (ascii.isDigit(byte)) {
            if (start == null) start = index;
        } else if (start) |first| {
            return std.fmt.parseInt(u32, version[first..index], 10) catch null;
        }
    }
    if (start) |first| {
        return std.fmt.parseInt(u32, version[first..], 10) catch null;
    }
    return null;
}
