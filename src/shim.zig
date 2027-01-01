//! Declarations for the C shim (src/shim.c). The shim wraps the PostgreSQL
//! macros and varargs functions that cannot be reached from Zig directly.

const std = @import("std");
const assert = std.debug.assert;

const c = @import("pguana_c");

pub const Thunk = *const fn (*anyopaque) callconv(.c) c_int;

pub var pguana_poisoned: bool = false;
pub var pguana_cancel_pending: bool = false;
pub var pguana_slot_live: bool = false;
pub var pguana_slot_propagating: bool = false;
pub var pguana_slot_owner_depth: u64 = 0;
pub var pguana_boundary_depth: u64 = 0;

comptime {
    @export(&pguana_poisoned, .{
        .name = "pguana_poisoned",
        .visibility = .hidden,
    });
    @export(&pguana_cancel_pending, .{
        .name = "pguana_cancel_pending",
        .visibility = .hidden,
    });
    @export(&pguana_slot_live, .{
        .name = "pguana_slot_live",
        .visibility = .hidden,
    });
    @export(&pguana_slot_propagating, .{
        .name = "pguana_slot_propagating",
        .visibility = .hidden,
    });
    @export(&pguana_slot_owner_depth, .{
        .name = "pguana_slot_owner_depth",
        .visibility = .hidden,
    });
    @export(&pguana_boundary_depth, .{
        .name = "pguana_boundary_depth",
        .visibility = .hidden,
    });
}

pub extern fn pguana_magic() *const c.Pg_magic_struct;
pub extern fn pguana_finfo() *const c.Pg_finfo_record;

inline fn assertArgIndex(fcinfo: c.FunctionCallInfo, i: c_int) void {
    assert(i >= 0);
    assert(@as(usize, @intCast(i)) < @as(usize, @intCast(fcinfo[0].nargs)));
}

pub inline fn argValue(fcinfo: c.FunctionCallInfo, i: c_int) c.Datum {
    assertArgIndex(fcinfo, i);
    return fcinfo[0].pguana_fcinfo_args()[@intCast(i)].value;
}

pub inline fn argIsNull(fcinfo: c.FunctionCallInfo, i: c_int) bool {
    assertArgIndex(fcinfo, i);
    return fcinfo[0].pguana_fcinfo_args()[@intCast(i)].isnull;
}

pub inline fn setIsNull(fcinfo: c.FunctionCallInfo, isnull: bool) void {
    fcinfo[0].isnull = isnull;
}

pub extern fn pguana_text_bytes(d: c.Datum, out: *[*]const u8) c_int;
pub extern fn pguana_text_bytes_inline(d: c.Datum, out: *[*]const u8) c_int;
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
pub extern fn pguana_extension_type_oid(
    extname: [*]const u8,
    extlen: c_int,
    typename: [*]const u8,
    typelen: c_int,
) c.Oid;
pub extern fn pguana_datum_copy(d: c.Datum, oid: c.Oid) c.Datum;
pub extern fn pguana_base_type(oid: c.Oid) c.Oid;
pub extern fn pguana_portal_by_name(name: [*:0]const u8) ?*anyopaque;
pub extern fn pguana_portal_name(portal: *anyopaque) ?[*:0]const u8;
pub extern fn pguana_cursor_fetch(portal: *anyopaque, forward: bool, count: c_long) void;
pub extern fn pguana_cursor_close(portal: *anyopaque) void;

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
pub extern fn pguana_slot_setn(
    sqlstate: u64,
    message: [*]const u8,
    message_len: c_int,
    detail: ?[*]const u8,
    detail_len: c_int,
    hint: ?[*]const u8,
    hint_len: c_int,
) void;
pub extern fn pguana_slot_clear() void;
pub extern fn pguana_slot_sqlstate() [*:0]const u8;
pub extern fn pguana_slot_message() [*:0]const u8;
pub extern fn pguana_slot_detail() [*:0]const u8;
pub extern fn pguana_slot_hint() [*:0]const u8;
pub extern fn pguana_is_poisoned() bool;
pub extern fn pguana_interrupts_pending() bool;
pub extern fn pguana_is_cancel_pending() bool;
pub extern fn pguana_set_poisoned(value: bool) void;
pub extern fn pguana_clear_all_flags() void;
pub extern fn pguana_mark_handled() void;
pub extern fn pguana_outer_error_propagating() bool;
pub extern fn pguana_slot_is_outer() bool;
pub extern fn pguana_boundary_leave(clear_own: bool) void;

pub extern fn pguana_now_ns() i64;

pub extern fn pguana_log(level: c_int, msg: [*:0]const u8) void;
pub extern fn pguana_guc_string_lookup(name: [*:0]const u8, record: *?*anyopaque) c_int;
pub extern fn pguana_guc_string_get_check_hook(record: *anyopaque) c.GucStringCheckHook;
pub extern fn pguana_guc_string_set_check_hook(
    record: *anyopaque,
    hook: c.GucStringCheckHook,
) void;
pub extern fn pguana_guc_dup_string(data: [*]const u8, len: usize) ?[*:0]u8;
pub extern fn pguana_guc_free(ptr: ?*anyopaque) void;
pub extern fn pguana_guc_check_diagnostic(
    sqlstate: u64,
    message: ?[*]const u8,
    message_len: usize,
    detail: ?[*]const u8,
    detail_len: usize,
    hint: ?[*]const u8,
    hint_len: usize,
) void;

pub extern fn pguana_walk_tree(
    node: *c.Node,
    visit: *const fn (*c.Node, *anyopaque) callconv(.c) bool,
    ctx: *anyopaque,
) bool;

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
pub extern fn pguana_array_detoast(d: c.Datum) c.Datum;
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
pub extern fn pguana_panic(message: [*:0]const u8) noreturn;

pub extern fn pguana_wal_reader_alloc(
    wal_segment_size: c_int,
    wait: bool,
) ?*c.XLogReaderState;
pub extern fn pguana_wal_reader_free(state: *c.XLogReaderState) void;
pub extern fn pguana_wal_find_next(state: *c.XLogReaderState, lsn: u64) u64;
pub extern fn pguana_wal_flush_lsn() u64;
pub extern fn pguana_wal_replay_lsn() u64;
pub extern fn pguana_wal_current_lsn() u64;
pub extern fn pguana_wal_reader_current_lsn(state: *c.XLogReaderState) u64;
pub extern fn pguana_wal_read_record(
    state: *c.XLogReaderState,
    errormsg: *?[*:0]const u8,
) c_int;
pub extern fn pguana_wal_record_lsn(state: *c.XLogReaderState) u64;
pub extern fn pguana_wal_record_end_lsn(state: *c.XLogReaderState) u64;
pub extern fn pguana_wal_record_prev_lsn(state: *c.XLogReaderState) u64;
pub extern fn pguana_wal_record_total_len(state: *c.XLogReaderState) u32;
pub extern fn pguana_wal_record_xid(state: *c.XLogReaderState) u32;
pub extern fn pguana_wal_record_rmid(state: *c.XLogReaderState) u8;
pub extern fn pguana_wal_record_info(state: *c.XLogReaderState) u8;
pub extern fn pguana_wal_record_origin(state: *c.XLogReaderState) u32;
pub extern fn pguana_wal_record_top_xid(state: *c.XLogReaderState) u32;
pub extern fn pguana_wal_record_data(
    state: *c.XLogReaderState,
    len: *u32,
) ?[*]const u8;
pub extern fn pguana_wal_record_max_block_id(state: *c.XLogReaderState) c_int;
pub extern fn pguana_wal_record_block_in_use(state: *c.XLogReaderState, block_id: c_int) bool;
pub extern fn pguana_wal_record_block_flags(state: *c.XLogReaderState, block_id: c_int) u8;
pub extern fn pguana_wal_record_block_has_data(state: *c.XLogReaderState, block_id: c_int) bool;
pub extern fn pguana_wal_record_block_has_image(state: *c.XLogReaderState, block_id: c_int) bool;
pub extern fn pguana_wal_record_block_apply_image(state: *c.XLogReaderState, block_id: c_int) bool;
pub extern fn pguana_wal_record_block_data(
    state: *c.XLogReaderState,
    block_id: c_int,
    len: *u32,
) ?[*]const u8;
pub extern fn pguana_wal_record_block_tag(
    state: *c.XLogReaderState,
    block_id: c_int,
    spc_oid: *u32,
    db_oid: *u32,
    rel_number: *u32,
    forknum: *u8,
    blockno: *u32,
) void;
pub extern fn pguana_wal_record_block_image(
    state: *c.XLogReaderState,
    block_id: c_int,
    hole_offset: *u16,
    hole_length: *u16,
    bimg_len: *u16,
    bimg_info: *u8,
) bool;
pub extern fn pguana_wal_restore_block_image(
    state: *c.XLogReaderState,
    block_id: c_int,
    page: [*]u8,
) bool;
pub extern fn pguana_rmgr_name(rmid: c_int) ?[*:0]const u8;
pub extern fn pguana_rmgr_identify(rmid: c_int, info: u8) ?[*:0]const u8;
pub extern fn pguana_rmgr_desc(state: *c.XLogReaderState, rmid: c_int, len: *c_int) ?[*]const u8;

pub extern fn pguana_logical_option_count(options: ?*c.List) c_int;
pub extern fn pguana_logical_option_at(
    options: ?*c.List,
    index: c_int,
    name: *?[*:0]const u8,
    value: *?[*:0]const u8,
) bool;
pub extern fn pguana_logical_parse_bool(value: [*]const u8, len: usize, out: *bool) bool;
pub extern fn pguana_logical_slot_name(ctx: *c.LogicalDecodingContext) ?[*:0]const u8;
pub extern fn pguana_logical_txn_xact_time(txn: *c.ReorderBufferTXN) i64;
pub extern fn pguana_logical_relation_oid(rel: c.Relation) c.Oid;
pub extern fn pguana_logical_relation_name(rel: c.Relation) ?[*:0]const u8;
pub extern fn pguana_logical_relation_namespace(rel: c.Relation) c.Oid;
pub extern fn pguana_logical_relation_relnumber(rel: c.Relation) u32;
pub extern fn pguana_logical_relation_is_rewrite(rel: c.Relation) bool;
pub extern fn pguana_logical_relation_desc(rel: c.Relation) c.TupleDesc;
pub extern fn pguana_logical_tuple_get(
    tup: c.HeapTuple,
    desc: c.TupleDesc,
    col: c_int,
    isnull: *bool,
    unchanged_toast: *bool,
) c.Datum;
pub extern fn pguana_logical_tuple_column_text(
    tup: c.HeapTuple,
    desc: c.TupleDesc,
    col: c_int,
    isnull: *bool,
    unchanged_toast: *bool,
) ?[*:0]const u8;
pub extern fn pguana_logical_change_action(change: *c.ReorderBufferChange) c_int;
pub extern fn pguana_logical_change_lsn(change: *c.ReorderBufferChange) u64;
pub extern fn pguana_logical_change_origin(change: *c.ReorderBufferChange) u32;
pub extern fn pguana_logical_change_old_tuple(change: *c.ReorderBufferChange) c.HeapTuple;
pub extern fn pguana_logical_change_new_tuple(change: *c.ReorderBufferChange) c.HeapTuple;
pub extern fn pguana_logical_change_rlocator(
    change: *c.ReorderBufferChange,
    spc_oid: *u32,
    db_oid: *u32,
    rel_number: *u32,
) void;
pub extern fn pguana_logical_change_truncate_cascade(
    change: *c.ReorderBufferChange,
) bool;
pub extern fn pguana_logical_change_truncate_restart_sequences(
    change: *c.ReorderBufferChange,
) bool;
pub extern fn pguana_logical_prepare_write(ctx: *c.LogicalDecodingContext, last_write: bool) void;
pub extern fn pguana_logical_write(ctx: *c.LogicalDecodingContext, last_write: bool) void;
pub extern fn pguana_logical_append(
    ctx: *c.LogicalDecodingContext,
    data: [*]const u8,
    len: c_int,
) void;
pub extern fn pguana_lsn_get(d: c.Datum) u64;
pub extern fn pguana_lsn_make(value: u64) c.Datum;
pub extern fn pguana_xid_get(d: c.Datum) u32;
pub extern fn pguana_xid_make(value: u32) c.Datum;
