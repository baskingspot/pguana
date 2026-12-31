//! Declarations for the C shim (src/shim.c). The shim wraps the PostgreSQL
//! macros and varargs functions that cannot be reached from Zig directly.

const c = @import("pguana_c");

pub const Thunk = *const fn (*anyopaque) callconv(.c) c_int;

pub extern fn pguana_magic() *const c.Pg_magic_struct;
pub extern fn pguana_finfo() *const c.Pg_finfo_record;

pub extern fn pguana_arg_value(fcinfo: c.FunctionCallInfo, i: c_int) c.Datum;
pub extern fn pguana_arg_isnull(fcinfo: c.FunctionCallInfo, i: c_int) bool;
pub extern fn pguana_set_isnull(fcinfo: c.FunctionCallInfo, isnull: bool) void;

pub extern fn pguana_text_bytes(d: c.Datum, out: *[*]const u8) c_int;
pub extern fn pguana_make_text(data: [*]const u8, len: c_int) c.Datum;
pub extern fn pguana_bytea_bytes(d: c.Datum, out: *[*]const u8) c_int;
pub extern fn pguana_make_bytea(data: [*]const u8, len: c_int) c.Datum;

pub extern fn pguana_arg_cstring_bytes(
    fcinfo: c.FunctionCallInfo,
    i: c_int,
    out: *[*]const u8,
) c_int;
pub extern fn pguana_arg_stringinfo_bytes(
    fcinfo: c.FunctionCallInfo,
    i: c_int,
    out: *[*]const u8,
) c_int;
pub extern fn pguana_make_cstring(data: [*]const u8, len: c_int) c.Datum;

pub extern fn pguana_uuid_get(d: c.Datum, out: *[16]u8) void;
pub extern fn pguana_uuid_make(bytes: *const [16]u8) c.Datum;
pub extern fn pguana_interval_get(
    d: c.Datum,
    time: *i64,
    day: *i32,
    month: *i32,
) void;
pub extern fn pguana_interval_make(time: i64, day: i32, month: i32) c.Datum;
pub extern fn pguana_timetz_get(d: c.Datum, time: *i64, zone: *i32) void;
pub extern fn pguana_timetz_make(time: i64, zone: i32) c.Datum;
pub extern fn pguana_name_get(d: c.Datum, out: *[64]u8) void;
pub extern fn pguana_name_make(data: *const [64]u8) c.Datum;

pub extern fn pguana_type_output_text(
    d: c.Datum,
    typid: c.Oid,
    out: *[*]const u8,
) c_int;
pub extern fn pguana_type_input_text(
    typid: c.Oid,
    data: [*]const u8,
    len: c_int,
) c.Datum;

pub extern fn pguana_type_oid(name: [*]const u8, len: c_int) c.Oid;

pub extern fn pguana_fn_arg_type(fcinfo: c.FunctionCallInfo, argnum: c_int) c.Oid;
pub extern fn pguana_fn_ret_type(fcinfo: c.FunctionCallInfo) c.Oid;
pub extern fn pguana_array_element_type(array_oid: c.Oid) c.Oid;

pub extern fn pguana_composite_deform(
    d: c.Datum,
    values: *[*]const c.Datum,
    nulls: *[*]const bool,
    types: *[*]const c.Oid,
    natts: *c_int,
) void;
pub extern fn pguana_composite_field_types(
    typid: c.Oid,
    types: *[*]const c.Oid,
    natts: *c_int,
) void;
pub extern fn pguana_composite_make(
    typid: c.Oid,
    values: [*]const c.Datum,
    nulls: [*]const bool,
    natts: c_int,
) c.Datum;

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

pub extern fn pguana_log(level: c_int, msg: [*:0]const u8) void;

pub extern fn pguana_heap_getattr(
    tup: c.HeapTuple,
    attnum: c_int,
    desc: c.TupleDesc,
    isnull: *bool,
) c.Datum;

pub extern fn pguana_pointer_datum(ptr: ?*const anyopaque) c.Datum;

pub extern fn pguana_tupdesc_natts(desc: c.TupleDesc) c_int;
pub extern fn pguana_tupdesc_attr_name(desc: c.TupleDesc, i: c_int) ?[*:0]const u8;
pub extern fn pguana_tupdesc_attr_typid(desc: c.TupleDesc, i: c_int) c.Oid;

pub extern fn pguana_array_len(d: c.Datum) c_int;
pub extern fn pguana_array_view(
    d: c.Datum,
    data: *?[*]const u8,
    nitems: *c_int,
    hasnull: *c_int,
    ndim: *c_int,
) void;
pub extern fn pguana_array_get(
    d: c.Datum,
    index: c_int,
    value: *c.Datum,
    isnull: *bool,
) bool;
pub extern fn pguana_raise_slot() noreturn;

pub extern fn pguana_array_oid(elmtype: c.Oid) c.Oid;
pub extern fn pguana_array_make(
    elems: ?[*]const c.Datum,
    nulls: ?[*]const bool,
    nelems: c_int,
    elmtype: c.Oid,
) c.Datum;
pub extern fn pguana_array_split(
    datum: c.Datum,
    elmtype: c.Oid,
    elems: *[*]const c.Datum,
    nulls: *[*]const bool,
    nelems: *c_int,
) void;

pub extern fn pguana_srf_begin(
    fcinfo: c.FunctionCallInfo,
    store: *?*anyopaque,
    desc: *?*anyopaque,
) void;
pub extern fn pguana_srf_ncols(desc: *anyopaque) c_int;
pub extern fn pguana_srf_column_type(desc: *anyopaque, i: c_int) c.Oid;
pub extern fn pguana_srf_put(
    store: *anyopaque,
    desc: *anyopaque,
    values: [*]const c.Datum,
    nulls: [*]const bool,
) void;

pub extern fn pguana_try(thunk: Thunk, ctx: *anyopaque) c_int;
pub extern fn pguana_can_raise() bool;
pub extern fn pguana_panic(message: [*:0]const u8) noreturn;
