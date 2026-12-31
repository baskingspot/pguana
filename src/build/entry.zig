const std = @import("std");

const pguana = @import("pguana");
const user = @import("user");

pub const panic = std.debug.FullPanic(pguana.panic);
pub const std_options: std.Options = pguana.log.std_options;

comptime {
    user.extension.exportAll();
}
