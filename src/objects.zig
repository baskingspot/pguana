//! PostgreSQL object addresses, extension inventory, and dependency queries.
//!
//! Catalog reads use pguana.catalog relation scans, indexed prefix scans, and
//! syscaches. Returned slices and copied names live in the current memory
//! context and remain valid after the catalog scan or syscache closes.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const c = @import("pguana_c");

const catalog = @import("catalog.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const LockMode = @import("lock.zig").LockMode;
const nodes = @import("nodes.zig");
const palloc = @import("palloc.zig");
const types = @import("types.zig");

pub const ObjectClass = @import("oid.zig").ObjectClass;
pub const Oid = types.Oid;

const depend_relid: Oid = .{ .value = @intCast(c.DependRelationId) };

/// Direct catalog properties, not an ownership or privilege check.
/// A missing field means the object class has no such property.
pub const ObjectProperties = struct {
    owner: ?Oid,
    namespace: ?Oid,
};

/// A PostgreSQL `ObjectAddress`: a catalog class, an object OID, and an
/// optional subobject number, such as a table column number.
pub const ObjectAddress = struct {
    class_id: Oid,
    object_id: Oid,
    object_sub_id: i32,

    /// The invalid address, with no object.
    pub const invalid: ObjectAddress = .{
        .class_id = Oid.invalid,
        .object_id = Oid.invalid,
        .object_sub_id = 0,
    };

    /// Construct an address from a catalog class OID, object OID, and
    /// subobject number.
    pub fn init(class_id: Oid, object_id: Oid, object_sub_id: i32) ObjectAddress {
        return .{
            .class_id = class_id,
            .object_id = object_id,
            .object_sub_id = object_sub_id,
        };
    }

    /// Construct an address for an object whose class is named by
    /// `ObjectClass`.
    pub fn at(object_class: ObjectClass, object_id: Oid) ObjectAddress {
        return .{
            .class_id = object_class.toOid(),
            .object_id = object_id,
            .object_sub_id = 0,
        };
    }

    /// Construct an address for a relation, view, index, or other `pg_class`
    /// object.
    pub fn relation(relid: Oid) ObjectAddress {
        return at(.relation, relid);
    }

    /// Read a reg* constant without a catalog lookup. Plain OIDs, SQL NULL
    /// and the invalid OID do not identify an object.
    pub fn fromConstant(literal: nodes.Constant) ?ObjectAddress {
        const class_id = ObjectClass.fromRegType(literal.typeOid()) orelse return null;
        const oid = literal.objectId() orelse return null;
        if (!oid.isValid()) return null;
        return at(class_id, oid);
    }

    /// Construct an address for a relation column.
    pub fn relationColumn(relid: Oid, attnum: i16) ObjectAddress {
        return .{
            .class_id = ObjectClass.relation.toOid(),
            .object_id = relid,
            .object_sub_id = attnum,
        };
    }

    /// Construct an address for a function, procedure, or aggregate in
    /// `pg_proc`.
    pub fn function(funcid: Oid) ObjectAddress {
        return at(.function, funcid);
    }

    /// Construct an address for an extension in `pg_extension`.
    pub fn extension(extid: Oid) ObjectAddress {
        return at(.extension, extid);
    }

    /// Construct an address for a rewrite rule in `pg_rewrite`.
    pub fn rewriteRule(ruleid: Oid) ObjectAddress {
        return at(.rewrite_rule, ruleid);
    }

    /// Copy this address with a new subobject number.
    pub fn withSubId(self: *const ObjectAddress, object_sub_id: i32) ObjectAddress {
        return .{
            .class_id = self.class_id,
            .object_id = self.object_id,
            .object_sub_id = object_sub_id,
        };
    }

    /// True when both the class and object OIDs are valid.
    pub fn isValid(self: *const ObjectAddress) bool {
        return self.class_id.isValid() and self.object_id.isValid();
    }

    /// The catalog class of this address, named when it is a common class.
    pub fn class(self: *const ObjectAddress) ObjectClass {
        return @fromBackingInt(self.class_id.value);
    }

    /// Read the direct owner and namespace of the containing object. Null
    /// means the catalog row does not exist. No object lock is acquired.
    pub fn properties(self: ObjectAddress) err.Error!?ObjectProperties {
        const id = self.class_id.value;
        if (!c.is_objectclass_supported(id)) {
            return err.raise(.feature_not_supported, "unsupported object catalog", .{});
        }
        const oid_col = try guard.call(c.get_object_attnum_oid, .{id});
        if (oid_col <= 0 or try guard.call(c.get_object_oid_index, .{id}) == c.InvalidOid) {
            return err.raise(.feature_not_supported, "catalog has no object OID index", .{});
        }
        var rel: catalog.Relation = try .open(self.class_id, .access_share);
        defer rel.close();
        const row = try guard.call(c.get_catalog_object_by_oid, .{
            rel.raw, oid_col, self.object_id.value,
        }) orelse return null;
        // Both the syscache and index paths return a private heap tuple copy.
        defer c.heap_freetuple(row);
        const tuple: catalog.Tuple = .{ .raw = row, .desc = rel.raw.*.rd_att };
        const owner = try guard.call(c.get_object_attnum_owner, .{id});
        const schema = try guard.call(c.get_object_attnum_namespace, .{id});
        return .{
            .owner = if (owner > 0) try tuple.get(Oid, @intCast(owner - 1)) else null,
            .namespace = if (schema > 0) try tuple.get(Oid, @intCast(schema - 1)) else null,
        };
    }

    /// Lock a known object until transaction end. A column locks its table.
    /// This does not check existence. Recheck the object after a wait, or
    /// use resolveObjectRef to resolve a name and lock the result together.
    pub fn lock(self: ObjectAddress, mode: LockMode) err.Error!void {
        if (!self.isValid() or mode == .none) {
            return err.raise(.invalid_parameter_value, "expected an object and a lock mode", .{});
        }
        const oid = self.object_id.value;
        if (self.class() == .relation) {
            return guard.call(c.LockRelationOid, .{ oid, @backingInt(mode) });
        }
        if (self.object_sub_id != 0) {
            return err.raise(.invalid_parameter_value, "expected a whole object", .{});
        }
        const class_id = self.class_id.value;
        if (c.IsSharedRelation(class_id)) {
            return guard.call(c.LockSharedObject, .{ class_id, oid, 0, @backingInt(mode) });
        }
        return guard.call(c.LockDatabaseObject, .{ class_id, oid, 0, @backingInt(mode) });
    }

    /// The owning extension OID, or null when this object does not belong to
    /// an extension.
    pub fn extensionOid(self: *const ObjectAddress) err.Error!?Oid {
        const raw = try guard.call(c.getExtensionOfObject, .{
            self.class_id.value,
            self.object_id.value,
        });
        if (raw == c.InvalidOid) return null;
        return .{ .value = @intCast(raw) };
    }
};

/// The kind of a row in `pg_depend`.
pub const DependencyKind = enum(c.DependencyType) {
    normal = c.DEPENDENCY_NORMAL,
    auto = c.DEPENDENCY_AUTO,
    internal = c.DEPENDENCY_INTERNAL,
    partition_primary = c.DEPENDENCY_PARTITION_PRI,
    partition_secondary = c.DEPENDENCY_PARTITION_SEC,
    extension = c.DEPENDENCY_EXTENSION,
    auto_extension = c.DEPENDENCY_AUTO_EXTENSION,
};

/// One dependency row from `pg_depend`.
pub const Dependency = struct {
    kind: DependencyKind,
    dependent: ObjectAddress,
    referenced: ObjectAddress,
};

/// A row in `pg_extension`.
pub const Extension = struct {
    oid: Oid,
    /// Copied into the current memory context; valid until that context resets.
    name: []const u8,
    /// Copied into the current memory context; valid until that context resets.
    version: []const u8,
    owner: Oid,
    schema: Oid,
    relocatable: bool,
};

/// Find an extension by name. Returns null when the extension does not exist
/// and leaves no pending error. A NUL byte raises `invalid_text_representation`;
/// a name longer than PostgreSQL's `name` limit raises `name_too_long`.
pub fn findExtension(name: []const u8) err.Error!?Oid {
    var tuple = (try catalog.lookup(.extension_name, .{name})) orelse return null;
    defer tuple.release();
    const oid = try tuple.getByName(Oid, "oid");
    return oid;
}

/// Resolve an extension name to its OID. Raises `undefined_object` when the
/// extension does not exist.
pub fn extensionOid(name: []const u8) err.Error!Oid {
    if (try findExtension(name)) |ext_oid| return ext_oid;
    return err.raiseFmt(.undefined_object, "extension \"{s}\" does not exist", .{name});
}

/// List every installed extension, ordered by OID. The returned slice,
/// names, and versions are allocated in the current memory context and valid
/// until that context resets.
pub fn extensions() err.Error![]Extension {
    var rel: catalog.Relation = try .open(ObjectClass.extension.toOid(), .access_share);
    defer rel.close();
    var scan: catalog.CatalogScan = try rel.catalogScan();
    defer scan.close();
    var out: std.ArrayList(Extension) = .empty;
    while (try scan.next()) |tuple| {
        try out.append(palloc.allocator, try readExtension(tuple));
    }
    const items = try out.toOwnedSlice(palloc.allocator);
    mem.sort(Extension, items, {}, extensionLess);
    return items;
}

/// Read an extension row by OID, or null when the extension does not exist.
/// Name and version are copied into the current memory context and valid
/// until that context resets.
pub fn extensionInfo(oid: Oid) err.Error!?Extension {
    var tuple = (try catalog.lookup(.extension_oid, .{oid})) orelse return null;
    defer tuple.release();
    const info = try readExtension(tuple);
    return info;
}

fn readExtension(tuple: anytype) err.Error!Extension {
    const name_value = try tuple.getByName(types.Name, "extname");
    const name = try palloc.allocator.dupe(u8, name_value.bytes());
    const version_value = try tuple.getByName([]const u8, "extversion");
    const version = try palloc.allocator.dupe(u8, version_value);
    return .{
        .oid = try tuple.getByName(Oid, "oid"),
        .name = name,
        .version = version,
        .owner = try tuple.getByName(Oid, "extowner"),
        .schema = try tuple.getByName(Oid, "extnamespace"),
        .relocatable = try tuple.getByName(bool, "extrelocatable"),
    };
}

/// List the objects that belong to `extension_oid`, from `pg_depend`
/// extension dependency records (`deptype` `'e'`). Auto-extension records
/// (`'x'`) are dependencies, not membership, and are not included. Ordered by
/// class, object, and subobject. The returned slice lives in the current
/// memory context until it resets.
pub fn extensionMembers(extension_oid: Oid) err.Error![]ObjectAddress {
    var rel: catalog.Relation = try .open(depend_relid, .access_share);
    defer rel.close();
    var scan = try scanDepend(
        rel,
        .referenced,
        ObjectClass.extension.toOid(),
        extension_oid,
        0,
    );
    defer scan.close();
    var out: std.ArrayList(ObjectAddress) = .empty;
    while (try scan.next()) |tuple| {
        if (try tuple.getByName(i32, "refobjsubid") != 0) continue;
        const kind = try dependencyKind((try tuple.getByName(types.Char, "deptype")).value);
        if (kind != .extension) continue;
        try out.append(palloc.allocator, .{
            .class_id = try tuple.getByName(Oid, "classid"),
            .object_id = try tuple.getByName(Oid, "objid"),
            .object_sub_id = try tuple.getByName(i32, "objsubid"),
        });
    }
    const items = try out.toOwnedSlice(palloc.allocator);
    mem.sort(ObjectAddress, items, {}, addressLess);
    return items;
}

/// The dependencies recorded against `address`: objects it depends on. When
/// `object_sub_id` is 0, rows for the object and its subobjects match; a
/// positive subobject number matches exactly. Ordered by referenced object.
/// The returned slice lives in the current memory context until it resets.
pub fn dependencies(address: ObjectAddress) err.Error![]Dependency {
    return readDependencies(address, .dependent);
}

/// The objects that depend on `address`, from `pg_depend`. When
/// `object_sub_id` is 0, rows for the object and its subobjects match; a
/// positive subobject number matches exactly. Ordered by dependent object.
/// The returned slice lives in the current memory context until it resets.
pub fn dependents(address: ObjectAddress) err.Error![]Dependency {
    return readDependencies(address, .referenced);
}

const Side = enum { dependent, referenced };

fn readDependencies(address: ObjectAddress, comptime side: Side) err.Error![]Dependency {
    try validateAddress(address);
    var rel: catalog.Relation = try .open(depend_relid, .access_share);
    defer rel.close();
    var scan = try scanDepend(
        rel,
        side,
        address.class_id,
        address.object_id,
        address.object_sub_id,
    );
    defer scan.close();
    var out: std.ArrayList(Dependency) = .empty;
    while (try scan.next()) |tuple| {
        try out.append(palloc.allocator, .{
            .kind = try dependencyKind((try tuple.getByName(types.Char, "deptype")).value),
            .dependent = try readAddress(tuple, "classid", "objid", "objsubid"),
            .referenced = try readAddress(tuple, "refclassid", "refobjid", "refobjsubid"),
        });
    }
    const items = try out.toOwnedSlice(palloc.allocator);
    const less = if (side == .referenced) dependencyByDependent else dependencyByReferenced;
    mem.sort(Dependency, items, {}, less);
    return items;
}

/// Find the extension that owns `address`, or null when it is not a member.
pub fn extensionOf(address: ObjectAddress) err.Error!?Oid {
    return address.extensionOid();
}

/// Resolve a parsed DDL object reference with PostgreSQL's
/// `get_object_address`. Raises when the object does not exist.
///
/// `lock` must be a mode other than `.none`. PostgreSQL holds the requested
/// lock until the end of the transaction. When the lookup opens a relation,
/// this function closes the relation reference with `NoLock`, retaining the
/// lock. Relational subobjects such as rules, triggers, constraints, policies,
/// and publication relations acquire `AccessShareLock` on their relation in
/// PostgreSQL. Shapes that `get_object_address` does not accept raise
/// `feature_not_supported`.
pub fn resolveObjectRef(reference: nodes.ObjectRef, lock: LockMode) err.Error!ObjectAddress {
    const found = try resolveObjectRefMaybe(reference, lock, false);
    if (found) |address| return address;
    return err.raise(.undefined_object, "object does not exist", .{});
}

/// Resolve a parsed DDL object reference with PostgreSQL's
/// `get_object_address`, returning null when the object does not exist and
/// leaving no pending error.
///
/// Missing-object behavior follows PostgreSQL: some kinds, such as columns and
/// attributes, still require their relation to exist. `lock` must be a mode
/// other than `.none`; acquired locks remain held until the end of the
/// transaction, and opened relation references close with `NoLock`.
pub fn findObjectRef(reference: nodes.ObjectRef, lock: LockMode) err.Error!?ObjectAddress {
    return resolveObjectRefMaybe(reference, lock, true);
}

const ResolveTarget = union(enum) {
    relation: *c.RangeVar,
    object: *c.Node,
};

fn resolveObjectRefMaybe(
    reference: nodes.ObjectRef,
    lock: LockMode,
    missing_ok: bool,
) err.Error!?ObjectAddress {
    if (lock == .none) {
        return err.raise(
            .invalid_parameter_value,
            "object resolution requires a lock mode other than none",
            .{},
        );
    }
    const target = try resolvableTarget(reference);
    var relation: c.Relation = null;
    const address = switch (target) {
        .relation => |range| try guard.call(c.get_object_address_rv, .{
            @backingInt(reference.kind),
            range,
            null,
            &relation,
            @backingInt(lock),
            missing_ok,
        }),
        .object => |node| try guard.call(c.get_object_address, .{
            @backingInt(reference.kind),
            node,
            &relation,
            @backingInt(lock),
            missing_ok,
        }),
    };
    if (relation) |rel| {
        try guard.call(c.table_close, .{ rel, c.NoLock });
    }
    if (address.objectId == c.InvalidOid) return null;
    return .{
        .class_id = .{ .value = @intCast(address.classId) },
        .object_id = .{ .value = @intCast(address.objectId) },
        .object_sub_id = @intCast(address.objectSubId),
    };
}

fn resolvableTarget(reference: nodes.ObjectRef) err.Error!ResolveTarget {
    if (reference.raw.relation) |relation| {
        if (reference.raw.object != null) return unsupportedObjectRef();
        switch (reference.target) {
            .relation => {},
            else => return unsupportedObjectRef(),
        }
        if (!isRelationKind(reference.kind)) return unsupportedObjectRef();
        return .{ .relation = relation };
    }
    const raw = reference.raw.object orelse return unsupportedObjectRef();
    const node: nodes.Node = .{ .raw = raw };
    const tag = node.tag();
    // ALTER TYPE and ALTER DOMAIN use a name list, unlike ALTER EXTENSION
    // ADD TYPE. Normalize it as AlterTypeNamespace and AlterTypeOwner do.
    if (tag == .list and reference.target == .name and isTypeKind(reference.kind)) {
        const names: *c.List = @ptrCast(@alignCast(raw));
        const type_name = try guard.call(c.makeTypeNameFromNameList, .{names});
        return .{ .object = @ptrCast(@alignCast(type_name)) };
    }
    return switch (reference.target) {
        .relation => blk: {
            if (tag != .range_var or !isRelationKind(reference.kind)) {
                return unsupportedObjectRef();
            }
            break :blk .{ .relation = @ptrCast(@alignCast(raw)) };
        },
        .name => switch (tag) {
            .string => if (isStringNameKind(reference.kind))
                .{ .object = raw }
            else
                return unsupportedObjectRef(),
            .list => if (isListNameKind(reference.kind))
                .{ .object = raw }
            else
                return unsupportedObjectRef(),
            else => return unsupportedObjectRef(),
        },
        .type_name => if (tag == .type_name and isTypeKind(reference.kind))
            .{ .object = raw }
        else
            return unsupportedObjectRef(),
        .routine => if (tag == .object_with_args and isRoutineKind(reference.kind))
            .{ .object = raw }
        else
            return unsupportedObjectRef(),
        .access_method => if (tag == .list and isOpclassKind(reference.kind))
            .{ .object = raw }
        else
            return unsupportedObjectRef(),
        .cast => if (tag == .list and reference.kind == .cast)
            .{ .object = raw }
        else
            return unsupportedObjectRef(),
        .transform => if (tag == .list and reference.kind == .transform)
            .{ .object = raw }
        else
            return unsupportedObjectRef(),
        .large_object => if ((tag == .integer or tag == .float) and reference.kind == .large_object)
            .{ .object = raw }
        else
            return unsupportedObjectRef(),
    };
}

fn unsupportedObjectRef() err.Error {
    return err.raise(
        .feature_not_supported,
        "object reference shape cannot be resolved",
        .{},
    );
}

fn isRelationKind(kind: nodes.ObjectType) bool {
    return switch (kind) {
        .index, .sequence, .table, .view, .matview, .foreign_table => true,
        else => false,
    };
}

fn isStringNameKind(kind: nodes.ObjectType) bool {
    return switch (kind) {
        .access_method,
        .database,
        .extension,
        .tablespace,
        .role,
        .schema,
        .language,
        .fdw,
        .foreign_server,
        .event_trigger,
        .parameter_acl,
        .publication,
        .subscription,
        => true,
        else => false,
    };
}

fn isListNameKind(kind: nodes.ObjectType) bool {
    return switch (kind) {
        .table,
        .sequence,
        .view,
        .matview,
        .index,
        .foreign_table,
        .collation,
        .conversion,
        .statistic_ext,
        .tsparser,
        .tsdictionary,
        .tstemplate,
        .tsconfiguration,
        .column,
        .attribute,
        .default,
        .rule,
        .trigger,
        .tabconstraint,
        .policy,
        => true,
        else => false,
    };
}

fn isTypeKind(kind: nodes.ObjectType) bool {
    return switch (kind) {
        .type, .domain => true,
        else => false,
    };
}

fn isRoutineKind(kind: nodes.ObjectType) bool {
    return switch (kind) {
        .aggregate, .function, .procedure, .routine, .operator => true,
        else => false,
    };
}

fn isOpclassKind(kind: nodes.ObjectType) bool {
    return switch (kind) {
        .opclass, .opfamily => true,
        else => false,
    };
}

fn validateAddress(address: ObjectAddress) err.Error!void {
    if (address.object_sub_id < 0) {
        return err.raise(
            .invalid_parameter_value,
            "object_sub_id must not be negative",
            .{},
        );
    }
}

fn readAddress(
    tuple: catalog.Tuple,
    comptime class_name: []const u8,
    comptime object_name: []const u8,
    comptime sub_name: []const u8,
) err.Error!ObjectAddress {
    return .{
        .class_id = try tuple.getByName(Oid, class_name),
        .object_id = try tuple.getByName(Oid, object_name),
        .object_sub_id = try tuple.getByName(i32, sub_name),
    };
}

/// Start a prefix scan on pg_depend's depender or reference index. A zero
/// subobject id omits the trailing key so every subobject matches.
fn scanDepend(
    rel: catalog.Relation,
    comptime side: Side,
    class_id: Oid,
    object_id: Oid,
    object_sub_id: i32,
) err.Error!catalog.CatalogScan {
    const reference = side == .referenced;
    const index_id: c.Oid = @intCast(if (reference)
        c.DependReferenceIndexId
    else
        c.DependDependerIndexId);
    const base: i16 = if (reference)
        c.Anum_pg_depend_refclassid
    else
        c.Anum_pg_depend_classid;
    var values: [3]c.Datum = undefined;
    var keys: [3]c.ScanKeyData = undefined;
    values[0] = c.ObjectIdGetDatum(class_id.value);
    try guard.call(c.ScanKeyInit, .{
        &keys[0],
        base,
        c.BTEqualStrategyNumber,
        c.F_OIDEQ,
        values[0],
    });
    values[1] = c.ObjectIdGetDatum(object_id.value);
    try guard.call(c.ScanKeyInit, .{
        &keys[1],
        base + 1,
        c.BTEqualStrategyNumber,
        c.F_OIDEQ,
        values[1],
    });
    const nkeys: c_int = if (object_sub_id == 0) 2 else 3;
    if (object_sub_id != 0) {
        values[2] = c.Int32GetDatum(object_sub_id);
        try guard.call(c.ScanKeyInit, .{
            &keys[2],
            base + 2,
            c.BTEqualStrategyNumber,
            c.F_INT4EQ,
            values[2],
        });
    }
    const raw_scan = try guard.call(c.systable_beginscan, .{
        rel.raw,
        index_id,
        true,
        null,
        nkeys,
        &keys[0],
    });
    if (raw_scan == null) {
        return err.raise(.internal_error, "systable_beginscan returned null", .{});
    }
    return .{ .raw = raw_scan, .desc = rel.raw.*.rd_att, .names = &.{} };
}

fn dependencyKind(code: u8) err.Error!DependencyKind {
    return switch (code) {
        'n' => .normal,
        'a' => .auto,
        'i' => .internal,
        'P' => .partition_primary,
        'S' => .partition_secondary,
        'e' => .extension,
        'x' => .auto_extension,
        else => err.raise(.internal_error, "unknown pg_depend dependency type", .{}),
    };
}

fn extensionLess(_: void, a: Extension, b: Extension) bool {
    return a.oid.value < b.oid.value;
}

fn addressLess(_: void, a: ObjectAddress, b: ObjectAddress) bool {
    if (a.class_id.value != b.class_id.value) return a.class_id.value < b.class_id.value;
    if (a.object_id.value != b.object_id.value) return a.object_id.value < b.object_id.value;
    return a.object_sub_id < b.object_sub_id;
}

fn dependencyByReferenced(_: void, a: Dependency, b: Dependency) bool {
    if (addressOrder(&a.referenced, &b.referenced)) |result| return result;
    if (addressOrder(&a.dependent, &b.dependent)) |result| return result;
    return @backingInt(a.kind) < @backingInt(b.kind);
}

fn dependencyByDependent(_: void, a: Dependency, b: Dependency) bool {
    if (addressOrder(&a.dependent, &b.dependent)) |result| return result;
    if (addressOrder(&a.referenced, &b.referenced)) |result| return result;
    return @backingInt(a.kind) < @backingInt(b.kind);
}

fn addressOrder(a: *const ObjectAddress, b: *const ObjectAddress) ?bool {
    if (a.class_id.value != b.class_id.value) return a.class_id.value < b.class_id.value;
    if (a.object_id.value != b.object_id.value) return a.object_id.value < b.object_id.value;
    if (a.object_sub_id != b.object_sub_id) return a.object_sub_id < b.object_sub_id;
    return null;
}

test "ObjectAddress records catalog class and subobject" {
    const rel_oid: Oid = .{ .value = 42 };
    const relation: ObjectAddress = .relation(rel_oid);
    try testing.expect(relation.isValid());
    try testing.expectEqual(ObjectClass.relation, relation.class());
    try testing.expectEqual(@as(i32, 0), relation.object_sub_id);
    const column: ObjectAddress = .relationColumn(rel_oid, 2);
    try testing.expectEqual(@as(i32, 2), column.object_sub_id);
    const with_sub = relation.withSubId(3);
    try testing.expectEqual(@as(i32, 3), with_sub.object_sub_id);
    try testing.expect(!ObjectAddress.invalid.isValid());
    try testing.expect(ObjectClass.function.toOid().isValid());
    try testing.expectEqual(
        ObjectClass.function,
        ObjectClass.fromOid(ObjectClass.function.toOid()),
    );
    const function: ObjectAddress = .function(rel_oid);
    try testing.expectEqual(ObjectClass.function, function.class());
    const ext: ObjectAddress = .extension(rel_oid);
    try testing.expectEqual(ObjectClass.extension, ext.class());
    const rule: ObjectAddress = .rewriteRule(rel_oid);
    try testing.expectEqual(ObjectClass.rewrite_rule, rule.class());
}

test "dependency kinds keep auto extension distinct" {
    try testing.expect(@backingInt(DependencyKind.extension) !=
        @backingInt(DependencyKind.auto_extension));
}
