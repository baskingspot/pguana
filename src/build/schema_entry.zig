const std = @import("std");
const Io = std.Io;
const options = @import("build_options");

const user = @import("user");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try user.extension.writeSchema(w);
    if (options.emit_tests and @hasDecl(user, "tests")) {
        try user.tests.writeSchema(w);
    }
    const sql = aw.written();

    if (args.len >= 2) {
        try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = sql });
    } else {
        var buf: [4096]u8 = undefined;
        var fw: Io.File.Writer = .init(.stdout(), init.io, &buf);
        try fw.interface.writeAll(sql);
        try fw.interface.flush();
    }

    if (options.emit_tests and args.len >= 3) {
        var cw: Io.Writer.Allocating = .init(arena);
        if (@hasDecl(user, "tests")) {
            try user.tests.writeConf(&cw.writer);
        }
        try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = cw.written() });
    }
}
