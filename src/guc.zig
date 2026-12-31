//! Typed custom GUC declarations. Declare a GUC as a type, put it in the
//! manifest's `.gucs`, and the generated `_PG_init` registers it before the
//! manifest's `.init` runs.

const std = @import("std");
const testing = std.testing;

const c = @import("pguana_c");

/// The GUC context, matching PostgreSQL's `GucContext`.
pub const Context = enum {
    internal,
    postmaster,
    sighup,
    su_backend,
    backend,
    suset,
    userset,

    fn cValue(self: Context) c.GucContext {
        return switch (self) {
            .internal => @intCast(c.PGC_INTERNAL),
            .postmaster => @intCast(c.PGC_POSTMASTER),
            .sighup => @intCast(c.PGC_SIGHUP),
            .su_backend => @intCast(c.PGC_SU_BACKEND),
            .backend => @intCast(c.PGC_BACKEND),
            .suset => @intCast(c.PGC_SUSET),
            .userset => @intCast(c.PGC_USERSET),
        };
    }
};

fn cstr(comptime s: []const u8) [*:0]const u8 {
    const buf = comptime s ++ "\x00";
    return buf[0..s.len :0].ptr;
}

// ast-grep-ignore: public-struct-field-default -- options bag for pguana.guc.boolean
pub const BoolOptions = struct {
    name: []const u8,
    short: []const u8,
    long: []const u8 = "",
    default: bool = false,
    context: Context = .userset,
    flags: u32 = 0,
};

// ziglint-ignore: Z005 -- the public API name is pguana.guc.boolean
/// Declare a boolean GUC. The returned type has `define()`, `get()`, and
/// `isDefined()`; `get()` is the current backend value.
pub fn boolean(comptime options: BoolOptions) type {
    return struct {
        pub const guc_name = options.name;

        var storage: bool = options.default;
        var defined: bool = false;

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomBoolVariable(
                comptime cstr(options.name),
                comptime cstr(options.short),
                comptime cstr(options.long),
                &storage,
                options.default,
                comptime options.context.cValue(),
                @intCast(options.flags),
                null,
                null,
                null,
            );
        }

        pub fn isDefined() bool {
            return defined;
        }

        pub fn get() bool {
            return storage;
        }
    };
}

// ast-grep-ignore: public-struct-field-default -- options bag for pguana.guc.integer
pub const IntOptions = struct {
    name: []const u8,
    short: []const u8,
    long: []const u8 = "",
    min: i32,
    max: i32,
    default: i32 = 0,
    context: Context = .userset,
    flags: u32 = 0,
};

// ziglint-ignore: Z005 -- the public API name is pguana.guc.integer
/// Declare an integer GUC. `min` and `max` are the accepted bounds.
pub fn integer(comptime options: IntOptions) type {
    if (options.min > options.max) {
        @compileError("pguana: GUC .min must not exceed .max");
    }
    if (options.default < options.min or options.default > options.max) {
        @compileError("pguana: GUC .default must be within .min and .max");
    }
    return struct {
        pub const guc_name = options.name;

        var storage: c_int = @intCast(options.default);
        var defined: bool = false;

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomIntVariable(
                comptime cstr(options.name),
                comptime cstr(options.short),
                comptime cstr(options.long),
                &storage,
                @intCast(options.default),
                @intCast(options.min),
                @intCast(options.max),
                comptime options.context.cValue(),
                @intCast(options.flags),
                null,
                null,
                null,
            );
        }

        pub fn isDefined() bool {
            return defined;
        }

        pub fn get() i32 {
            return @intCast(storage);
        }
    };
}

// ast-grep-ignore: public-struct-field-default -- options bag for pguana.guc.real
pub const RealOptions = struct {
    name: []const u8,
    short: []const u8,
    long: []const u8 = "",
    min: f64,
    max: f64,
    default: f64 = 0,
    context: Context = .userset,
    flags: u32 = 0,
};

// ziglint-ignore: Z005 -- the public API name is pguana.guc.real
/// Declare a real-valued GUC. `min` and `max` are the accepted bounds.
pub fn real(comptime options: RealOptions) type {
    if (!(options.min <= options.max)) {
        @compileError("pguana: GUC .min must not exceed .max");
    }
    if (!(options.min <= options.default and options.default <= options.max)) {
        @compileError("pguana: GUC .default must be within .min and .max");
    }
    return struct {
        pub const guc_name = options.name;

        var storage: f64 = options.default;
        var defined: bool = false;

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomRealVariable(
                comptime cstr(options.name),
                comptime cstr(options.short),
                comptime cstr(options.long),
                &storage,
                options.default,
                options.min,
                options.max,
                comptime options.context.cValue(),
                @intCast(options.flags),
                null,
                null,
                null,
            );
        }

        pub fn isDefined() bool {
            return defined;
        }

        pub fn get() f64 {
            return storage;
        }
    };
}

// ast-grep-ignore: public-struct-field-default -- options bag for pguana.guc.string
pub const StringOptions = struct {
    name: []const u8,
    short: []const u8,
    long: []const u8 = "",
    default: []const u8 = "",
    context: Context = .userset,
    flags: u32 = 0,
};

// ziglint-ignore: Z005 -- the public API name is pguana.guc.string
/// Declare a string GUC. `get()` borrows the current value from PostgreSQL
/// and is valid until the setting changes.
pub fn string(comptime options: StringOptions) type {
    return struct {
        pub const guc_name = options.name;

        const string_slot = @typeInfo(@TypeOf(c.DefineCustomStringVariable)).@"fn".param_types[3].?;
        var storage: @typeInfo(string_slot).pointer.child = null;
        var defined: bool = false;

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomStringVariable(
                comptime cstr(options.name),
                comptime cstr(options.short),
                comptime cstr(options.long),
                &storage,
                comptime cstr(options.default),
                comptime options.context.cValue(),
                @intCast(options.flags),
                null,
                null,
                null,
            );
        }

        pub fn isDefined() bool {
            return defined;
        }

        pub fn get() []const u8 {
            if (!defined or storage == null) return options.default;
            return std.mem.span(@as([*:0]const u8, @ptrCast(storage)));
        }
    };
}

/// Options for `pguana.guc.enumType`. `values` lists the accepted tags; the
/// tag names are the SQL values, matching pgrx's `PostgresGucEnum`.
pub fn EnumOptions(comptime T: type) type {
    // ast-grep-ignore: public-struct-field-default -- options bag for pguana.guc.enumType
    return struct {
        name: []const u8,
        short: []const u8,
        long: []const u8 = "",
        values: []const T,
        default: T,
        context: Context = .userset,
        flags: u32 = 0,
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.guc.enumType
/// Declare an enum GUC. The Zig tag names are the SQL setting values.
pub fn enumType(comptime T: type, comptime options: EnumOptions(T)) type {
    if (@typeInfo(T) != .@"enum") {
        @compileError("pguana: guc.enumType needs an enum type, got " ++ @typeName(T));
    }
    if (options.values.len == 0) {
        @compileError("pguana: guc.enumType needs at least one value");
    }
    var has_default = false;
    for (options.values) |v| {
        if (v == options.default) has_default = true;
    }
    if (!has_default) {
        @compileError("pguana: GUC .default is not in .values");
    }

    return struct {
        pub const guc_name = options.name;

        const entries: [options.values.len + 1]c.struct_config_enum_entry = blk: {
            var arr: [options.values.len + 1]c.struct_config_enum_entry = undefined;
            for (options.values, 0..) |v, i| {
                arr[i] = .{
                    .name = cstr(@tagName(v)),
                    .val = @backingInt(v),
                    .hidden = false,
                };
            }
            arr[options.values.len] = .{ .name = null, .val = 0, .hidden = false };
            break :blk arr;
        };

        var storage: c_int = @backingInt(options.default);
        var defined: bool = false;

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomEnumVariable(
                comptime cstr(options.name),
                comptime cstr(options.short),
                comptime cstr(options.long),
                &storage,
                @backingInt(options.default),
                @ptrCast(&entries),
                comptime options.context.cValue(),
                @intCast(options.flags),
                null,
                null,
                null,
            );
        }

        pub fn isDefined() bool {
            return defined;
        }

        pub fn get() T {
            return @fromBackingInt(@intCast(storage));
        }
    };
}

test "boolean GUC defaults to the declared value" {
    const g = boolean(.{
        .name = "pguana_test.flag",
        .short = "test flag",
        .default = true,
    });
    try testing.expectEqualStrings("pguana_test.flag", g.guc_name);
    try testing.expect(g.get());
    try testing.expect(!g.isDefined());
}

test "integer and real GUCs keep declared defaults" {
    const i = integer(.{
        .name = "pguana_test.count",
        .short = "test count",
        .min = 0,
        .max = 10,
        .default = 3,
    });
    try testing.expectEqual(@as(i32, 3), i.get());
    const r = real(.{
        .name = "pguana_test.ratio",
        .short = "test ratio",
        .min = 0,
        .max = 1,
        .default = 0.5,
    });
    try testing.expectEqual(@as(f64, 0.5), r.get());
}

test "enum GUC maps its declared tags" {
    const Mode = enum { off, warn, on };
    const g = enumType(Mode, .{
        .name = "pguana_test.mode",
        .short = "test mode",
        .values = &.{ .off, .warn, .on },
        .default = .warn,
    });
    try testing.expectEqual(Mode.warn, g.get());
}
