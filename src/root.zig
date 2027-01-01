//! Write PostgreSQL extensions in Zig.
//!
//! `pguana.extension` declares the SQL surface: functions, types, raw SQL
//! blocks, and the C symbols PostgreSQL loads. `pguana.c` is the translated
//! PostgreSQL header surface; `pguana.guard.call` runs a fallible C call with
//! an exception frame so errors unwind as Zig errors.

const std = @import("std");
const mem = std.mem;
const shim = @import("shim.zig");
const custom = @import("custom.zig");
const ext = @import("ext.zig");
const tests_mod = @import("tests.zig");
const types = @import("types.zig");

/// The translated PostgreSQL 18 or 19 headers, built into the extension.
pub const c = @import("pguana_c");
/// `PG_VERSION_NUM` of the headers this extension was built against.
pub const pg_version = c.PG_VERSION_NUM;
/// Size of a PostgreSQL data page in bytes (BLCKSZ), not the WAL block size.
pub const block_size: usize = c.BLCKSZ;

/// Borrow the server's data directory, or null before backend initialization.
/// The returned slice names the server's `DataDir` string directly and stays
/// valid for the backend lifetime; it does not check SQL privileges, so do not
/// expose the path to unprivileged SQL callers.
pub fn dataDirectory() ?[:0]const u8 {
    const path: [*:0]const u8 = @ptrCast(c.DataDir orelse return null);
    return mem.span(path);
}

/// Service pending backend interrupts at a safe point in a long loop.
/// Propagate errors so defers run before PostgreSQL handles cancellation.
pub fn checkForInterrupts() Error!void {
    if (shim.pguana_interrupts_pending()) try guard.call(c.ProcessInterrupts, .{});
}

// Extension declaration.
pub const Arg = ext.Arg;
pub const ArgOptions = ext.ArgOptions;
pub const Default = ext.Default;
pub const SqlBlock = ext.SqlBlock;
pub const arg = ext.arg;
pub const default = ext.default;
pub const extension = ext.extension;
pub const function = ext.function;
pub const Parallel = ext.Parallel;
pub const sql = ext.sql;
pub const sqlDefault = ext.sqlDefault;
pub const symbol = ext.symbol;
pub const hookFn = @import("hook.zig").hookFn;
pub const hooks = @import("hook.zig");
pub const Command = hooks.Command;
pub const ExecutorCheckPermsArgs = hooks.executor_check_perms.Args;
pub const ExecutorCheckPermsHandler = hooks.executor_check_perms.Handler;
/// Arguments passed to an `ExecutorRun` hook. The plan borrows the hook call.
pub const ExecutorRunArgs = hooks.executor_run.Args;
pub const FunctionEvent = hooks.fmgr.Event;
pub const FunctionHookArgs = hooks.fmgr.Args;
pub const FunctionHookOrder = hooks.fmgr.Order;
/// Arguments passed to an `object_access` hook. Payloads expire when the hook
/// returns.
pub const ObjectAccessArgs = hooks.object_access.Args;
pub const ObjectAccessDrop = hooks.object_access.Drop;
pub const ObjectAccessEvent = hooks.object_access.Event;
pub const ObjectAccessNamespaceSearch = hooks.object_access.NamespaceSearch;
pub const ObjectAccessPostAlter = hooks.object_access.PostAlter;
pub const ObjectAccessPostCreate = hooks.object_access.PostCreate;
pub const PermissionDecision = hooks.executor_check_perms.Decision;
pub const PermissionEvent = hooks.executor_check_perms.Event;
pub const PermissionInfo = hooks.executor_check_perms.PermissionInfo;
/// Arguments passed to a `post_parse_analyze` hook. Borrows the analyzed tree
/// for the hook call.
pub const PostParseAnalyzeArgs = hooks.post_parse_analyze.Args;
/// Arguments passed to a `ProcessUtility` hook. The statement borrows the
/// plan for the hook call.
pub const ProcessUtilityArgs = hooks.process_utility.Args;
pub const RangeKind = hooks.executor_check_perms.RangeKind;
pub const RangeTableEntry = hooks.executor_check_perms.RangeTableEntry;
pub const RelationOperation = hooks.executor_check_perms.Operation;
pub const RelationOperations = hooks.executor_check_perms.Operations;
pub const print = @import("cstr.zig").print;
pub const Security = ext.Security;
pub const Strict = ext.Strict;
pub const Volatility = ext.Volatility;

// Custom types.
pub const alias = custom.alias;
pub const base = custom.base;
pub const composite = custom.composite;
pub const enumType = custom.enumType;

// Value types.
pub const AnyArray = types.AnyArray;
pub const AnyElement = types.AnyElement;
pub const Array = types.Array;
pub const Bytea = types.Bytea;
pub const Char = types.Char;
pub const Date = types.Date;
pub const FnCall = types.FnCall;
pub const Interval = types.Interval;
/// A borrowed `json` datum. `.bytes()` returns its text in the current memory
/// context.
pub const Json = types.Json;
/// A borrowed `jsonb` datum. `.bytes()` returns canonical text in the current
/// memory context.
pub const Jsonb = types.Jsonb;
pub const Lsn = types.Lsn;
pub const Name = types.Name;
/// A borrowed `numeric` datum. `.bytes()` returns decimal text in the current
/// memory context.
pub const Numeric = types.Numeric;
pub const Oid = types.Oid;
pub const TypeOid = types.TypeOid;
pub const SetOf = types.SetOf;
/// Five-byte SQLSTATE, including codes defined by extensions.
pub const SqlState = @import("pg").sqlstate.SqlState;
pub const Table = types.Table;
pub const Text = types.Text;
pub const Time = types.Time;
pub const TimeTz = types.TimeTz;
pub const Timestamp = types.Timestamp;
pub const TimestampTz = types.TimestampTz;
pub const Uuid = types.Uuid;
pub const Xid = types.Xid;
/// The SQL type name for a Zig type, or a compile error when unsupported.
pub const sqlType = types.sqlType;

// Objects, extensions, and dependencies.
pub const objects = @import("objects.zig");
pub const ObjectAddress = objects.ObjectAddress;
pub const ObjectProperties = objects.ObjectProperties;
pub const ObjectClass = objects.ObjectClass;
pub const Dependency = objects.Dependency;
pub const DependencyKind = objects.DependencyKind;
pub const Extension = objects.Extension;
pub const findExtension = objects.findExtension;
pub const extensionOid = objects.extensionOid;
pub const extensions = objects.extensions;
pub const extensionInfo = objects.extensionInfo;
pub const extensionMembers = objects.extensionMembers;
pub const dependencies = objects.dependencies;
pub const dependents = objects.dependents;
pub const extensionOf = objects.extensionOf;
pub const findObjectRef = objects.findObjectRef;
pub const resolveObjectRef = objects.resolveObjectRef;

// Runtime.
pub const bgworker = @import("bgworker.zig");
pub const guc = @import("guc.zig");
/// Module path for the error API. The documented entry points are the root
/// names (`pguana.raise`, `pguana.currentError`, `pguana.consumeError`, and
/// their siblings); this namespace stays available for compatibility.
pub const err = @import("err.zig");
/// The error set returned by pguana operations: a pending PostgreSQL error or
/// an allocation failure.
pub const Error = err.Error;
/// The last caught PostgreSQL error report. Message, detail, and hint borrow
/// the pending error slot and expire when the report changes or is cleared.
pub const ErrorReport = err.Report;
/// Optional detail and hint for `raise`, `fail`, or a GUC rejection.
pub const RaiseOptions = err.RaiseOptions;
/// Record a PostgreSQL error report and return `error.PgError`.
pub const raise = err.raise;
/// Format a message into the pending error slot and return `error.PgError`.
pub const raiseFmt = err.raiseFmt;
/// Record a PostgreSQL error report and raise it immediately.
pub const fail = err.fail;
/// Format and raise a PostgreSQL error immediately.
pub const failFmt = err.failFmt;
/// Re-raise the pending error slot as a PostgreSQL `ERROR`.
pub const rethrow = err.rethrow;
/// Record an arbitrary Zig error in the pending slot as `error.PgError`.
pub const recordError = err.record;
/// Return the pending PostgreSQL error report.
pub const currentError = err.current;
/// Clear a matching, recoverable PostgreSQL error and return true.
pub const consumeError = err.consume;
/// Discard a handled error report.
pub const clearError = err.clear;
pub const GucScope = guc.Scope;
pub const GucSource = guc.Source;
pub const GucCheckResult = guc.CheckResult;
pub const GucRejection = guc.Rejection;
pub const guard = @import("guard.zig");
pub const log = @import("log.zig");
pub const palloc = @import("palloc.zig");
pub const allocator = palloc.allocator;
pub const MemoryContext = palloc.MemoryContext;
/// Panic handler that reports `panic: <message>` as a PostgreSQL error when
/// called inside a backend, or writes to stderr and aborts otherwise.
pub const panic = @import("panic.zig").panic;
pub const role = @import("role.zig");
pub const RolePrivilege = role.Privilege;

// Names and relations.
pub const namespace = @import("namespace.zig");
pub const QualifiedName = namespace.QualifiedName;
pub const RangeVar = namespace.RangeVar;
pub const SearchPath = namespace.SearchPath;
pub const SearchPathScope = namespace.SearchPathScope;
pub const LockMode = @import("lock.zig").LockMode;
pub const MissingName = namespace.MissingName;
pub const findNamespace = namespace.findNamespace;
pub const namespaceOid = namespace.namespaceOid;
pub const findNamespaceName = namespace.findNamespaceName;
pub const namespaceName = namespace.namespaceName;
pub const searchPath = namespace.searchPath;
pub const quoteIdentifier = namespace.quoteIdentifier;
pub const findRelation = namespace.findRelation;
pub const relationOid = namespace.relationOid;
pub const findFunction = namespace.findFunction;
pub const findTextSearchConfig = namespace.findTextSearchConfig;
pub const currentTextSearchConfig = namespace.currentTextSearchConfig;
pub const findTextSearchDictionary = namespace.findTextSearchDictionary;
pub const findCollation = namespace.findCollation;
pub const functionOid = namespace.functionOid;
pub const txn = @import("txn.zig");
pub const Snapshot = txn.Snapshot;
pub const inTransaction = txn.inTransaction;
pub const inTransactionBlock = txn.inTransactionBlock;
pub const currentExtensionOid = txn.currentExtensionOid;
pub const advanceCommandCounter = txn.advanceCommandCounter;
pub const discardPlans = txn.discardPlans;
pub const transaction = txn.transaction;
pub const subtransaction = txn.subtransaction;
pub const freshSnapshot = txn.freshSnapshot;

pub const xact = @import("xact.zig");
pub const XactEvent = xact.XactEvent;
pub const SubXactEvent = xact.SubXactEvent;
pub const SubTransactionId = xact.SubTransactionId;
pub const XactCallback = xact.XactCallback;
pub const SubXactCallback = xact.SubXactCallback;
pub const registerXactCallback = xact.registerXactCallback;
pub const unregisterXactCallback = xact.unregisterXactCallback;
pub const registerSubXactCallback = xact.registerSubXactCallback;
pub const unregisterSubXactCallback = xact.unregisterSubXactCallback;

pub const logical = @import("logical.zig");
pub const wal = @import("wal.zig");

// Raw statements, analyzed queries and lists.
pub const nodes = @import("nodes.zig");
pub const parse = @import("parse.zig");
pub const plan = @import("plan.zig");
pub const List = nodes.List;
pub const Node = nodes.Node;
pub const NodeTag = nodes.NodeTag;
pub const Query = nodes.Query;
pub const Visit = nodes.Visit;

// Planned statements and plan trees.
pub const PlannedStatement = plan.PlannedStatement;
pub const Plan = plan.Plan;
pub const PlanList = plan.PlanList;
pub const ExpressionList = plan.ExpressionList;
pub const TargetEntry = plan.TargetEntry;
pub const RangeTblFunction = plan.RangeTblFunction;
pub const SubPlan = plan.SubPlan;
pub const SeqScan = plan.SeqScan;
pub const FunctionScan = plan.FunctionScan;
pub const Append = plan.Append;
pub const MergeAppend = plan.MergeAppend;
pub const BitmapAnd = plan.BitmapAnd;
pub const BitmapOr = plan.BitmapOr;
pub const SubqueryScan = plan.SubqueryScan;
pub const CustomScan = plan.CustomScan;
pub const Statements = parse.Statements;
pub const RawStmt = nodes.RawStmt;
pub const AlterExtensionContentsStmt = nodes.AlterExtensionContentsStmt;
pub const AlterExtensionStmt = nodes.AlterExtensionStmt;
pub const AlterForeignServerStmt = nodes.AlterForeignServerStmt;
pub const AlterFunctionStmt = nodes.AlterFunctionStmt;
pub const AlterObjectSchemaStmt = nodes.AlterObjectSchemaStmt;
pub const AlterOwnerStmt = nodes.AlterOwnerStmt;
pub const AlterPolicyStmt = nodes.AlterPolicyStmt;
pub const AlterPublicationStmt = nodes.AlterPublicationStmt;
pub const AlterTableAction = nodes.AlterTableAction;
pub const AlterTableCmd = nodes.AlterTableCmd;
pub const AlterTableStmt = nodes.AlterTableStmt;
pub const AlterTsDictionaryStmt = nodes.AlterTsDictionaryStmt;
pub const ColumnDef = nodes.ColumnDef;
pub const Constraint = nodes.Constraint;
pub const ConstraintKind = nodes.ConstraintKind;
pub const AlterRoleSetStmt = nodes.AlterRoleSetStmt;
pub const AlterRoleStmt = nodes.AlterRoleStmt;
pub const CopyStmt = nodes.CopyStmt;
pub const CreateEventTrigStmt = nodes.CreateEventTrigStmt;
pub const CreateExtensionStmt = nodes.CreateExtensionStmt;
pub const CreateFunctionStmt = nodes.CreateFunctionStmt;
pub const CreatePolicyStmt = nodes.CreatePolicyStmt;
pub const CreatePublicationStmt = nodes.CreatePublicationStmt;
pub const CreateStatsStmt = nodes.CreateStatsStmt;
pub const CreateStmt = nodes.CreateStmt;
pub const CreateTrigStmt = nodes.CreateTrigStmt;
pub const DefineStmt = nodes.DefineStmt;
pub const DefElem = nodes.DefElem;
pub const DefElemAction = nodes.DefElemAction;
pub const ExecuteStmt = nodes.ExecuteStmt;
pub const Expression = nodes.Expression;
pub const Constant = nodes.Constant;
pub const IndexStmt = nodes.IndexStmt;
pub const PartitionBoundSpec = nodes.PartitionBoundSpec;
/// One resolved partition bound datum.
pub const PartitionBoundValue = PartitionBoundSpec.Value;
/// Which partition bound list to resolve or inspect.
pub const PartitionBoundSource = PartitionBoundSpec.Source;
pub const PartitionCmd = nodes.PartitionCmd;
pub const PartitionElem = nodes.PartitionElem;
pub const PartitionSpec = nodes.PartitionSpec;
pub const PartitionStrategy = nodes.PartitionStrategy;
pub const PublicationAction = nodes.PublicationAction;
/// Compatibility alias for `pguana.ColumnName`.
pub const PublicationColumn = nodes.PublicationColumn;
pub const PublicationObjectKind = nodes.PublicationObjectKind;
pub const PublicationObjSpec = nodes.PublicationObjSpec;
pub const PublicationTable = nodes.PublicationTable;
pub const RawConstant = nodes.RawConstant;
/// A raw constant literal value.
pub const RawConstantValue = nodes.RawConstant.Value;
pub const StatementOptions = nodes.StatementOptions;
pub const NameParts = nodes.NameParts;
pub const TableLikeClause = nodes.TableLikeClause;
pub const TableLikeOption = nodes.TableLikeOption;
pub const TableLikeOptions = nodes.TableLikeOptions;
pub const RoleSpec = nodes.RoleSpec;
pub const RoleSpecKind = nodes.RoleSpecKind;
pub const RuleStmt = nodes.RuleStmt;
pub const SetScope = nodes.SetScope;
pub const StatsElem = nodes.StatsElem;
pub const TypeName = nodes.TypeName;
pub const ObjectType = nodes.ObjectType;
pub const ObjectRef = nodes.ObjectRef;
pub const ObjectWithArgs = nodes.ObjectWithArgs;
pub const ExtensionAction = nodes.ExtensionAction;
pub const VariableSetKind = nodes.VariableSetKind;
pub const VariableSetStmt = nodes.VariableSetStmt;
pub const DeleteStmt = nodes.DeleteStmt;
pub const DropBehavior = nodes.DropBehavior;
pub const DropStmt = nodes.DropStmt;
pub const DropTargets = nodes.DropTargets;
pub const RefreshMatViewStmt = nodes.RefreshMatViewStmt;
pub const ReindexObjectType = nodes.ReindexObjectType;
pub const ReindexStmt = nodes.ReindexStmt;
pub const SelectStmt = nodes.SelectStmt;
pub const UpdateStmt = nodes.UpdateStmt;
pub const ColumnName = nodes.ColumnName;
pub const VacuumRelation = nodes.VacuumRelation;
pub const VacuumStmt = nodes.VacuumStmt;
pub const catalog = @import("catalog.zig");
pub const Relation = catalog.Relation;
pub const InheritanceVisibility = catalog.InheritanceVisibility;
pub const inheritanceChildren = catalog.inheritanceChildren;
pub const RelationKind = catalog.RelationKind;
pub const RelationPersistence = catalog.RelationPersistence;
pub const ViewOptions = catalog.ViewOptions;
pub const lookupSysCache = catalog.lookup;
pub const CatalogScan = catalog.CatalogScan;
pub const Tuple = catalog.Tuple;
pub const SysCache = catalog.SysCache;
pub const SysCacheTuple = catalog.SysCacheTuple;

// SPI.
pub const spi = @import("spi.zig");
/// Connection from `spi.connect()`. For a custom type registry, use
/// `pguana.spi.Conn(Registry)`.
pub const Conn = spi.DefaultConn;
/// Cursor from `Conn.openCursor()`. For a custom type registry, use
/// `pguana.spi.Cursor(Registry)`.
pub const Cursor = spi.Cursor(custom.Empty);
/// Prepared statement from `Conn.prepare()`. For a custom type registry, use
/// `pguana.spi.Stmt(Registry)`.
pub const Stmt = spi.Stmt(custom.Empty);
/// Query result rows from `Conn.query()` or `Conn.execRows()`. For a custom
/// type registry, use `pguana.spi.Rows(Registry)`.
pub const Rows = spi.Rows(custom.Empty);
/// One row of a `Rows` result. For a custom type registry, use
/// `pguana.spi.Row(Registry)`.
pub const Row = spi.Row(custom.Empty);
/// Bind a value with an explicit PostgreSQL type.
pub const param = spi.param;
/// An explicitly typed bind parameter built by `pguana.param`.
pub const Param = spi.Param;
/// PostgreSQL type tags accepted by `pguana.param`.
pub const ParamKind = spi.ParamKind;

// Triggers.
pub const Trigger = @import("trigger.zig").Trigger;
pub const TriggerResult = @import("trigger.zig").TriggerResult;
pub const TriggerTuple = @import("trigger.zig").TriggerTuple;

// Tests.
/// Expected error for `pguana.case`.
pub const ExpectError = tests_mod.ExpectError;
/// Options for `pguana.case`.
pub const TestOptions = tests_mod.TestOptions;
/// Declare an in-backend test case.
pub const case = tests_mod.testCase;
/// Declare the extension's in-backend tests and benchmarks.
pub const tests = tests_mod.tests;
pub const benchmark = tests_mod.benchmark;
pub const Bench = tests_mod.Bench;

test {
    _ = ext;
    _ = types;
    _ = custom;
    _ = err;
    _ = @import("cstr.zig");
    _ = @import("sqlgen.zig");
    _ = @import("wal.zig");
    _ = @import("logical.zig");
    _ = @import("guc.zig");

    _ = @import("nodes.zig");
    _ = @import("parse.zig");
    _ = @import("plan.zig");
    _ = @import("role.zig");
    _ = @import("oid.zig");
    _ = @import("namespace.zig");

    _ = @import("fmgr.zig");
    _ = @import("executor.zig");
    _ = @import("catalog.zig");
    _ = @import("objects.zig");
}
