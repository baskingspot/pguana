//! The guard: call a PostgreSQL C function with a PostgreSQL exception
//! frame around it, so an `ereport(ERROR)` longjmp comes back as
//! `error.PgError` and the caller's Zig frames unwind normally.

const std = @import("std");

const err = @import("err.zig");
const shim = @import("shim.zig");

pub fn call(
    comptime f: anytype,
    args: std.meta.ArgsTuple(@TypeOf(f)),
) err.Error!@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const Fn = @TypeOf(f);
    const ret = @typeInfo(Fn).@"fn".return_type.?;
    const Args = std.meta.ArgsTuple(Fn);
    const Ctx = struct {
        args: Args,
        result: ret,
    };
    var ctx: Ctx = .{
        .args = args,
        .result = if (ret == void) {} else undefined,
    };
    const Thunk = struct {
        fn run(p: *anyopaque) callconv(.c) c_int {
            const c: *Ctx = @ptrCast(@alignCast(p));
            if (ret == void) {
                @call(.auto, f, c.args);
            } else {
                c.result = @call(.auto, f, c.args);
            }
            return 0;
        }
    };
    if (shim.pguana_try(Thunk.run, &ctx) != 0) return error.PgError;
    return ctx.result;
}
