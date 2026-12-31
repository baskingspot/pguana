const std = @import("std");

const pguana = @import("pguana");
const user = @import("user");

pub const panic = std.debug.FullPanic(pguana.panic);

comptime {
    user.extension.exportAll();
}
