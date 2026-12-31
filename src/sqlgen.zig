//! Comptime SQL text helpers shared by the manifest and the test schema.

/// A single-quoted SQL string literal.
pub fn quoteString(comptime s: []const u8) []const u8 {
    return comptime quote(s, '\'');
}

/// A double-quoted SQL identifier.
pub fn quoteIdent(comptime s: []const u8) []const u8 {
    return comptime quote(s, '"');
}

fn quote(comptime s: []const u8, comptime q: u8) []const u8 {
    comptime {
        var out: [s.len * 2 + 2]u8 = undefined;
        var len: usize = 0;
        out[len] = q;
        len += 1;
        for (s) |c| {
            out[len] = c;
            len += 1;
            if (c == q) {
                out[len] = q;
                len += 1;
            }
        }
        out[len] = q;
        len += 1;
        const frozen = out;
        return frozen[0..len];
    }
}
