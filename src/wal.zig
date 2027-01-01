//! WAL reading: a live-cluster XLogReader primitive that yields borrowed
//! record and block views, plus resource-manager descriptions.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const debug_allocator = @import("pg_alloc.zig").debug_allocator;
const shim = @import("shim.zig");
const types = @import("types.zig");

const runtime_safety = @import("builtin").mode.runtimeSafety();

pub const page_size: usize = c.BLCKSZ;
pub const Lsn = types.Lsn;
pub const Xid = types.Xid;
pub const Oid = types.Oid;

const ReaderToken = if (runtime_safety) struct {
    id: u64,
    generation: u64,
} else void;

const DebugState = if (runtime_safety) struct {
    var next_id: u64 = 0;
    var active: std.AutoHashMapUnmanaged(u64, u64) = .empty;

    fn newReader() u64 {
        next_id += 1;
        active.put(debug_allocator, next_id, 0) catch
            @panic("pguana: debug tracker out of memory");
        return next_id;
    }

    fn removeReader(id: u64) void {
        if (!active.remove(id)) @panic("pguana: WAL reader already freed");
    }

    fn setGeneration(id: u64, generation: u64) void {
        const slot = active.getPtr(id) orelse @panic("pguana: stale WAL reader");
        slot.* = generation;
    }

    fn assertToken(token: ReaderToken) void {
        const generation = active.get(token.id) orelse
            @panic("pguana: stale WAL record");
        if (generation != token.generation) @panic("pguana: stale WAL record");
    }
} else struct {};

inline fn assertRecordLive(token: ReaderToken) void {
    if (runtime_safety) DebugState.assertToken(token);
}

comptime {
    if (!runtime_safety) assert(@sizeOf(ReaderToken) == 0);
}

pub const Fork = enum(u8) {
    main = c.MAIN_FORKNUM,
    fsm = c.FSM_FORKNUM,
    vm = c.VISIBILITYMAP_FORKNUM,
    init = c.INIT_FORKNUM,
    _,
};

pub const RelFileLocator = struct {
    spc_oid: Oid,
    db_oid: Oid,
    rel_number: u32,
};

pub const Image = struct {
    len: u16,
    hole_offset: u16,
    hole_length: u16,
    bimg_info: u8,

    pub fn hasHole(self: Image) bool {
        return (self.bimg_info & c.BKPIMAGE_HAS_HOLE) != 0;
    }

    pub const Compression = enum { none, pglz, lz4, zstd };

    pub fn compression(self: Image) Compression {
        if ((self.bimg_info & c.BKPIMAGE_COMPRESS_PGLZ) != 0) return .pglz;
        if ((self.bimg_info & c.BKPIMAGE_COMPRESS_LZ4) != 0) return .lz4;
        if ((self.bimg_info & c.BKPIMAGE_COMPRESS_ZSTD) != 0) return .zstd;
        return .none;
    }
};

pub const BlockRef = struct {
    id: u8,
    locator: RelFileLocator,
    fork: Fork,
    blockno: u32,
    flags: u8,
    has_image: bool,
    apply_image: bool,
    has_data: bool,
    image: ?Image,
    /// Borrowed block data from the XLogReader record. Valid until the owning
    /// `Record` expires (the next `Reader.next`, `Reader.seek`, or
    /// `Reader.deinit`).
    data: ?[]const u8,
};

/// The LSN of the last flushed WAL record, or the replay LSN on a standby.
pub fn currentLsn() Lsn {
    return .{ .value = shim.pguana_wal_current_lsn() };
}

/// The flushed WAL position (primary).
pub fn flushLsn() Lsn {
    return .{ .value = shim.pguana_wal_flush_lsn() };
}

/// The replayed WAL position (standby), or 0 on a primary.
pub fn replayLsn() Lsn {
    return .{ .value = shim.pguana_wal_replay_lsn() };
}

pub const Reader = struct {
    state: *c.XLogReaderState,
    context: palloc.MemoryContext,
    desc_context: palloc.MemoryContext,
    mode: Mode,
    at_end: bool,
    reader_id: if (runtime_safety) u64 else void,
    generation: if (runtime_safety) u64 else void,

    pub const Mode = enum {
        /// Return null at the end of WAL that is available now.
        available,
        /// Wait for future WAL (background workers and walsender paths).
        wait,
    };

    // ast-grep-ignore: public-struct-field-default -- options bag for pguana.wal.Reader.init
    pub const Options = struct {
        start_lsn: Lsn,
        mode: Mode = .available,
    };

    /// Create a reader starting at the first valid record at or after
    /// `options.start_lsn`. The reader owns a child memory context; call
    /// `deinit` before that context resets.
    pub fn init(options: Options) err.Error!Reader {
        if (options.start_lsn.value < c.XLOG_BLCKSZ) {
            return err.raise(
                .invalid_parameter_value,
                "start LSN must be at least the first WAL page",
                .{},
            );
        }
        const context: palloc.MemoryContext = try .init("pguana wal reader", .{});
        const state, const desc_context = blk: {
            errdefer context.deinit();
            const previous = context.switchTo();
            defer _ = previous.switchTo();
            const desc: palloc.MemoryContext = try .init("pguana wal description", .{});
            const reader_state = try guard.call(shim.pguana_wal_reader_alloc, .{
                c.wal_segment_size,
                options.mode == .wait,
            }) orelse return err.raise(.out_of_memory, "cannot allocate a WAL reader", .{});
            break :blk .{ reader_state, desc };
        };
        var reader: Reader = .{
            .state = state,
            .context = context,
            .desc_context = desc_context,
            .mode = options.mode,
            .at_end = false,
            .reader_id = if (runtime_safety) DebugState.newReader() else {},
            .generation = if (runtime_safety) 0 else {},
        };
        errdefer reader.deinit();
        const found = try guard.call(shim.pguana_wal_find_next, .{
            reader.state,
            options.start_lsn.value,
        });
        if (found == 0) {
            reader.at_end = true;
        }
        return reader;
    }

    pub fn deinit(self: *Reader) void {
        if (runtime_safety) DebugState.removeReader(self.reader_id);
        // ziglint-ignore: Z026 -- cleanup drops XLogReaderFree status; it returns void
        _ = guard.call(shim.pguana_wal_reader_free, .{self.state}) catch {};
        self.context.deinit();
        self.* = undefined;
    }

    /// Position the reader at the first valid record at or after `lsn`.
    pub fn seek(self: *Reader, lsn: Lsn) err.Error!Lsn {
        self.bumpGeneration();
        const found = try guard.call(shim.pguana_wal_find_next, .{ self.state, lsn.value });
        if (found == 0) {
            self.at_end = true;
            return err.raise(
                .invalid_parameter_value,
                "no WAL record found at or after the LSN",
                .{},
            );
        }
        self.at_end = false;
        return .{ .value = found };
    }

    /// Read the next record, or null at the end of available WAL. A record
    /// view borrows the reader and is valid until the next `next`, `seek`, or
    /// `deinit`.
    pub fn next(self: *Reader) err.Error!?Record {
        self.bumpGeneration();
        if (self.at_end) return null;
        var errormsg: ?[*:0]const u8 = null;
        const got = try guard.call(shim.pguana_wal_read_record, .{ self.state, &errormsg });
        if (got == 0) {
            if (errormsg) |message| {
                return err.raise(.data_corrupted, mem.span(message), .{});
            }
            self.at_end = true;
            return null;
        }
        const record = self.makeRecord();
        return record;
    }

    /// The current reader position.
    pub fn currentLsn(self: *const Reader) Lsn {
        return .{ .value = shim.pguana_wal_reader_current_lsn(self.state) };
    }

    /// Borrow the underlying `XLogReaderState`. Valid until `deinit`.
    pub fn raw(self: *const Reader) *c.XLogReaderState {
        return self.state;
    }

    inline fn bumpGeneration(self: *Reader) void {
        if (runtime_safety) {
            self.generation += 1;
            DebugState.setGeneration(self.reader_id, self.generation);
        }
    }

    inline fn token(self: *const Reader) ReaderToken {
        if (runtime_safety) {
            return .{ .id = self.reader_id, .generation = self.generation };
        }
        return {};
    }

    fn makeRecord(self: *const Reader) Record {
        const state = self.state;
        var data_len: u32 = 0;
        const data_ptr = shim.pguana_wal_record_data(state, &data_len);
        const main_data: []const u8 = if (data_len == 0)
            &.{}
        else if (data_ptr) |p|
            p[0..data_len]
        else
            &.{};
        return .{
            .state = state,
            .desc_context = self.desc_context,
            .lsn = .{ .value = shim.pguana_wal_record_lsn(state) },
            .end_lsn = .{ .value = shim.pguana_wal_record_end_lsn(state) },
            .prev_lsn = .{ .value = shim.pguana_wal_record_prev_lsn(state) },
            .total_len = shim.pguana_wal_record_total_len(state),
            .xid = .{ .value = shim.pguana_wal_record_xid(state) },
            .rmid = shim.pguana_wal_record_rmid(state),
            .info = shim.pguana_wal_record_info(state),
            .origin_id = shim.pguana_wal_record_origin(state),
            .top_level_xid = .{ .value = shim.pguana_wal_record_top_xid(state) },
            .main_data = main_data,
            .token = self.token(),
        };
    }
};

/// A borrowed WAL record view. Valid until the next `Reader.next`,
/// `Reader.seek`, or `Reader.deinit`; `main_data` and block data borrow the
/// reader's record buffer.
pub const Record = struct {
    state: *c.XLogReaderState,
    desc_context: palloc.MemoryContext,
    lsn: Lsn,
    end_lsn: Lsn,
    prev_lsn: Lsn,
    total_len: u32,
    xid: Xid,
    rmid: u8,
    info: u8,
    origin_id: u32,
    top_level_xid: Xid,
    main_data: []const u8,
    token: ReaderToken,

    pub fn maxBlockId(self: *const Record) ?u8 {
        assertRecordLive(self.token);
        const max = shim.pguana_wal_record_max_block_id(self.state);
        if (max < 0) return null;
        return @intCast(max);
    }

    /// Build a block reference for `id`, or null when the block is not in use.
    /// Borrows the record's data.
    pub fn block(self: *const Record, id: u8) ?BlockRef {
        assertRecordLive(self.token);
        return buildBlock(self.state, id);
    }

    /// Iterate the in-use blocks of this record. The iterator and its blocks
    /// borrow the record.
    pub fn blocks(self: *const Record) BlockIter {
        assertRecordLive(self.token);
        return .{
            .state = self.state,
            .max_id = self.maxBlockId(),
            .next_id = 0,
            .token = self.token,
        };
    }

    /// Restore the full-page image of block `block_id` into `out`.
    pub fn restoreImage(
        self: *const Record,
        block_id: u8,
        out: *[page_size]u8,
    ) err.Error!void {
        assertRecordLive(self.token);
        const ok = try guard.call(shim.pguana_wal_restore_block_image, .{
            self.state,
            @intCast(block_id),
            out,
        });
        if (!ok) {
            return err.raise(.data_corrupted, "cannot restore the block image", .{});
        }
    }

    /// The resource manager name, or null for an unknown or custom id. The
    /// slice is PostgreSQL's static resource manager table entry and stays
    /// valid for the backend lifetime.
    pub fn rmgrName(self: *const Record) ?[]const u8 {
        const name = shim.pguana_rmgr_name(@intCast(self.rmid)) orelse return null;
        return mem.span(name);
    }

    /// The resource manager's record type name from `rm_identify`, or null
    /// when the resource manager has none. The name is a PostgreSQL static
    /// string valid for the backend lifetime.
    pub fn recordType(self: *const Record) ?[]const u8 {
        const name = shim.pguana_rmgr_identify(@intCast(self.rmid), self.info) orelse return null;
        return mem.span(name);
    }

    /// Copy `rm_desc` output into the current PostgreSQL memory context.
    /// The copy survives reader advancement and closure until that context resets.
    /// Returns an empty slice when the resource manager has no describer.
    pub fn description(self: *const Record) err.Error![]const u8 {
        assertRecordLive(self.token);
        const scratch = self.desc_context;
        scratch.reset();
        defer scratch.reset();
        const previous_context = scratch.switchTo();
        var len: c_int = 0;
        const desc = guard.call(shim.pguana_rmgr_desc, .{
            self.state,
            @intCast(self.rmid),
            &len,
        }) catch |e| {
            _ = previous_context.switchTo();
            return e;
        };
        const bytes: []const u8 = if (desc) |p|
            if (len > 0) p[0..@intCast(len)] else &.{}
        else
            &.{};
        _ = previous_context.switchTo();
        return palloc.allocator.dupe(u8, bytes);
    }
};

pub const BlockIter = struct {
    state: *c.XLogReaderState,
    max_id: ?u8,
    next_id: usize,
    token: ReaderToken,

    /// Return the next in-use block, or null at the end. The block borrows the
    /// owning record.
    pub fn next(self: *BlockIter) ?BlockRef {
        assertRecordLive(self.token);
        const max = self.max_id orelse return null;
        while (self.next_id <= max) {
            const id: u8 = @intCast(self.next_id);
            self.next_id += 1;
            if (buildBlock(self.state, id)) |block| return block;
        }
        return null;
    }
};

fn buildBlock(state: *c.XLogReaderState, id: u8) ?BlockRef {
    if (!shim.pguana_wal_record_block_in_use(state, @intCast(id))) return null;
    var spc_oid: u32 = 0;
    var db_oid: u32 = 0;
    var rel_number: u32 = 0;
    var forknum: u8 = 0;
    var blockno: u32 = 0;
    shim.pguana_wal_record_block_tag(
        state,
        @intCast(id),
        &spc_oid,
        &db_oid,
        &rel_number,
        &forknum,
        &blockno,
    );
    const has_image = shim.pguana_wal_record_block_has_image(state, @intCast(id));
    var image: ?Image = null;
    if (has_image) {
        var hole_offset: u16 = 0;
        var hole_length: u16 = 0;
        var bimg_len: u16 = 0;
        var bimg_info: u8 = 0;
        if (shim.pguana_wal_record_block_image(
            state,
            @intCast(id),
            &hole_offset,
            &hole_length,
            &bimg_len,
            &bimg_info,
        )) {
            image = .{
                .len = bimg_len,
                .hole_offset = hole_offset,
                .hole_length = hole_length,
                .bimg_info = bimg_info,
            };
        }
    }
    const has_data = shim.pguana_wal_record_block_has_data(state, @intCast(id));
    var data: ?[]const u8 = null;
    if (has_data) {
        var len: u32 = 0;
        const ptr = shim.pguana_wal_record_block_data(state, @intCast(id), &len);
        data = if (len == 0)
            &.{}
        else if (ptr) |p|
            p[0..len]
        else
            null;
    }
    return .{
        .id = id,
        .locator = .{
            .spc_oid = .{ .value = spc_oid },
            .db_oid = .{ .value = db_oid },
            .rel_number = rel_number,
        },
        .fork = @fromBackingInt(forknum),
        .blockno = blockno,
        .flags = shim.pguana_wal_record_block_flags(state, @intCast(id)),
        .has_image = has_image,
        .apply_image = shim.pguana_wal_record_block_apply_image(state, @intCast(id)),
        .has_data = has_data,
        .image = image,
        .data = data,
    };
}
