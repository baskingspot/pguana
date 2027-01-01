//! PostgreSQL OIDs: a general reference wrapper and built-in type names.

const std = @import("std");
const testing = std.testing;

const c = @import("pguana_c");

/// A PostgreSQL OID, a 32-bit object identifier. An OID names objects in
/// different catalogs, so this type does not assume the object is a type.
pub const Oid = struct {
    value: u32,

    pub const pguana_sql_name = "oid";
    pub const invalid: Oid = .{ .value = 0 };

    pub fn isValid(self: Oid) bool {
        return self.value != 0;
    }
};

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
    role = c.AuthIdRelationId,
    publication = c.PublicationRelationId,
    event_trigger = c.EventTriggerRelationId,
    collation = c.CollationRelationId,
    operator = c.OperatorRelationId,
    operator_class = c.OperatorClassRelationId,
    operator_family = c.OperatorFamilyRelationId,
    text_search_config = c.TSConfigRelationId,
    text_search_dictionary = c.TSDictionaryRelationId,
    _,

    /// The catalog relation OID as a general `Oid`.
    pub fn toOid(self: ObjectClass) Oid {
        return .{ .value = @backingInt(self) };
    }

    /// The catalog named by a reg* type. A plain oid has no catalog.
    pub fn fromRegType(id: TypeOid) ?ObjectClass {
        return switch (id) {
            .regclass => .relation,
            .regproc, .regprocedure => .function,
            .regoper, .regoperator => .operator,
            .regtype => .type_object,
            .regconfig => .text_search_config,
            .regdictionary => .text_search_dictionary,
            .regnamespace => .namespace,
            .regrole => .role,
            .regcollation => .collation,
            else => null,
        };
    }

    /// The corresponding `ObjectClass` for any catalog OID.
    pub fn fromOid(class_id: Oid) ObjectClass {
        return @fromBackingInt(class_id.value);
    }
};

/// PostgreSQL built-in type OIDs, named by their SQL type names.
/// Unknown and extension-defined type OIDs use the non-exhaustive backing
/// value. Convert with `toOid()` and `fromOid()` to the general `Oid` type.
pub const TypeOid = enum(c.Oid) {
    invalid = 0,
    bool = c.BOOLOID,
    bytea = c.BYTEAOID,
    char = c.CHAROID,
    name = c.NAMEOID,
    int8 = c.INT8OID,
    int2 = c.INT2OID,
    int2vector = c.INT2VECTOROID,
    int4 = c.INT4OID,
    regproc = c.REGPROCOID,
    text = c.TEXTOID,
    oid = c.OIDOID,
    tid = c.TIDOID,
    xid = c.XIDOID,
    cid = c.CIDOID,
    oidvector = c.OIDVECTOROID,
    pg_ddl_command = c.PG_DDL_COMMANDOID,
    json = c.JSONOID,
    xml = c.XMLOID,
    xmlarray = c.XMLARRAYOID,
    pg_node_tree = c.PG_NODE_TREEOID,
    jsonarray = c.JSONARRAYOID,
    pg_typearray = c.PG_TYPEARRAYOID,
    table_am_handler = c.TABLE_AM_HANDLEROID,
    pg_attributearray = c.PG_ATTRIBUTEARRAYOID,
    xid8array = c.XID8ARRAYOID,
    pg_procarray = c.PG_PROCARRAYOID,
    pg_classarray = c.PG_CLASSARRAYOID,
    index_am_handler = c.INDEX_AM_HANDLEROID,
    point = c.POINTOID,
    lseg = c.LSEGOID,
    path = c.PATHOID,
    box = c.BOXOID,
    polygon = c.POLYGONOID,
    line = c.LINEOID,
    linearray = c.LINEARRAYOID,
    cidr = c.CIDROID,
    cidrarray = c.CIDRARRAYOID,
    float4 = c.FLOAT4OID,
    float8 = c.FLOAT8OID,
    unknown = c.UNKNOWNOID,
    circle = c.CIRCLEOID,
    circlearray = c.CIRCLEARRAYOID,
    macaddr8 = c.MACADDR8OID,
    macaddr8array = c.MACADDR8ARRAYOID,
    money = c.MONEYOID,
    moneyarray = c.MONEYARRAYOID,
    macaddr = c.MACADDROID,
    inet = c.INETOID,
    boolarray = c.BOOLARRAYOID,
    byteaarray = c.BYTEAARRAYOID,
    chararray = c.CHARARRAYOID,
    namearray = c.NAMEARRAYOID,
    int2array = c.INT2ARRAYOID,
    int2vectorarray = c.INT2VECTORARRAYOID,
    int4array = c.INT4ARRAYOID,
    regprocarray = c.REGPROCARRAYOID,
    textarray = c.TEXTARRAYOID,
    tidarray = c.TIDARRAYOID,
    xidarray = c.XIDARRAYOID,
    cidarray = c.CIDARRAYOID,
    oidvectorarray = c.OIDVECTORARRAYOID,
    bpchararray = c.BPCHARARRAYOID,
    varchararray = c.VARCHARARRAYOID,
    int8array = c.INT8ARRAYOID,
    pointarray = c.POINTARRAYOID,
    lsegarray = c.LSEGARRAYOID,
    patharray = c.PATHARRAYOID,
    boxarray = c.BOXARRAYOID,
    float4array = c.FLOAT4ARRAYOID,
    float8array = c.FLOAT8ARRAYOID,
    polygonarray = c.POLYGONARRAYOID,
    oidarray = c.OIDARRAYOID,
    aclitem = c.ACLITEMOID,
    aclitemarray = c.ACLITEMARRAYOID,
    macaddrarray = c.MACADDRARRAYOID,
    inetarray = c.INETARRAYOID,
    bpchar = c.BPCHAROID,
    varchar = c.VARCHAROID,
    date = c.DATEOID,
    time = c.TIMEOID,
    timestamp = c.TIMESTAMPOID,
    timestamparray = c.TIMESTAMPARRAYOID,
    datearray = c.DATEARRAYOID,
    timearray = c.TIMEARRAYOID,
    timestamptz = c.TIMESTAMPTZOID,
    timestamptzarray = c.TIMESTAMPTZARRAYOID,
    interval = c.INTERVALOID,
    intervalarray = c.INTERVALARRAYOID,
    numericarray = c.NUMERICARRAYOID,
    cstringarray = c.CSTRINGARRAYOID,
    timetz = c.TIMETZOID,
    timetzarray = c.TIMETZARRAYOID,
    bit = c.BITOID,
    bitarray = c.BITARRAYOID,
    varbit = c.VARBITOID,
    varbitarray = c.VARBITARRAYOID,
    numeric = c.NUMERICOID,
    refcursor = c.REFCURSOROID,
    refcursorarray = c.REFCURSORARRAYOID,
    regprocedure = c.REGPROCEDUREOID,
    regoper = c.REGOPEROID,
    regoperator = c.REGOPERATOROID,
    regclass = c.REGCLASSOID,
    regtype = c.REGTYPEOID,
    regprocedurearray = c.REGPROCEDUREARRAYOID,
    regoperarray = c.REGOPERARRAYOID,
    regoperatorarray = c.REGOPERATORARRAYOID,
    regclassarray = c.REGCLASSARRAYOID,
    regtypearray = c.REGTYPEARRAYOID,
    record = c.RECORDOID,
    cstring = c.CSTRINGOID,
    any = c.ANYOID,
    anyarray = c.ANYARRAYOID,
    void = c.VOIDOID,
    trigger = c.TRIGGEROID,
    language_handler = c.LANGUAGE_HANDLEROID,
    internal = c.INTERNALOID,
    anyelement = c.ANYELEMENTOID,
    recordarray = c.RECORDARRAYOID,
    anynonarray = c.ANYNONARRAYOID,
    txid_snapshotarray = c.TXID_SNAPSHOTARRAYOID,
    uuid = c.UUIDOID,
    uuidarray = c.UUIDARRAYOID,
    txid_snapshot = c.TXID_SNAPSHOTOID,
    fdw_handler = c.FDW_HANDLEROID,
    pg_lsn = c.PG_LSNOID,
    pg_lsnarray = c.PG_LSNARRAYOID,
    tsm_handler = c.TSM_HANDLEROID,
    pg_ndistinct = c.PG_NDISTINCTOID,
    pg_dependencies = c.PG_DEPENDENCIESOID,
    anyenum = c.ANYENUMOID,
    tsvector = c.TSVECTOROID,
    tsquery = c.TSQUERYOID,
    gtsvector = c.GTSVECTOROID,
    tsvectorarray = c.TSVECTORARRAYOID,
    gtsvectorarray = c.GTSVECTORARRAYOID,
    tsqueryarray = c.TSQUERYARRAYOID,
    regconfig = c.REGCONFIGOID,
    regconfigarray = c.REGCONFIGARRAYOID,
    regdictionary = c.REGDICTIONARYOID,
    regdictionaryarray = c.REGDICTIONARYARRAYOID,
    jsonb = c.JSONBOID,
    jsonbarray = c.JSONBARRAYOID,
    anyrange = c.ANYRANGEOID,
    event_trigger = c.EVENT_TRIGGEROID,
    int4range = c.INT4RANGEOID,
    int4rangearray = c.INT4RANGEARRAYOID,
    numrange = c.NUMRANGEOID,
    numrangearray = c.NUMRANGEARRAYOID,
    tsrange = c.TSRANGEOID,
    tsrangearray = c.TSRANGEARRAYOID,
    tstzrange = c.TSTZRANGEOID,
    tstzrangearray = c.TSTZRANGEARRAYOID,
    daterange = c.DATERANGEOID,
    daterangearray = c.DATERANGEARRAYOID,
    int8range = c.INT8RANGEOID,
    int8rangearray = c.INT8RANGEARRAYOID,
    jsonpath = c.JSONPATHOID,
    jsonpatharray = c.JSONPATHARRAYOID,
    regnamespace = c.REGNAMESPACEOID,
    regnamespacearray = c.REGNAMESPACEARRAYOID,
    regrole = c.REGROLEOID,
    regrolearray = c.REGROLEARRAYOID,
    regcollation = c.REGCOLLATIONOID,
    regcollationarray = c.REGCOLLATIONARRAYOID,
    int4multirange = c.INT4MULTIRANGEOID,
    nummultirange = c.NUMMULTIRANGEOID,
    tsmultirange = c.TSMULTIRANGEOID,
    tstzmultirange = c.TSTZMULTIRANGEOID,
    datemultirange = c.DATEMULTIRANGEOID,
    int8multirange = c.INT8MULTIRANGEOID,
    anymultirange = c.ANYMULTIRANGEOID,
    anycompatiblemultirange = c.ANYCOMPATIBLEMULTIRANGEOID,
    pg_brin_bloom_summary = c.PG_BRIN_BLOOM_SUMMARYOID,
    pg_brin_minmax_multi_summary = c.PG_BRIN_MINMAX_MULTI_SUMMARYOID,
    pg_mcv_list = c.PG_MCV_LISTOID,
    pg_snapshot = c.PG_SNAPSHOTOID,
    pg_snapshotarray = c.PG_SNAPSHOTARRAYOID,
    xid8 = c.XID8OID,
    anycompatible = c.ANYCOMPATIBLEOID,
    anycompatiblearray = c.ANYCOMPATIBLEARRAYOID,
    anycompatiblenonarray = c.ANYCOMPATIBLENONARRAYOID,
    anycompatiblerange = c.ANYCOMPATIBLERANGEOID,
    int4multirangearray = c.INT4MULTIRANGEARRAYOID,
    nummultirangearray = c.NUMMULTIRANGEARRAYOID,
    tsmultirangearray = c.TSMULTIRANGEARRAYOID,
    tstzmultirangearray = c.TSTZMULTIRANGEARRAYOID,
    datemultirangearray = c.DATEMULTIRANGEARRAYOID,
    int8multirangearray = c.INT8MULTIRANGEARRAYOID,
    _,

    /// Convert this type OID to a general PostgreSQL OID.
    pub fn toOid(self: TypeOid) Oid {
        return .{ .value = @backingInt(self) };
    }

    /// Recover a type OID from a general OID. Unknown values stay in the
    /// non-exhaustive backing value and round-trip through `toOid()`.
    pub fn fromOid(value: Oid) TypeOid {
        return @fromBackingInt(value.value);
    }
};

test "Oid and TypeOid round-trip" {
    try testing.expectEqual(
        @as(u32, @intCast(c.EVENT_TRIGGEROID)),
        TypeOid.event_trigger.toOid().value,
    );
    try testing.expectEqual(Oid.invalid, TypeOid.invalid.toOid());
    try testing.expectEqual(
        @as(u32, @intCast(c.UNKNOWNOID)),
        TypeOid.unknown.toOid().value,
    );
    try testing.expectEqual(Oid.invalid, Oid.invalid);
    try testing.expect(!Oid.invalid.isValid());
    try testing.expect(TypeOid.event_trigger.toOid().isValid());
    const custom: Oid = .{ .value = 0xdeed_beef };
    try testing.expectEqual(custom, TypeOid.fromOid(custom).toOid());
    try testing.expectEqual(TypeOid.int4, TypeOid.fromOid(TypeOid.int4.toOid()));
}

test "reg aliases identify the catalog, not the SQL value type" {
    try testing.expectEqual(ObjectClass.function, ObjectClass.fromRegType(.regprocedure).?);
    try testing.expectEqual(ObjectClass.operator, ObjectClass.fromRegType(.regoper).?);
    try testing.expectEqual(ObjectClass.role, ObjectClass.fromRegType(.regrole).?);
    try testing.expect(ObjectClass.fromRegType(.oid) == null);
    try testing.expect(ObjectClass.fromRegType(.regclassarray) == null);
}
