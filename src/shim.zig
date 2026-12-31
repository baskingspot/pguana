//! Declarations for the C shim (src/shim.c). The shim wraps the PostgreSQL
//! macros and varargs functions that cannot be reached from Zig directly.

const raw = @import("pguana_raw");

pub const Thunk = *const fn (*anyopaque) callconv(.c) c_int;

pub extern fn pguana_magic() *const raw.Pg_magic_struct;
pub extern fn pguana_finfo() *const raw.Pg_finfo_record;

pub extern fn pguana_arg_value(fcinfo: raw.FunctionCallInfo, i: c_int) raw.Datum;
pub extern fn pguana_arg_isnull(fcinfo: raw.FunctionCallInfo, i: c_int) bool;
pub extern fn pguana_set_isnull(fcinfo: raw.FunctionCallInfo, isnull: bool) void;

pub extern fn pguana_text_bytes(d: raw.Datum, out: *[*]const u8) c_int;
pub extern fn pguana_make_text(data: [*]const u8, len: c_int) raw.Datum;
pub extern fn pguana_bytea_bytes(d: raw.Datum, out: *[*]const u8) c_int;
pub extern fn pguana_make_bytea(data: [*]const u8, len: c_int) raw.Datum;

pub extern fn pguana_arg_cstring_bytes(
    fcinfo: raw.FunctionCallInfo,
    i: c_int,
    out: *[*]const u8,
) c_int;
pub extern fn pguana_arg_stringinfo_bytes(
    fcinfo: raw.FunctionCallInfo,
    i: c_int,
    out: *[*]const u8,
) c_int;
pub extern fn pguana_make_cstring(data: [*]const u8, len: c_int) raw.Datum;

pub extern fn pguana_uuid_get(d: raw.Datum, out: *[16]u8) void;
pub extern fn pguana_uuid_make(bytes: *const [16]u8) raw.Datum;
pub extern fn pguana_interval_get(
    d: raw.Datum,
    time: *i64,
    day: *i32,
    month: *i32,
) void;
pub extern fn pguana_interval_make(time: i64, day: i32, month: i32) raw.Datum;
pub extern fn pguana_timetz_get(d: raw.Datum, time: *i64, zone: *i32) void;
pub extern fn pguana_timetz_make(time: i64, zone: i32) raw.Datum;
pub extern fn pguana_name_get(d: raw.Datum, out: *[64]u8) void;
pub extern fn pguana_name_make(data: *const [64]u8) raw.Datum;

pub extern fn pguana_type_output_text(
    d: raw.Datum,
    typid: raw.Oid,
    out: *[*]const u8,
) c_int;
pub extern fn pguana_type_input_text(
    typid: raw.Oid,
    data: [*]const u8,
    len: c_int,
) raw.Datum;

pub extern fn pguana_fn_arg_type(fcinfo: raw.FunctionCallInfo, argnum: c_int) raw.Oid;
pub extern fn pguana_fn_ret_type(fcinfo: raw.FunctionCallInfo) raw.Oid;
pub extern fn pguana_array_element_type(array_oid: raw.Oid) raw.Oid;

pub extern fn pguana_composite_deform(
    d: raw.Datum,
    values: *[*]const raw.Datum,
    nulls: *[*]const bool,
    types: *[*]const raw.Oid,
    natts: *c_int,
) void;
pub extern fn pguana_composite_field_types(
    typid: raw.Oid,
    types: *[*]const raw.Oid,
    natts: *c_int,
) void;
pub extern fn pguana_composite_make(
    typid: raw.Oid,
    values: [*]const raw.Datum,
    nulls: [*]const bool,
    natts: c_int,
) raw.Datum;

/// The size of each field in the shim's error slot, including the NUL
/// terminator. Must match PGUANA_SLOT_LEN in src/shim.c.
pub const slot_len = 512;

/// `sqlstate` is the five ASCII bytes packed big-endian: the tag of
/// pg.sqlstate.SqlState.
pub extern fn pguana_slot_set(
    sqlstate: u64,
    message: [*:0]const u8,
    detail: ?[*:0]const u8,
    hint: ?[*:0]const u8,
) void;
pub extern fn pguana_slot_clear() void;
pub extern fn pguana_slot_sqlstate() [*:0]const u8;
pub extern fn pguana_slot_message() [*:0]const u8;
pub extern fn pguana_slot_detail() [*:0]const u8;
pub extern fn pguana_slot_hint() [*:0]const u8;

pub extern fn pguana_now_ns() i64;

pub extern fn pguana_array_len(d: raw.Datum) c_int;
pub extern fn pguana_array_view(
    d: raw.Datum,
    data: *?[*]const u8,
    nitems: *c_int,
    hasnull: *c_int,
    ndim: *c_int,
) void;
pub extern fn pguana_array_get(
    d: raw.Datum,
    index: c_int,
    value: *raw.Datum,
    isnull: *bool,
) bool;
pub extern fn pguana_raise_slot() noreturn;

pub extern fn pguana_array_oid(elmtype: raw.Oid) raw.Oid;
pub extern fn pguana_array_make(
    elems: ?[*]const raw.Datum,
    nulls: ?[*]const bool,
    nelems: c_int,
    elmtype: raw.Oid,
) raw.Datum;
pub extern fn pguana_array_split(
    datum: raw.Datum,
    elmtype: raw.Oid,
    elems: *[*]const raw.Datum,
    nulls: *[*]const bool,
    nelems: *c_int,
) void;

pub extern fn pguana_srf_begin(
    fcinfo: raw.FunctionCallInfo,
    store: *?*anyopaque,
    desc: *?*anyopaque,
) void;
pub extern fn pguana_srf_ncols(desc: *anyopaque) c_int;
pub extern fn pguana_srf_column_type(desc: *anyopaque, i: c_int) raw.Oid;
pub extern fn pguana_srf_put(
    store: *anyopaque,
    desc: *anyopaque,
    values: [*]const raw.Datum,
    nulls: [*]const bool,
) void;

pub extern fn pguana_try(thunk: Thunk, ctx: *anyopaque) c_int;
pub extern fn pguana_can_raise() bool;
pub extern fn pguana_panic(message: [*:0]const u8) noreturn;
