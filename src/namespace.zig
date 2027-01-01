//! PostgreSQL name resolution: namespace IDs, relation IDs, the search path,
//! identifier quoting, and typed `RangeVar` views.
//!
//! Lookups use PostgreSQL's namespace and parser support. Returned names are
//! allocated in the current memory context unless they borrow a PostgreSQL
//! node or list; copy anything that must outlive a context reset.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const LockMode = @import("lock.zig").LockMode;
const nodes = @import("nodes.zig");
const palloc = @import("palloc.zig");
const types = @import("types.zig");

pub const Oid = types.Oid;
pub const TypeOid = types.TypeOid;

/// A relation name. `unqualified` resolves through the search path; `qualified`
/// names an explicit schema. Use `quoted()` to render SQL text. The name
/// slices belong to the caller and must stay alive for the lifetime of the
/// `QualifiedName`.
pub const QualifiedName = union(enum) {
    unqualified: []const u8,
    qualified: struct {
        schema: []const u8,
        name: []const u8,
    },

    /// The explicit schema, or null for an unqualified name. Borrows this
    /// value's slice.
    pub fn schemaName(self: QualifiedName) ?[]const u8 {
        return switch (self) {
            .unqualified => null,
            .qualified => |name| name.schema,
        };
    }

    /// The object name without its schema. Borrows this value's slice.
    pub fn objectName(self: QualifiedName) []const u8 {
        return switch (self) {
            .unqualified => |name| name,
            .qualified => |name| name.name,
        };
    }

    /// Render this name as SQL text using PostgreSQL's identifier quoting.
    /// The result is allocated in the current memory context and valid until
    /// that context resets. A NUL byte raises `invalid_text_representation`.
    pub fn quoted(self: QualifiedName) err.Error![]const u8 {
        return switch (self) {
            .unqualified => |name| quoteIdentifier(name),
            .qualified => |name| quoteQualified(name.schema, name.name),
        };
    }
};

/// How a relation lookup treats an absent name.
pub const MissingName = enum { raise, return_null };

/// A borrowed view over a PostgreSQL `RangeVar` node. Use
/// `Node.cast(RangeVar)` for a node from a parse tree.
pub const RangeVar = struct {
    raw: *c.RangeVar,

    pub const node_tag: nodes.NodeTag = .range_var;

    /// Create a `RangeVar` node in the current memory context from a name.
    /// PostgreSQL owns the node and its copies of the strings until that
    /// context resets.
    pub fn fromName(name: QualifiedName) err.Error!RangeVar {
        const relation = try nameZ(name.objectName(), "relation name");
        const schema: ?[:0]u8 = if (name.schemaName()) |value|
            try nameZ(value, "schema name")
        else
            null;
        const raw = try guard.call(c.makeRangeVar, .{
            if (schema) |value| value.ptr else null,
            relation.ptr,
            -1,
        }) orelse return err.raise(
            .internal_error,
            "PostgreSQL returned no RangeVar",
            .{},
        );
        return .{ .raw = raw };
    }

    /// The catalog name, or null when the node names no catalog. Borrows the
    /// node.
    pub fn catalogName(self: RangeVar) ?[]const u8 {
        return spanZ(self.raw.catalogname);
    }

    /// The schema name, or null for an unqualified name. Borrows the node.
    pub fn schemaName(self: RangeVar) ?[]const u8 {
        return spanZ(self.raw.schemaname);
    }

    /// The relation name, or an empty slice when the node has none. Borrows
    /// the node.
    pub fn relationName(self: RangeVar) []const u8 {
        return spanZ(self.raw.relname) orelse "";
    }

    /// True when the relation includes inheritance children: the default and
    /// an explicit `*`. False for `ONLY`. Borrows the node.
    pub fn inherits(self: RangeVar) bool {
        return self.raw.inh;
    }

    /// The name as a `QualifiedName`, or null when the node names a catalog.
    /// The returned slices borrow the node.
    pub fn qualifiedName(self: RangeVar) ?QualifiedName {
        if (self.catalogName() != null) return null;
        if (self.schemaName()) |schema| {
            return .{ .qualified = .{ .schema = schema, .name = self.relationName() } };
        }
        return .{ .unqualified = self.relationName() };
    }

    /// Set the schema on an unqualified, writable node. Return false if it
    /// already names a schema. The new name lives in the current context.
    /// Never call this on a borrowed plan. Use Args.copyForRewrite first.
    pub fn qualify(self: *RangeVar, schema: []const u8) err.Error!bool {
        if (self.schemaName() != null) return false;
        if (schema.len == 0 or schema.len >= types.name_data_len) {
            return err.raise(.invalid_name, "invalid schema name length", .{});
        }
        self.raw.schemaname = (try nameZ(schema, "schema name")).ptr;
        return true;
    }

    /// Resolve this relation without taking a relation lock. Returns null when
    /// it does not exist and leaves no pending error.
    pub fn find(self: RangeVar) err.Error!?Oid {
        const raw = try self.resolveRaw(c.NoLock, @intCast(c.RVR_MISSING_OK));
        return oidFromRaw(raw);
    }

    /// Resolve this relation without taking a relation lock. Raises
    /// `undefined_table` when it does not exist, or `invalid_schema_name` for
    /// a missing explicit schema.
    pub fn oid(self: RangeVar) err.Error!Oid {
        const raw = try self.resolveRaw(c.NoLock, 0);
        return .{ .value = @intCast(raw) };
    }

    /// Resolve the relation with the specified lock mode until transaction end.
    /// `missing` selects whether an absent relation returns null or raises.
    pub fn resolve(
        self: RangeVar,
        lock: LockMode,
        missing: MissingName,
    ) err.Error!?Oid {
        const mode = @backingInt(lock);
        const flags: u32 = if (missing == .return_null)
            @intCast(c.RVR_MISSING_OK)
        else
            0;
        const raw = try self.resolveRaw(mode, flags);
        return oidFromRaw(raw);
    }

    fn resolveRaw(self: RangeVar, lock: c.LOCKMODE, flags: u32) err.Error!c.Oid {
        return guard.call(c.RangeVarGetRelidExtended, .{
            self.raw, lock, flags, null, null,
        });
    }
};

/// Which part of the active search path to fetch.
pub const SearchPathScope = enum {
    /// Include implicitly prepended entries such as `pg_catalog` and the temp
    /// schema.
    full,
    /// Only the schemas named by `search_path`.
    explicit,
};

/// A snapshot of the active search path. The list is allocated in the current
/// memory context and remains valid until that context resets.
pub const SearchPath = struct {
    entries: nodes.List(Oid),

    /// The schema OIDs in search order. Borrows the snapshot; valid until the
    /// current memory context resets.
    pub fn oids(self: SearchPath) nodes.List(Oid) {
        return self.entries;
    }

    /// True when `namespace` appears in this path.
    pub fn contains(self: SearchPath, namespace: Oid) bool {
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            if (entry.value == namespace.value) return true;
        }
        return false;
    }
};

/// Look up an explicit schema name. PostgreSQL maps `pg_temp` to the backend's
/// temporary schema and requires `USAGE` on an existing schema. Returns null
/// when the schema does not exist and leaves no pending error. A NUL byte
/// raises `invalid_text_representation`.
pub fn findNamespace(name: []const u8) err.Error!?Oid {
    const z = try nameZ(name, "schema name");
    defer palloc.allocator.free(z);
    const raw = try guard.call(c.LookupExplicitNamespace, .{ z.ptr, true });
    return oidFromRaw(raw);
}

/// Look up an explicit schema name. Raises `invalid_schema_name` when it does
/// not exist and `insufficient_privilege` when the current user lacks `USAGE`.
/// A NUL byte raises `invalid_text_representation`.
pub fn namespaceOid(name: []const u8) err.Error!Oid {
    const z = try nameZ(name, "schema name");
    defer palloc.allocator.free(z);
    const raw = try guard.call(c.LookupExplicitNamespace, .{ z.ptr, false });
    return .{ .value = @intCast(raw) };
}

/// Look up a schema name by OID. The returned slice is allocated in the
/// current memory context and valid until it resets. Returns null when the OID
/// does not name a schema and leaves no pending error.
pub fn findNamespaceName(oid: Oid) err.Error!?[]const u8 {
    const raw = try guard.call(c.get_namespace_name, .{oid.value});
    if (raw == null) return null;
    return mem.span(@as([*:0]const u8, @ptrCast(raw)));
}

/// Look up a schema name by OID. The returned slice is allocated in the
/// current memory context and valid until it resets. Raises
/// `invalid_schema_name` when the OID does not name a schema.
pub fn namespaceName(oid: Oid) err.Error![]const u8 {
    if (try findNamespaceName(oid)) |name| return name;
    return err.raiseFmt(
        .invalid_schema_name,
        "schema with OID {d} does not exist",
        .{oid.value},
    );
}

/// Fetch the active search path. `.full` includes implicit entries and, like
/// PostgreSQL's `current_schemas(true)`, may initialize a temporary namespace;
/// `.explicit` omits implicit entries. The returned snapshot is allocated in
/// the current memory context.
pub fn searchPath(scope: SearchPathScope) err.Error!SearchPath {
    const raw = try guard.call(c.fetch_search_path, .{scope == .full});
    const entries: nodes.List(Oid) = try .init(@ptrCast(raw));
    return .{ .entries = entries };
}

/// Quote one SQL identifier with PostgreSQL's `quote_identifier` rules. The
/// result is allocated in the current memory context and valid until it
/// resets. A NUL byte raises `invalid_text_representation`.
pub fn quoteIdentifier(name: []const u8) err.Error![]const u8 {
    return quoteQualified(null, name);
}

/// Find a relation by name without locking. An unqualified name uses the
/// search path; a qualified name resolves in that explicit schema. Returns null
/// when the relation or schema does not exist and leaves no pending error.
pub fn findRelation(name: QualifiedName) err.Error!?Oid {
    const range: RangeVar = try .fromName(name);
    return range.find();
}

/// Resolve a relation by name without locking. An unqualified name uses the
/// search path; a qualified name resolves in that explicit schema. Raises
/// `undefined_table` when the relation does not exist, or
/// `invalid_schema_name` for a missing explicit schema.
pub fn relationOid(name: QualifiedName) err.Error!Oid {
    const range: RangeVar = try .fromName(name);
    return range.oid();
}

/// Find a function by exact input argument types through PostgreSQL's
/// `LookupFuncName`. An unqualified name uses the search path; a qualified
/// name resolves in that explicit schema. Procedures are ignored, and argument
/// defaults and variadics are not expanded. Returns null when the function or
/// explicit schema does not exist without setting a pending error. A NUL byte
/// raises `invalid_text_representation`, an inaccessible explicit schema
/// raises `insufficient_privilege`, and more than `FUNC_MAX_ARGS` argument
/// types raises `too_many_arguments`. Temporary name nodes are allocated in
/// the current memory context.
pub fn findFunction(name: QualifiedName, arg_types: []const TypeOid) err.Error!?Oid {
    const raw = try lookupFunction(name, arg_types, true);
    return oidFromRaw(raw);
}

/// Resolve a function by exact input argument types through PostgreSQL's
/// `LookupFuncName`. An unqualified name uses the search path; a qualified
/// name resolves in that explicit schema. Raises `undefined_function` when the
/// function does not exist, or `invalid_schema_name` for a missing explicit
/// schema. A NUL byte raises `invalid_text_representation`, and more than
/// `FUNC_MAX_ARGS` argument types raises `too_many_arguments`. Temporary name
/// nodes are allocated in the current memory context.
pub fn functionOid(name: QualifiedName, arg_types: []const TypeOid) err.Error!Oid {
    const raw = try lookupFunction(name, arg_types, false);
    return .{ .value = @intCast(raw) };
}

fn lookupFunction(
    name: QualifiedName,
    arg_types: []const TypeOid,
    missing_ok: bool,
) err.Error!c.Oid {
    if (arg_types.len > c.FUNC_MAX_ARGS) {
        return err.raiseFmt(
            .too_many_arguments,
            "function signature has {d} argument types; PostgreSQL allows at most {d}",
            .{ arg_types.len, c.FUNC_MAX_ARGS },
        );
    }
    var oids: [c.FUNC_MAX_ARGS]c.Oid = undefined;
    for (arg_types, 0..) |arg_type, index| oids[index] = @backingInt(arg_type);
    const names = try nameList(name);
    const args: ?[*]const c.Oid = if (arg_types.len == 0) null else &oids;
    return guard.call(c.LookupFuncName, .{
        names,
        @intCast(arg_types.len),
        args,
        missing_ok,
    });
}

/// The current default text search configuration, or null if unavailable.
/// PostgreSQL caches this OID and invalidates it on a configuration change.
pub fn currentTextSearchConfig() err.Error!?Oid {
    return oidFromRaw(try guard.call(c.getTSCurrentConfig, .{false}));
}

/// Find a text search configuration by name, or null if absent.
pub fn findTextSearchConfig(name: QualifiedName) err.Error!?Oid {
    return findNamed(c.get_ts_config_oid, name);
}

/// Find a text search dictionary by name, or null if absent.
pub fn findTextSearchDictionary(name: QualifiedName) err.Error!?Oid {
    return findNamed(c.get_ts_dict_oid, name);
}

/// Find a collation for the database encoding, or null if absent.
pub fn findCollation(name: QualifiedName) err.Error!?Oid {
    return findNamed(c.get_collation_oid, name);
}

fn findNamed(comptime lookup: anytype, name: QualifiedName) err.Error!?Oid {
    const names = try nameList(name);
    return oidFromRaw(try guard.call(lookup, .{ names, true }));
}

fn nameList(name: QualifiedName) err.Error!*c.List {
    var list: ?*c.List = null;
    switch (name) {
        .unqualified => |value| try appendNamePart(&list, value, "object name"),
        .qualified => |value| {
            try appendNamePart(&list, value.schema, "schema name");
            try appendNamePart(&list, value.name, "object name");
        },
    }
    if (list == null) {
        return err.raise(.internal_error, "PostgreSQL returned no object name list", .{});
    }
    return list.?;
}

fn appendNamePart(list: *?*c.List, part: []const u8, what: []const u8) err.Error!void {
    const text = try nameZ(part, what);
    const node = try guard.call(c.makeString, .{text.ptr}) orelse return err.raise(
        .internal_error,
        "PostgreSQL returned no String node",
        .{},
    );
    const raw: *anyopaque = @ptrCast(node);
    list.* = try guard.call(c.lappend, .{ list.*, raw });
}

fn quoteQualified(qualifier: ?[]const u8, name: []const u8) err.Error![]const u8 {
    const name_z = try nameZ(name, "identifier");
    defer palloc.allocator.free(name_z);
    const qualifier_z: ?[:0]u8 = if (qualifier) |value|
        try nameZ(value, "identifier")
    else
        null;
    defer if (qualifier_z) |value| palloc.allocator.free(value);
    const raw = try guard.call(c.quote_qualified_identifier, .{
        if (qualifier_z) |value| value.ptr else null,
        name_z.ptr,
    });
    if (raw == null) {
        return err.raise(.internal_error, "PostgreSQL returned no quoted identifier", .{});
    }
    return mem.span(@as([*:0]const u8, @ptrCast(raw)));
}

fn nameZ(text: []const u8, what: []const u8) err.Error![:0]u8 {
    if (mem.findScalar(u8, text, 0) != null) {
        return err.raiseFmt(
            .invalid_text_representation,
            "{s} must not contain a NUL byte",
            .{what},
        );
    }
    return palloc.allocator.dupeSentinel(u8, text, 0);
}

fn spanZ(ptr: anytype) ?[]const u8 {
    if (ptr == null) return null;
    return mem.span(@as([*:0]const u8, @ptrCast(ptr)));
}

fn oidFromRaw(raw: c.Oid) ?Oid {
    if (raw == c.InvalidOid) return null;
    return .{ .value = @intCast(raw) };
}

test "QualifiedName exposes its schema and object" {
    const qualified: QualifiedName = .{ .qualified = .{ .schema = "analytics", .name = "events" } };
    const plain: QualifiedName = .{ .unqualified = "events" };
    try testing.expectEqualStrings("analytics", qualified.schemaName().?);
    try testing.expectEqualStrings("events", qualified.objectName());
    try testing.expect(plain.schemaName() == null);
    try testing.expectEqualStrings("events", plain.objectName());
}
