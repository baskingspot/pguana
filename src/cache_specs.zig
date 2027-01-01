//! Syscache key signatures derived from the public PostgreSQL catalog headers.
//! Generated from syscache_info.h, catalog/*_d.h and the catalog index definitions.

const c = @import("pguana_c");

pub const KeyKind = enum { oid, name, int2, int4, char, bool };

pub const KeySpec = struct {
    attnum: i16,
    kind: KeyKind,
};

pub const Spec = struct {
    relation_id: c_int,
    index_id: c_int,
    keys: []const KeySpec,
};

pub fn specFor(cache: c_int) ?Spec {
    return switch (cache) {
        c.AGGFNOID => .{
            .relation_id = c.AggregateRelationId,
            .index_id = c.AggregateFnoidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.AMNAME => .{
            .relation_id = c.AccessMethodRelationId,
            .index_id = c.AmNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.AMOID => .{
            .relation_id = c.AccessMethodRelationId,
            .index_id = c.AmOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.AMOPOPID => .{
            .relation_id = c.AccessMethodOperatorRelationId,
            .index_id = c.AccessMethodOperatorIndexId,
            .keys = &.{
                .{ .attnum = 7, .kind = .oid },
                .{ .attnum = 6, .kind = .char },
                .{ .attnum = 2, .kind = .oid },
            },
        },
        c.AMOPSTRATEGY => .{
            .relation_id = c.AccessMethodOperatorRelationId,
            .index_id = c.AccessMethodStrategyIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .oid },
                .{ .attnum = 3, .kind = .oid },
                .{ .attnum = 4, .kind = .oid },
                .{ .attnum = 5, .kind = .int2 },
            },
        },
        c.AMPROCNUM => .{
            .relation_id = c.AccessMethodProcedureRelationId,
            .index_id = c.AccessMethodProcedureIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .oid },
                .{ .attnum = 3, .kind = .oid },
                .{ .attnum = 4, .kind = .oid },
                .{ .attnum = 5, .kind = .int2 },
            },
        },
        c.ATTNAME => .{
            .relation_id = c.AttributeRelationId,
            .index_id = c.AttributeRelidNameIndexId,
            .keys = &.{ .{ .attnum = 1, .kind = .oid }, .{ .attnum = 2, .kind = .name } },
        },
        c.ATTNUM => .{
            .relation_id = c.AttributeRelationId,
            .index_id = c.AttributeRelidNumIndexId,
            .keys = &.{ .{ .attnum = 1, .kind = .oid }, .{ .attnum = 5, .kind = .int2 } },
        },
        c.AUTHMEMMEMROLE => .{
            .relation_id = c.AuthMemRelationId,
            .index_id = c.AuthMemMemRoleIndexId,
            .keys = &.{
                .{ .attnum = 3, .kind = .oid },
                .{ .attnum = 2, .kind = .oid },
                .{ .attnum = 4, .kind = .oid },
            },
        },
        c.AUTHMEMROLEMEM => .{
            .relation_id = c.AuthMemRelationId,
            .index_id = c.AuthMemRoleMemIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .oid },
                .{ .attnum = 3, .kind = .oid },
                .{ .attnum = 4, .kind = .oid },
            },
        },
        c.AUTHNAME => .{
            .relation_id = c.AuthIdRelationId,
            .index_id = c.AuthIdRolnameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.AUTHOID => .{
            .relation_id = c.AuthIdRelationId,
            .index_id = c.AuthIdOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.CASTSOURCETARGET => .{
            .relation_id = c.CastRelationId,
            .index_id = c.CastSourceTargetIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .oid }, .{ .attnum = 3, .kind = .oid } },
        },
        c.CLAAMNAMENSP => .{
            .relation_id = c.OperatorClassRelationId,
            .index_id = c.OpclassAmNameNspIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .oid },
                .{ .attnum = 3, .kind = .name },
                .{ .attnum = 4, .kind = .oid },
            },
        },
        c.CLAOID => .{
            .relation_id = c.OperatorClassRelationId,
            .index_id = c.OpclassOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.COLLNAMEENCNSP => .{
            .relation_id = c.CollationRelationId,
            .index_id = c.CollationNameEncNspIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .name },
                .{ .attnum = 7, .kind = .int4 },
                .{ .attnum = 3, .kind = .oid },
            },
        },
        c.COLLOID => .{
            .relation_id = c.CollationRelationId,
            .index_id = c.CollationOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.CONDEFAULT => .{
            .relation_id = c.ConversionRelationId,
            .index_id = c.ConversionDefaultIndexId,
            .keys = &.{
                .{ .attnum = 3, .kind = .oid },
                .{ .attnum = 5, .kind = .int4 },
                .{ .attnum = 6, .kind = .int4 },
                .{ .attnum = 1, .kind = .oid },
            },
        },
        c.CONNAMENSP => .{
            .relation_id = c.ConversionRelationId,
            .index_id = c.ConversionNameNspIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .name }, .{ .attnum = 3, .kind = .oid } },
        },
        c.CONSTROID => .{
            .relation_id = c.ConstraintRelationId,
            .index_id = c.ConstraintOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.CONVOID => .{
            .relation_id = c.ConversionRelationId,
            .index_id = c.ConversionOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.DATABASEOID => .{
            .relation_id = c.DatabaseRelationId,
            .index_id = c.DatabaseOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.DEFACLROLENSPOBJ => .{
            .relation_id = c.DefaultAclRelationId,
            .index_id = c.DefaultAclRoleNspObjIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .oid },
                .{ .attnum = 3, .kind = .oid },
                .{ .attnum = 4, .kind = .char },
            },
        },
        c.ENUMOID => .{
            .relation_id = c.EnumRelationId,
            .index_id = c.EnumOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.ENUMTYPOIDNAME => .{
            .relation_id = c.EnumRelationId,
            .index_id = c.EnumTypIdLabelIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .oid }, .{ .attnum = 4, .kind = .name } },
        },
        c.EVENTTRIGGERNAME => .{
            .relation_id = c.EventTriggerRelationId,
            .index_id = c.EventTriggerNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.EVENTTRIGGEROID => .{
            .relation_id = c.EventTriggerRelationId,
            .index_id = c.EventTriggerOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.EXTENSIONNAME => .{
            .relation_id = c.ExtensionRelationId,
            .index_id = c.ExtensionNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.EXTENSIONOID => .{
            .relation_id = c.ExtensionRelationId,
            .index_id = c.ExtensionOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.FOREIGNDATAWRAPPERNAME => .{
            .relation_id = c.ForeignDataWrapperRelationId,
            .index_id = c.ForeignDataWrapperNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.FOREIGNDATAWRAPPEROID => .{
            .relation_id = c.ForeignDataWrapperRelationId,
            .index_id = c.ForeignDataWrapperOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.FOREIGNSERVERNAME => .{
            .relation_id = c.ForeignServerRelationId,
            .index_id = c.ForeignServerNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.FOREIGNSERVEROID => .{
            .relation_id = c.ForeignServerRelationId,
            .index_id = c.ForeignServerOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.FOREIGNTABLEREL => .{
            .relation_id = c.ForeignTableRelationId,
            .index_id = c.ForeignTableRelidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.INDEXRELID => .{
            .relation_id = c.IndexRelationId,
            .index_id = c.IndexRelidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.LANGNAME => .{
            .relation_id = c.LanguageRelationId,
            .index_id = c.LanguageNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.LANGOID => .{
            .relation_id = c.LanguageRelationId,
            .index_id = c.LanguageOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.NAMESPACENAME => .{
            .relation_id = c.NamespaceRelationId,
            .index_id = c.NamespaceNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.NAMESPACEOID => .{
            .relation_id = c.NamespaceRelationId,
            .index_id = c.NamespaceOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.OPERNAMENSP => .{
            .relation_id = c.OperatorRelationId,
            .index_id = c.OperatorNameNspIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .name },
                .{ .attnum = 8, .kind = .oid },
                .{ .attnum = 9, .kind = .oid },
                .{ .attnum = 3, .kind = .oid },
            },
        },
        c.OPEROID => .{
            .relation_id = c.OperatorRelationId,
            .index_id = c.OperatorOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.OPFAMILYAMNAMENSP => .{
            .relation_id = c.OperatorFamilyRelationId,
            .index_id = c.OpfamilyAmNameNspIndexId,
            .keys = &.{
                .{ .attnum = 2, .kind = .oid },
                .{ .attnum = 3, .kind = .name },
                .{ .attnum = 4, .kind = .oid },
            },
        },
        c.OPFAMILYOID => .{
            .relation_id = c.OperatorFamilyRelationId,
            .index_id = c.OpfamilyOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.PARAMETERACLOID => .{
            .relation_id = c.ParameterAclRelationId,
            .index_id = c.ParameterAclOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.PARTRELID => .{
            .relation_id = c.PartitionedRelationId,
            .index_id = c.PartitionedRelidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.PROCOID => .{
            .relation_id = c.ProcedureRelationId,
            .index_id = c.ProcedureOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.PUBLICATIONNAME => .{
            .relation_id = c.PublicationRelationId,
            .index_id = c.PublicationNameIndexId,
            .keys = &.{.{ .attnum = 2, .kind = .name }},
        },
        c.PUBLICATIONNAMESPACE => .{
            .relation_id = c.PublicationNamespaceRelationId,
            .index_id = c.PublicationNamespaceObjectIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.PUBLICATIONNAMESPACEMAP => .{
            .relation_id = c.PublicationNamespaceRelationId,
            .index_id = c.PublicationNamespacePnnspidPnpubidIndexId,
            .keys = &.{ .{ .attnum = 3, .kind = .oid }, .{ .attnum = 2, .kind = .oid } },
        },
        c.PUBLICATIONOID => .{
            .relation_id = c.PublicationRelationId,
            .index_id = c.PublicationObjectIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.PUBLICATIONREL => .{
            .relation_id = c.PublicationRelRelationId,
            .index_id = c.PublicationRelObjectIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.PUBLICATIONRELMAP => .{
            .relation_id = c.PublicationRelRelationId,
            .index_id = c.PublicationRelPrrelidPrpubidIndexId,
            .keys = &.{ .{ .attnum = 3, .kind = .oid }, .{ .attnum = 2, .kind = .oid } },
        },
        c.RANGEMULTIRANGE => .{
            .relation_id = c.RangeRelationId,
            .index_id = c.RangeMultirangeTypidIndexId,
            .keys = &.{.{ .attnum = 3, .kind = .oid }},
        },
        c.RANGETYPE => .{
            .relation_id = c.RangeRelationId,
            .index_id = c.RangeTypidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.RELNAMENSP => .{
            .relation_id = c.RelationRelationId,
            .index_id = c.ClassNameNspIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .name }, .{ .attnum = 3, .kind = .oid } },
        },
        c.RELOID => .{
            .relation_id = c.RelationRelationId,
            .index_id = c.ClassOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.REPLORIGIDENT => .{
            .relation_id = c.ReplicationOriginRelationId,
            .index_id = c.ReplicationOriginIdentIndex,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.RULERELNAME => .{
            .relation_id = c.RewriteRelationId,
            .index_id = c.RewriteRelRulenameIndexId,
            .keys = &.{ .{ .attnum = 3, .kind = .oid }, .{ .attnum = 2, .kind = .name } },
        },
        c.SEQRELID => .{
            .relation_id = c.SequenceRelationId,
            .index_id = c.SequenceRelidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.STATEXTDATASTXOID => .{
            .relation_id = c.StatisticExtDataRelationId,
            .index_id = c.StatisticExtDataStxoidInhIndexId,
            .keys = &.{ .{ .attnum = 1, .kind = .oid }, .{ .attnum = 2, .kind = .bool } },
        },
        c.STATEXTNAMENSP => .{
            .relation_id = c.StatisticExtRelationId,
            .index_id = c.StatisticExtNameIndexId,
            .keys = &.{ .{ .attnum = 3, .kind = .name }, .{ .attnum = 4, .kind = .oid } },
        },
        c.STATEXTOID => .{
            .relation_id = c.StatisticExtRelationId,
            .index_id = c.StatisticExtOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.STATRELATTINH => .{
            .relation_id = c.StatisticRelationId,
            .index_id = c.StatisticRelidAttnumInhIndexId,
            .keys = &.{
                .{ .attnum = 1, .kind = .oid },
                .{ .attnum = 2, .kind = .int2 },
                .{ .attnum = 3, .kind = .bool },
            },
        },
        c.SUBSCRIPTIONNAME => .{
            .relation_id = c.SubscriptionRelationId,
            .index_id = c.SubscriptionNameIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .oid }, .{ .attnum = 4, .kind = .name } },
        },
        c.SUBSCRIPTIONOID => .{
            .relation_id = c.SubscriptionRelationId,
            .index_id = c.SubscriptionObjectIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.SUBSCRIPTIONRELMAP => .{
            .relation_id = c.SubscriptionRelRelationId,
            .index_id = c.SubscriptionRelSrrelidSrsubidIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .oid }, .{ .attnum = 1, .kind = .oid } },
        },
        c.TABLESPACEOID => .{
            .relation_id = c.TableSpaceRelationId,
            .index_id = c.TablespaceOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.TRFOID => .{
            .relation_id = c.TransformRelationId,
            .index_id = c.TransformOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.TRFTYPELANG => .{
            .relation_id = c.TransformRelationId,
            .index_id = c.TransformTypeLangIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .oid }, .{ .attnum = 3, .kind = .oid } },
        },
        c.TSCONFIGMAP => .{
            .relation_id = c.TSConfigMapRelationId,
            .index_id = c.TSConfigMapIndexId,
            .keys = &.{
                .{ .attnum = 1, .kind = .oid },
                .{ .attnum = 2, .kind = .int4 },
                .{ .attnum = 3, .kind = .int4 },
            },
        },
        c.TSCONFIGNAMENSP => .{
            .relation_id = c.TSConfigRelationId,
            .index_id = c.TSConfigNameNspIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .name }, .{ .attnum = 3, .kind = .oid } },
        },
        c.TSCONFIGOID => .{
            .relation_id = c.TSConfigRelationId,
            .index_id = c.TSConfigOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.TSDICTNAMENSP => .{
            .relation_id = c.TSDictionaryRelationId,
            .index_id = c.TSDictionaryNameNspIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .name }, .{ .attnum = 3, .kind = .oid } },
        },
        c.TSDICTOID => .{
            .relation_id = c.TSDictionaryRelationId,
            .index_id = c.TSDictionaryOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.TSPARSERNAMENSP => .{
            .relation_id = c.TSParserRelationId,
            .index_id = c.TSParserNameNspIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .name }, .{ .attnum = 3, .kind = .oid } },
        },
        c.TSPARSEROID => .{
            .relation_id = c.TSParserRelationId,
            .index_id = c.TSParserOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.TSTEMPLATENAMENSP => .{
            .relation_id = c.TSTemplateRelationId,
            .index_id = c.TSTemplateNameNspIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .name }, .{ .attnum = 3, .kind = .oid } },
        },
        c.TSTEMPLATEOID => .{
            .relation_id = c.TSTemplateRelationId,
            .index_id = c.TSTemplateOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.TYPENAMENSP => .{
            .relation_id = c.TypeRelationId,
            .index_id = c.TypeNameNspIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .name }, .{ .attnum = 3, .kind = .oid } },
        },
        c.TYPEOID => .{
            .relation_id = c.TypeRelationId,
            .index_id = c.TypeOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.USERMAPPINGOID => .{
            .relation_id = c.UserMappingRelationId,
            .index_id = c.UserMappingOidIndexId,
            .keys = &.{.{ .attnum = 1, .kind = .oid }},
        },
        c.USERMAPPINGUSERSERVER => .{
            .relation_id = c.UserMappingRelationId,
            .index_id = c.UserMappingUserServerIndexId,
            .keys = &.{ .{ .attnum = 2, .kind = .oid }, .{ .attnum = 3, .kind = .oid } },
        },
        else => null,
    };
}
