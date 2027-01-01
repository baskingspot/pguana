//! GUCs: typed custom GUC declarations and typed access to existing
//! PostgreSQL settings. Declare a custom GUC as a type and put it in the
//! manifest's `.gucs`; the generated `_PG_init` registers it before the
//! manifest's `.init` runs. Read existing settings by name with `get`, and
//! override them for a lexical scope with `Scope`.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const c = @import("pguana_c");

const cstrings = @import("cstr.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const shim = @import("shim.zig");

/// The GUC context, matching PostgreSQL's `GucContext`.
pub const Context = enum(c.GucContext) {
    internal = c.PGC_INTERNAL,
    postmaster = c.PGC_POSTMASTER,
    sighup = c.PGC_SIGHUP,
    su_backend = c.PGC_SU_BACKEND,
    backend = c.PGC_BACKEND,
    suset = c.PGC_SUSET,
    userset = c.PGC_USERSET,
};

fn cstr(comptime s: []const u8) [*:0]const u8 {
    comptime {
        const buf = s ++ "\x00";
        return buf[0..s.len :0].ptr;
    }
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

        const name = cstr(options.name);
        const short = cstr(options.short);
        const long = cstr(options.long);

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomBoolVariable(
                name,
                short,
                long,
                &storage,
                options.default,
                @backingInt(options.context),
                options.flags,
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

        var storage: c_int = options.default;
        var defined: bool = false;

        const name = cstr(options.name);
        const short = cstr(options.short);
        const long = cstr(options.long);

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomIntVariable(
                name,
                short,
                long,
                &storage,
                options.default,
                options.min,
                options.max,
                @backingInt(options.context),
                options.flags,
                null,
                null,
                null,
            );
        }

        pub fn isDefined() bool {
            return defined;
        }

        pub fn get() i32 {
            return storage;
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

        const name = cstr(options.name);
        const short = cstr(options.short);
        const long = cstr(options.long);

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomRealVariable(
                name,
                short,
                long,
                &storage,
                options.default,
                options.min,
                options.max,
                @backingInt(options.context),
                options.flags,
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

        const name = cstr(options.name);
        const short = cstr(options.short);
        const long = cstr(options.long);
        const default = cstr(options.default);

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomStringVariable(
                name,
                short,
                long,
                &storage,
                default,
                @backingInt(options.context),
                options.flags,
                null,
                null,
                null,
            );
        }

        pub fn isDefined() bool {
            return defined;
        }

        /// The current value. Borrows PostgreSQL's GUC storage until the
        /// setting changes or the backend exits.
        pub fn get() []const u8 {
            if (!defined or storage == null) return options.default;
            return mem.span(@as([*:0]const u8, @ptrCast(storage)));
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

        const name = cstr(options.name);
        const short = cstr(options.short);
        const long = cstr(options.long);

        pub fn define() void {
            if (defined) return;
            defined = true;
            c.DefineCustomEnumVariable(
                name,
                short,
                long,
                &storage,
                @backingInt(options.default),
                @ptrCast(&entries),
                @backingInt(options.context),
                options.flags,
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

/// The source of a proposed GUC value, matching PostgreSQL's `GucSource`.
/// Check hooks can run for non-interactive sources, including outside a
/// transaction.
pub const Source = enum(c.GucSource) {
    default = c.PGC_S_DEFAULT,
    dynamic_default = c.PGC_S_DYNAMIC_DEFAULT,
    env_var = c.PGC_S_ENV_VAR,
    file = c.PGC_S_FILE,
    argv = c.PGC_S_ARGV,
    global = c.PGC_S_GLOBAL,
    database = c.PGC_S_DATABASE,
    user = c.PGC_S_USER,
    database_user = c.PGC_S_DATABASE_USER,
    client = c.PGC_S_CLIENT,
    override = c.PGC_S_OVERRIDE,
    interactive = c.PGC_S_INTERACTIVE,
    @"test" = c.PGC_S_TEST,
    session = c.PGC_S_SESSION,
    _,

    /// True when the source is interactive (`PGC_S_INTERACTIVE` or later),
    /// matching PostgreSQL's check-hook guidance.
    pub fn isInteractive(self: Source) bool {
        return @backingInt(self) >= @backingInt(Source.interactive);
    }
};

/// Diagnostics for a rejected string GUC value. PostgreSQL fills omitted
/// fields with its generic invalid-value message.
// ast-grep-ignore: public-struct-field-default -- rejection bag for pguana.guc.checkString
pub const Rejection = struct {
    code: err.SqlState = .invalid_parameter_value,
    message: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    hint: ?[]const u8 = null,
};

/// The result of a typed string GUC check handler.
pub const CheckResult = union(enum) {
    /// Accept the value as is.
    accept,
    /// Replace the value with a normalized value. The wrapper copies it into
    /// GUC-managed storage before freeing the previous value.
    replace: []const u8,
    /// Reject the value with PostgreSQL check-hook diagnostics.
    reject: Rejection,
};

// ziglint-ignore: Z005 -- the public API name is pguana.guc.checkString
/// Declare a check hook for an existing PostgreSQL string GUC.
///
/// Call `install()` from `_PG_init` or the manifest `.init` function. The
/// wrapper captures and chains to the check hook that was installed before it.
/// `handler` has signature `fn (?[]const u8, Source) CheckResult` and runs once
/// on the proposed value before the previous hook.
///
/// A `.reject` result returns false immediately with its diagnostics and does
/// not run the previous hook. `.accept` and `.replace` call the previous hook
/// exactly once with the resulting value and return its result; its diagnostics
/// and `extra` pointer pass through untouched. A `.replace` copies the
/// replacement into GUC-managed storage with `guc_malloc` before freeing the
/// old value with `guc_free`, and only after that allocation succeeds. A NUL
/// byte in a replacement is rejected.
///
/// Validation covers the proposed value, not values the previous hook
/// normalizes afterward. Never return a slice of a local buffer.
/// Do not set other parameters here. Nested checks share diagnostic state.
/// RESET can restore a saved value without a new check.
///
/// A null value is possible for a string GUC whose boot value is null.
/// Check hooks can run outside a transaction and without assigning the value,
/// so a handler must not assume an assignment and must not raise PostgreSQL
/// errors. Result slices must stay valid until the wrapper returns.
pub fn checkString(
    comptime name: []const u8,
    comptime handler: fn (?[]const u8, Source) CheckResult,
) type {
    if (mem.findScalar(u8, name, 0) != null) {
        @compileError("pguana: GUC name must not contain a NUL byte");
    }

    return struct {
        pub const guc_name = name;

        const name_z = cstr(name);
        var previous: c.GucStringCheckHook = null;
        var installed: bool = false;

        pub fn isInstalled() bool {
            return installed;
        }

        pub fn install() err.Error!void {
            if (installed) return;
            var record: ?*anyopaque = null;
            const Lookup = enum(c_int) {
                missing = 0,
                not_string = 1,
                placeholder = 2,
                found = 3,
            };
            const status: Lookup = @fromBackingInt(
                try guard.call(shim.pguana_guc_string_lookup, .{ name_z, &record }),
            );
            switch (status) {
                .missing => return err.raiseFmt(
                    .undefined_object,
                    "unrecognized configuration parameter \"{s}\"",
                    .{name},
                ),
                .not_string => return err.raiseFmt(
                    .datatype_mismatch,
                    "parameter \"{s}\" is not a string",
                    .{name},
                ),
                .placeholder => return err.raiseFmt(
                    .feature_not_supported,
                    "parameter \"{s}\" is only a placeholder",
                    .{name},
                ),
                .found => {},
            }
            const rec = record orelse {
                return err.raise(.internal_error, "GUC lookup returned no record", .{});
            };
            previous = shim.pguana_guc_string_get_check_hook(rec);
            const hook: c.GucStringCheckHook = @ptrCast(&wrapper);
            try guard.call(shim.pguana_guc_string_set_check_hook, .{ rec, hook });
            installed = true;
        }

        fn wrapper(
            newval: *?[*:0]u8,
            extra: *?*anyopaque,
            source_raw: c.GucSource,
        ) callconv(.c) bool {
            const source: Source = @fromBackingInt(source_raw);
            const current = currentValue(newval);
            switch (handler(current, source)) {
                .accept => {},
                .replace => |replacement| {
                    if (containsNul(replacement)) {
                        applyRejection(.{
                            .message = "GUC check hook returned a value with a NUL byte",
                        });
                        return false;
                    }
                    if (!sameValue(current, replacement) and !replaceValue(newval, replacement)) {
                        applyRejection(.{ .code = .out_of_memory, .message = "out of memory" });
                        return false;
                    }
                },
                .reject => |rejection| {
                    applyRejection(rejection);
                    return false;
                },
            }
            if (previous) |hook| {
                return hook(@ptrCast(newval), @ptrCast(extra), source_raw);
            }
            return true;
        }
    };
}

fn applyRejection(rejection: Rejection) void {
    shim.pguana_guc_check_diagnostic(
        @backingInt(rejection.code),
        if (rejection.message) |text| text.ptr else null,
        if (rejection.message) |text| text.len else 0,
        if (rejection.detail) |text| text.ptr else null,
        if (rejection.detail) |text| text.len else 0,
        if (rejection.hint) |text| text.ptr else null,
        if (rejection.hint) |text| text.len else 0,
    );
}

fn currentValue(newval: *const ?[*:0]u8) ?[]const u8 {
    const ptr = newval.* orelse return null;
    return mem.span(ptr);
}

fn sameValue(current: ?[]const u8, replacement: []const u8) bool {
    const text = current orelse return false;
    return mem.eql(u8, text, replacement);
}

fn containsNul(text: []const u8) bool {
    return mem.findScalar(u8, text, 0) != null;
}

fn replaceValue(newval: *?[*:0]u8, replacement: []const u8) bool {
    const copy = shim.pguana_guc_dup_string(replacement.ptr, replacement.len) orelse return false;
    if (newval.*) |old| shim.pguana_guc_free(@ptrCast(old));
    newval.* = copy;
    return true;
}

const z_stack_len = 256;

fn settingZ(text: []const u8, buf: *[z_stack_len]u8, what: []const u8) err.Error![:0]u8 {
    if (mem.findScalar(u8, text, 0) != null) {
        return err.raiseFmt(.invalid_parameter_value, "{s} contains a NUL byte", .{what});
    }
    if (cstrings.print(buf, text)) |z| {
        return z;
    } else |_| {}
    return palloc.allocator.dupeSentinel(u8, text, 0);
}

fn releaseSettingZ(text: []const u8, z: [:0]u8) void {
    if (text.len < z_stack_len) return;
    if (guard.isPoisoned() or guard.cancelPending()) return;
    palloc.allocator.free(z);
}

fn typeMismatch(name: []const u8, expected: []const u8) err.Error {
    return err.raiseFmt(
        .datatype_mismatch,
        "parameter \"{s}\" is not {s}",
        .{ name, expected },
    );
}

/// Read an existing PostgreSQL setting by name as a Zig value.
///
/// `T` is `bool`, `i32`, `f64`, or `[]const u8`. Numeric settings are returned
/// in PostgreSQL's base unit: `work_mem` in kilobytes, `statement_timeout` in
/// milliseconds. A string result is allocated in the current memory context
/// and is valid until that context resets.
///
/// An unknown name raises PostgreSQL's `undefined_object` (42704) error, and
/// PostgreSQL's privilege checks apply. A value that does not parse as `T`
/// raises `datatype_mismatch` (42804).
pub fn get(comptime T: type, name: []const u8) err.Error!T {
    var buf: [z_stack_len]u8 = undefined;
    const z = try settingZ(name, &buf, "setting name");
    defer releaseSettingZ(name, z);
    const raw = try guard.call(c.GetConfigOptionByName, .{ z.ptr, null, false });
    const text: [*:0]u8 = @ptrCast(raw orelse return err.raise(
        .undefined_object,
        "unknown configuration parameter",
        .{},
    ));
    if (T == []const u8) return mem.span(text);
    // ShowGUCOption returns a palloc'd copy, not a tracked Zig allocation.
    defer c.pfree(text);
    var result: T = undefined;
    if (T == bool) {
        if (!c.parse_bool(text, &result)) return typeMismatch(name, "a boolean");
    } else if (T == i32 or T == f64) {
        const flags = try guard.call(c.GetConfigOptionFlags, .{ z.ptr, false });
        if (T == i32) {
            if (!c.parse_int(text, &result, flags, null)) return typeMismatch(name, "an integer");
        } else {
            if (!c.parse_real(text, &result, flags, null)) return typeMismatch(name, "a real");
        }
    } else {
        @compileError("guc.get supports bool, i32, f64, or []const u8, got " ++ @typeName(T));
    }
    return result;
}

/// A nested GUC level for overriding existing PostgreSQL settings.
///
/// `init` enters a PostgreSQL GUC nest level. `set` applies values with
/// `GUC_ACTION_SAVE`, so PostgreSQL remembers each prior value on its GUC
/// stack. `end` restores every change made at this level with
/// `AtEOXact_GUC(false, level)`, matching PostgreSQL's own transient GUC
/// overrides. End scopes in reverse creation order; `defer scope.end()` is the
/// normal shape, and `end` is idempotent.
///
/// A scope must be used inside a transaction, such as a SQL function call or
/// an in-backend test. An error unwinding through the Zig `defer` restores the
/// settings before the caller sees it. A rolled-back subtransaction restores
/// changes made within that subtransaction without disturbing an enclosing
/// scope.
pub const Scope = struct {
    level: i32,

    /// Enter a nested GUC level. Call `end` to leave it.
    pub fn init() Scope {
        const level: c_int = c.NewGUCNestLevel();
        return .{ .level = @intCast(level) };
    }

    /// Restore the settings changed in this scope and leave its GUC level.
    pub fn end(self: *Scope) void {
        if (self.level == 0) return;
        const level = self.level;
        self.level = 0;
        const nest_level: c_int = @intCast(level);
        // This is PostgreSQL's abort-path restore, so it cannot raise.
        c.AtEOXact_GUC(false, nest_level);
    }

    /// End this level as a successful Postgres function call. Restore saved
    /// overrides, but let ordinary SET and SET LOCAL follow transaction rules.
    /// This does not commit a transaction. Keep defer scope.end() for errors.
    pub fn finish(self: *Scope) err.Error!void {
        if (self.level == 0) return;
        const level = self.level;
        self.level = 0;
        // On ERROR, the enclosing transaction abort unwinds outstanding levels.
        try guard.call(c.AtEOXact_GUC, .{ true, level });
    }

    /// Override an existing PostgreSQL setting for the rest of this scope.
    /// Apply overrides before ordinary SQL changes to the same setting at
    /// this level. Start a nested scope for an override after SQL.
    ///
    /// `T` is `bool`, `i32`, `f64`, or `[]const u8`. Numeric values use the
    /// setting's base unit, as with `get`. String values are copied during the
    /// call, so the caller keeps ownership. Unknown names and invalid values
    /// raise PostgreSQL's errors, with the same SQLSTATE a `SET` command
    /// would report.
    pub fn set(self: *Scope, comptime T: type, name: []const u8, value: T) err.Error!void {
        if (!try self.apply(T, name, value, .required)) {
            return err.raiseFmt(
                .invalid_parameter_value,
                "parameter \"{s}\" was not applied",
                .{name},
            );
        }
    }

    /// Request an optional tuning change with PostgreSQL's USERSET context
    /// and WARNING level. False means the value was not applied. An ERROR
    /// from a hook, or cancellation, still propagates. Never use this for
    /// settings that correctness depends on.
    pub fn trySet(self: *Scope, comptime T: type, name: []const u8, value: T) err.Error!bool {
        return self.apply(T, name, value, .optional);
    }

    const Policy = enum { required, optional };

    fn apply(
        self: *Scope,
        comptime T: type,
        name: []const u8,
        value: T,
        comptime policy: Policy,
    ) err.Error!bool {
        if (self.level == 0) {
            return err.raise(.object_not_in_prerequisite_state, "GUC scope has ended", .{});
        }
        var buf: [z_stack_len]u8 = undefined;
        const text: []const u8 = switch (T) {
            bool => if (value) "on" else "off",
            i32, f64 => mem.printSentinel(&buf, "{d}", .{value}, 0) catch {
                return err.raise(.invalid_parameter_value, "setting value is too long", .{});
            },
            []const u8 => value,
            else => @compileError("GucScope supports bool, i32, f64, or []const u8"),
        };
        return setRaw(name, text, policy);
    }
};

fn setRaw(name: []const u8, value: []const u8, comptime policy: Scope.Policy) err.Error!bool {
    var name_buf: [z_stack_len]u8 = undefined;
    var value_buf: [z_stack_len]u8 = undefined;
    const name_z = try settingZ(name, &name_buf, "setting name");
    defer releaseSettingZ(name, name_z);
    const value_z = try settingZ(value, &value_buf, "setting value");
    defer releaseSettingZ(value, value_z);

    const elevated = policy == .required and try guard.call(c.superuser, .{});
    const context: c.GucContext = if (elevated) c.PGC_SUSET else c.PGC_USERSET;
    const source: c.GucSource = @intCast(c.PGC_S_SESSION);
    const action: c.GucAction = @intCast(c.GUC_ACTION_SAVE);
    const result = try guard.call(c.set_config_option, .{
        name_z.ptr,
        value_z.ptr,
        context,
        source,
        action,
        true,
        if (policy == .optional) c.WARNING else 0,
        false,
    });
    return result == 1;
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

test "GUC sources classify interactive values" {
    try testing.expect(Source.session.isInteractive());
    try testing.expect(Source.@"test".isInteractive());
    try testing.expect(!Source.file.isInteractive());
    try testing.expect(!Source.default.isInteractive());
}
