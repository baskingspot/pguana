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
const palloc = @import("palloc.zig");
const types = @import("types.zig");

pub const Oid = types.Oid;

const depend_relid: Oid = .{ .value = @intCast(c.DependRelationId) };

/// A PostgreSQL catalog relation that contains objects of a kind. Common
/// object classes have names here; any catalog OID can be represented through
/// `ObjectAddress.init`.
pub const ObjectClass = enum(c.Oid) {
    relation = c.RelationRelationId,
    attribute = c.AttributeRelationId,
    function = c.ProcedureRelationId,
    type_object = c.TypeRelationId,
    extension = c.ExtensionRelationId,
    rewrite_rule = c.RewriteRelationId,
    namespace = c.NamespaceRelationId,
    _,

    /// The catalog relation OID as a general `Oid`.
    pub fn toOid(self: ObjectClass) Oid {
        return .{ .value = @backingInt(self) };
    }

    /// The corresponding `ObjectClass` for any catalog OID.
    pub fn fromOid(class_id: Oid) ObjectClass {
        return @fromBackingInt(class_id.value);
    }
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
    name: []const u8,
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

/// List every installed extension, ordered by OID. Names and versions are
/// copied into the current memory context.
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
/// Name and version are copied into the current memory context.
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
/// class, object, and subobject.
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
pub fn dependencies(address: ObjectAddress) err.Error![]Dependency {
    return readDependencies(address, .dependent);
}

/// The objects that depend on `address`, from `pg_depend`. When
/// `object_sub_id` is 0, rows for the object and its subobjects match; a
/// positive subobject number matches exactly. Ordered by dependent object.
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
