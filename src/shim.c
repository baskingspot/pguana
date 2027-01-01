/* pguana_shim: the few PostgreSQL pieces that are macros, C varargs, or
 * setjmp frames, written as real C functions so Zig can call them.
 *
 * Compiled into every pguana extension with the target's server headers.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "varatt.h"
#include "access/heapam.h"
#include "access/tupmacs.h"
#include "access/htup_details.h"
#include "executor/spi.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/date.h"
#include "utils/datum.h"
#include "utils/elog.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/tuplestore.h"
#include "utils/guc_tables.h"
#include "access/genam.h"
#include "access/rmgr.h"
#include "access/table.h"
#include "access/xlog.h"
#include "access/xlog_internal.h"
#include "access/xlogreader.h"
#include "access/xlogrecord.h"
#include "access/xlogrecovery.h"
#include "access/xlogutils.h"
#include "commands/defrem.h"
#include "commands/extension.h"
#include "replication/logical.h"
#include "replication/output_plugin.h"
#include "replication/reorderbuffer.h"
#include "replication/slot.h"
#include "utils/pg_lsn.h"
#include "utils/portal.h"
#include "utils/rel.h"
#include "catalog/dependency.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_type.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/typcache.h"
#include "parser/parse_type.h"

#include "nodes/nodeFuncs.h"
#include "shim.h"

typedef struct {
    pguana_visit_fn visit;
    void *ctx;
} PguanaWalk;

static bool pguana_walk_node(Node *node, void *opaque) {
    PguanaWalk *walk = opaque;
    if (!node) return false;
    if (walk->visit(node, walk->ctx)) return true;
    if (IsA(node, Query)) {
        check_stack_depth();
        return query_tree_walker((Query *)node, pguana_walk_node, walk, QTW_EXAMINE_RTES_BEFORE);
    }
    /* range_table_entry_walker descends into the entry after this callback. */
    if (IsA(node, RangeTblEntry)) return false;
    return expression_tree_walker(node, pguana_walk_node, walk);
}

bool pguana_walk_tree(Node *node, pguana_visit_fn visit, void *ctx) {
    PguanaWalk walk = {visit, ctx};
    return pguana_walk_node(node, &walk);
}

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <limits.h>
#include <time.h>
#include "mb/pg_wchar.h"
#include <string.h>

#ifdef PGUANA_DEBUG
#define PGUANA_ASSERT(cond)                                                                        \
    do {                                                                                           \
        if (!(cond)) pguana_panic("pguana: assertion failed: " #cond);                             \
    } while (0)
#else
#define PGUANA_ASSERT(cond) ((void)0)
#endif

/* --- module magic and the v1 function record --------------------------- */

static pthread_t pguana_backend_thread;
static bool pguana_backend_thread_set = false;

static bool pguana_on_backend_thread(void) {
    if (!pguana_backend_thread_set) {
        return true;
    }
    return pthread_equal(pthread_self(), pguana_backend_thread) != 0;
}

const Pg_magic_struct *pguana_magic(void) {
    static const Pg_magic_struct magic = PG_MODULE_MAGIC_DATA(.name = NULL);
    if (!pguana_backend_thread_set) {
        pguana_backend_thread = pthread_self();
        pguana_backend_thread_set = true;
    }
    return &magic;
}

const Pg_finfo_record *pguana_finfo(void) {
    static const Pg_finfo_record record = {.api_version = 1};
    return &record;
}

/* --- argument access --------------------------------------------------- */

/* --- text and bytea varlena access ------------------------------------- */

int pguana_text_bytes_inline(Datum d, const char **out) {
    struct varlena *v = (struct varlena *)DatumGetPointer(d);
    if (VARATT_IS_EXTERNAL(v) || VARATT_IS_COMPRESSED(v)) return -1;
    *out = VARDATA_ANY(v);
    return (int)VARSIZE_ANY_EXHDR(v);
}

int pguana_text_bytes(Datum d, const char **out) {
    struct varlena *v = pg_detoast_datum_packed((struct varlena *)DatumGetPointer(d));
    *out = VARDATA_ANY(v);
    return (int)VARSIZE_ANY_EXHDR(v);
}

Datum pguana_make_text(const char *data, int len) {
    PGUANA_ASSERT(len >= 0);
    Size size = VARHDRSZ + (Size)len;
    struct varlena *t =
        (struct varlena *)MemoryContextAllocExtended(CurrentMemoryContext, size, MCXT_ALLOC_NO_OOM);
    if (t == NULL) return (Datum)0;
    SET_VARSIZE(t, size);
    if (len > 0) memcpy(VARDATA(t), data, (Size)len);
    return PointerGetDatum(t);
}

int pguana_bytea_bytes(Datum d, const char **out) {
    bytea *b = DatumGetByteaPP(d);
    *out = VARDATA_ANY(b);
    return (int)VARSIZE_ANY_EXHDR(b);
}

Datum pguana_make_bytea(const char *data, int len) {
    PGUANA_ASSERT(len >= 0);
    Size size = (Size)len + VARHDRSZ;
    bytea *b = (bytea *)MemoryContextAllocExtended(CurrentMemoryContext, size, MCXT_ALLOC_NO_OOM);
    if (b == NULL) return (Datum)0;
    SET_VARSIZE(b, size);
    if (len > 0) {
        memcpy(VARDATA(b), data, (Size)len);
    }
    return PointerGetDatum(b);
}

int pguana_arg_cstring_bytes(FunctionCallInfo fcinfo, int i, const char **out) {
    const char *s = DatumGetCString(fcinfo->args[i].value);
    *out = s;
    return (int)strlen(s);
}

int pguana_arg_stringinfo_bytes(FunctionCallInfo fcinfo, int i, const char **out) {
    StringInfo buf = (StringInfo)DatumGetPointer(fcinfo->args[i].value);
    int remaining = buf->len - buf->cursor;
    *out = buf->data + buf->cursor;
    buf->cursor = buf->len;
    return remaining;
}

Datum pguana_make_cstring(const char *data, int len) {
    PGUANA_ASSERT(len >= 0);
    char *s = (char *)palloc((Size)len + 1);
    if (len > 0) {
        memcpy(s, data, (Size)len);
    }
    s[len] = '\0';
    return CStringGetDatum(s);
}

/* --- scalar datum helpers ---------------------------------------------- */

void pguana_uuid_get(Datum d, uint8_t *out) {
    memcpy(out, DatumGetPointer(d), 16);
}

Datum pguana_uuid_make(const uint8_t *bytes) {
    uint8_t *p = (uint8_t *)MemoryContextAllocExtended(CurrentMemoryContext, 16, MCXT_ALLOC_NO_OOM);
    if (p == NULL) return (Datum)0;
    memcpy(p, bytes, 16);
    return PointerGetDatum(p);
}

void pguana_interval_get(Datum d, int64 *time, int32 *day, int32 *month) {
    Interval *v = (Interval *)DatumGetPointer(d);
    *time = v->time;
    *day = v->day;
    *month = v->month;
}

Datum pguana_interval_make(int64 time, int32 day, int32 month) {
    Interval *v = (Interval *)MemoryContextAllocExtended(CurrentMemoryContext, sizeof(Interval),
                                                         MCXT_ALLOC_NO_OOM);
    if (v == NULL) return (Datum)0;
    v->time = time;
    v->day = day;
    v->month = month;
    return PointerGetDatum(v);
}

void pguana_timetz_get(Datum d, int64 *time, int32 *zone) {
    TimeTzADT *v = (TimeTzADT *)DatumGetPointer(d);
    *time = v->time;
    *zone = v->zone;
}

Datum pguana_timetz_make(int64 time, int32 zone) {
    TimeTzADT *v = (TimeTzADT *)MemoryContextAllocExtended(CurrentMemoryContext, sizeof(TimeTzADT),
                                                           MCXT_ALLOC_NO_OOM);
    if (v == NULL) return (Datum)0;
    v->time = time;
    v->zone = zone;
    return PointerGetDatum(v);
}

void pguana_name_get(Datum d, char *out) {
    Name n = DatumGetName(d);
    memcpy(out, NameStr(*n), NAMEDATALEN);
}

Datum pguana_name_make(const char *data) {
    Name n = (Name)MemoryContextAllocExtended(CurrentMemoryContext, NAMEDATALEN, MCXT_ALLOC_NO_OOM);
    if (n == NULL) return (Datum)0;
    memcpy(NameStr(*n), data, NAMEDATALEN);
    return NameGetDatum(n);
}

/* --- type I/O through PostgreSQL's catalog functions ------------------- */

int pguana_type_output_text(Datum d, Oid typid, const char **out) {
    Oid typoutput;
    bool typisvarlena;
    getTypeOutputInfo(typid, &typoutput, &typisvarlena);
    char *text = OidOutputFunctionCall(typoutput, d);
    *out = text;
    return (int)strlen(text);
}

Datum pguana_type_input_text(Oid typid, const char *data, int len) {
    Oid typinput;
    Oid typioparam;
    getTypeInputInfo(typid, &typinput, &typioparam);
    char *buf = (char *)palloc((Size)len + 1);
    if (len > 0) {
        memcpy(buf, data, (Size)len);
    }
    buf[len] = '\0';
    return OidInputFunctionCall(typinput, buf, typioparam, -1);
}

/* --- type OID resolution from the executing function's catalog entry --- */

Oid pguana_fn_arg_type(FunctionCallInfo fcinfo, int argnum) {
    if (fcinfo == NULL || fcinfo->flinfo == NULL) {
        return InvalidOid;
    }
    Oid oid = get_fn_expr_argtype(fcinfo->flinfo, argnum);
    if (!OidIsValid(oid) && OidIsValid(fcinfo->flinfo->fn_oid)) {
        Oid *argtypes = NULL;
        int nargs = 0;
        get_func_signature(fcinfo->flinfo->fn_oid, &argtypes, &nargs);
        if (argnum >= 0 && argnum < nargs) {
            oid = argtypes[argnum];
        }
        if (argtypes != NULL) {
            pfree(argtypes);
        }
    }
    return oid;
}

Oid pguana_fn_ret_type(FunctionCallInfo fcinfo) {
    if (fcinfo == NULL || fcinfo->flinfo == NULL) {
        return InvalidOid;
    }
    Oid oid = get_fn_expr_rettype(fcinfo->flinfo);
    if (!OidIsValid(oid) && OidIsValid(fcinfo->flinfo->fn_oid)) {
        oid = get_func_rettype(fcinfo->flinfo->fn_oid);
    }
    return oid;
}

Oid pguana_array_element_type(Oid array_oid) {
    return get_element_type(getBaseType(array_oid));
}

void pguana_log(int level, const char *msg) {
    if (!pguana_on_backend_thread()) {
        fprintf(stderr, "pguana: log from a non-backend thread: %s\n", msg);
        (void)fflush(stderr);
        return;
    }
    switch (level) {
        case 0: elog(DEBUG1, "%s", msg); break;
        case 1: elog(LOG, "%s", msg); break;
        case 2: elog(NOTICE, "%s", msg); break;
        case 3: elog(WARNING, "%s", msg); break;
        default: elog(LOG, "%s", msg); break;
    }
}

Datum pguana_heap_getattr(HeapTuple tup, int attnum, TupleDesc desc, bool *isnull) {
    return heap_getattr(tup, attnum, desc, isnull);
}

Datum pguana_pointer_datum(const void *ptr) {
    return PointerGetDatum(ptr);
}

int pguana_tupdesc_natts(TupleDesc desc) {
    return desc->natts;
}

const char *pguana_tupdesc_attr_name(TupleDesc desc, int i) {
    PGUANA_ASSERT(i >= 0 && i < desc->natts);
    Form_pg_attribute attr = TupleDescAttr(desc, i);
    return attr->attisdropped ? NULL : NameStr(attr->attname);
}

Oid pguana_tupdesc_attr_typid(TupleDesc desc, int i) {
    PGUANA_ASSERT(i >= 0 && i < desc->natts);
    return TupleDescAttr(desc, i)->atttypid;
}

/* Resolve a manifest custom type in the extension that owns this library,
 * avoiding search_path and collisions with other extensions. */
Oid pguana_extension_type_oid(const char *extname, int extlen, const char *typename, int typelen) {
    char *ext_buf = (char *)palloc((size_t)extlen + 1);
    memcpy(ext_buf, extname, (size_t)extlen);
    ext_buf[extlen] = '\0';
    Oid ext_oid = get_extension_oid(ext_buf, true);
    pfree(ext_buf);
    if (!OidIsValid(ext_oid)) return InvalidOid;
    HeapTuple ext_tup = SearchSysCache1(EXTENSIONOID, ObjectIdGetDatum(ext_oid));
    if (!HeapTupleIsValid(ext_tup)) return InvalidOid;
    Form_pg_extension ext = (Form_pg_extension)GETSTRUCT(ext_tup);
    Oid nsp = ext->extnamespace;
    ReleaseSysCache(ext_tup);
    char *type_buf = (char *)palloc((size_t)typelen + 1);
    memcpy(type_buf, typename, (size_t)typelen);
    type_buf[typelen] = '\0';
    Oid oid = GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid, CStringGetDatum(type_buf),
                              ObjectIdGetDatum(nsp));
    pfree(type_buf);
    return oid;
}

Oid pguana_base_type(Oid oid) {
    return getBaseType(oid);
}

void *pguana_portal_by_name(const char *name) {
    return (void *)GetPortalByName(name);
}

const char *pguana_portal_name(void *portal) {
    return portal == NULL ? NULL : ((Portal)portal)->name;
}

void pguana_cursor_fetch(void *portal, bool forward, long count) {
    SPI_cursor_fetch((Portal)portal, forward, count);
}

void pguana_cursor_close(void *portal) {
    SPI_cursor_close((Portal)portal);
}

/* Resolve a SQL type name (possibly schema-qualified) to its OID. */
Oid pguana_type_oid(const char *name, int len) {
    char *buf = (char *)palloc((size_t)len + 1);
    memcpy(buf, name, (size_t)len);
    buf[len] = '\0';
    Oid oid = InvalidOid;
    int32 typmod = -1;
    parseTypeString(buf, &oid, &typmod, NULL);
    pfree(buf);
    return oid;
}

Datum pguana_datum_copy(Datum d, Oid oid) {
    int16 typLen;
    bool typByVal;
    char typAlign;
    get_typlenbyvalalign(oid, &typLen, &typByVal, &typAlign);
    return datumCopy(d, typByVal, typLen);
}

/* --- composite datums -------------------------------------------------- */

void pguana_composite_deform(Datum d, Datum **values, bool **nulls, Oid **types, int *natts) {
    HeapTupleHeader td = DatumGetHeapTupleHeader(d);
    Oid type_id = HeapTupleHeaderGetTypeId(td);
    int32 typmod = HeapTupleHeaderGetTypMod(td);
    TupleDesc tupdesc = lookup_rowtype_tupdesc(type_id, typmod);
    int n = tupdesc->natts;

    Datum *vals = (Datum *)palloc(sizeof(Datum) * (Size)n);
    bool *nulls_arr = (bool *)palloc(sizeof(bool) * (Size)n);
    Oid *types_arr = (Oid *)palloc(sizeof(Oid) * (Size)n);

    HeapTupleData tmptup;
    memset(&tmptup, 0, sizeof(tmptup));
    tmptup.t_len = HeapTupleHeaderGetDatumLength(td);
    ItemPointerSetInvalid(&tmptup.t_self);
    tmptup.t_tableOid = InvalidOid;
    tmptup.t_data = td;
    heap_deform_tuple(&tmptup, tupdesc, vals, nulls_arr);

    for (int i = 0; i < n; i++) {
        types_arr[i] = TupleDescAttr(tupdesc, i)->atttypid;
    }
    ReleaseTupleDesc(tupdesc);

    *values = vals;
    *nulls = nulls_arr;
    *types = types_arr;
    *natts = n;
}

void pguana_composite_field_types(Oid typid, Oid **types, int *natts) {
    TupleDesc tupdesc = lookup_rowtype_tupdesc(typid, -1);
    int n = tupdesc->natts;
    Oid *types_arr = (Oid *)palloc(sizeof(Oid) * (Size)n);
    for (int i = 0; i < n; i++) {
        types_arr[i] = TupleDescAttr(tupdesc, i)->atttypid;
    }
    ReleaseTupleDesc(tupdesc);
    *types = types_arr;
    *natts = n;
}

Datum pguana_composite_make(Oid typid, const Datum *values, const bool *nulls, int n) {
    TupleDesc tupdesc = lookup_rowtype_tupdesc(typid, -1);
    if (tupdesc->natts != n) {
        ReleaseTupleDesc(tupdesc);
        ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH),
                        errmsg("pguana: composite field count does not match the SQL type")));
    }
    HeapTuple tuple = heap_form_tuple(tupdesc, (Datum *)values, (bool *)nulls);
    ReleaseTupleDesc(tupdesc);
    return HeapTupleGetDatum(tuple);
}

/* --- the error slot ---------------------------------------------------- */

#define PGUANA_SLOT_LEN 512

static struct {
    int code;
    char sqlstate[6];
    char message[PGUANA_SLOT_LEN];
    char detail[PGUANA_SLOT_LEN];
    char hint[PGUANA_SLOT_LEN];
} pguana_slot;

static MemoryContext pguana_error_context = NULL;
static ErrorData *pguana_saved_error = NULL;

static void pguana_init_error_context(void) {
    if (pguana_error_context == NULL) {
        pguana_error_context = AllocSetContextCreateInternal(
            TopMemoryContext, "pguana error", ALLOCSET_DEFAULT_MINSIZE, ALLOCSET_DEFAULT_INITSIZE,
            ALLOCSET_DEFAULT_MAXSIZE);
    }
}

static void pguana_free_saved_error(void) {
    pguana_saved_error = NULL;
    if (pguana_error_context != NULL) {
        MemoryContextReset(pguana_error_context);
    }
}

static void pguana_copy_slot_n(char *dst, const char *src, int len) {
    if (src == NULL || len <= 0) {
        dst[0] = '\0';
        return;
    }
    size_t n = (size_t)len;
    if (n >= PGUANA_SLOT_LEN) {
        int clipped = pg_mbcliplen(src, (int)n, PGUANA_SLOT_LEN - 1);
        n = clipped > 0 ? (size_t)clipped : 0;
    }
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void pguana_slot_store_n(int code, const char *message, int message_len, const char *detail,
                                int detail_len, const char *hint, int hint_len) {
    char message_tmp[PGUANA_SLOT_LEN] = {0};
    char detail_tmp[PGUANA_SLOT_LEN] = {0};
    char hint_tmp[PGUANA_SLOT_LEN] = {0};
    pguana_copy_slot_n(message_tmp, message, message_len);
    pguana_copy_slot_n(detail_tmp, detail, detail_len);
    pguana_copy_slot_n(hint_tmp, hint, hint_len);
    pguana_slot.code = code;
    pguana_slot_live = code != 0;
    if (code != 0) {
        pguana_slot_propagating = true;
        pguana_slot_owner_depth = pguana_boundary_depth;
        const char *state = unpack_sql_state(code);
        memcpy(pguana_slot.sqlstate, state, 5);
        pguana_slot.sqlstate[5] = '\0';
    } else {
        pguana_slot_propagating = false;
        pguana_slot_owner_depth = 0;
        pguana_slot.sqlstate[0] = '\0';
    }
    memcpy(pguana_slot.message, message_tmp, PGUANA_SLOT_LEN);
    memcpy(pguana_slot.detail, detail_tmp, PGUANA_SLOT_LEN);
    memcpy(pguana_slot.hint, hint_tmp, PGUANA_SLOT_LEN);
    PGUANA_ASSERT(pguana_slot_owner_depth <= pguana_boundary_depth);
    PGUANA_ASSERT(pguana_slot.sqlstate[5] == '\0');
}

static void pguana_slot_store(int code, const char *message, const char *detail, const char *hint) {
    pguana_slot_store_n(code, message, message == NULL ? 0 : (int)strlen(message), detail,
                        detail == NULL ? 0 : (int)strlen(detail), hint,
                        hint == NULL ? 0 : (int)strlen(hint));
}

/* sqlstate is the five ASCII bytes packed big-endian, the tag of
 * pg.sqlstate.SqlState. */
static int pguana_sqlstate_code(uint64_t sqlstate) {
    char bytes[5];
    bytes[0] = (char)(uint8_t)(sqlstate >> 32u);
    bytes[1] = (char)(uint8_t)(sqlstate >> 24u);
    bytes[2] = (char)(uint8_t)(sqlstate >> 16u);
    bytes[3] = (char)(uint8_t)(sqlstate >> 8u);
    bytes[4] = (char)(uint8_t)sqlstate;
    return MAKE_SQLSTATE(bytes[0], bytes[1], bytes[2], bytes[3], bytes[4]);
}

void pguana_slot_setn(uint64_t sqlstate, const char *message, int message_len, const char *detail,
                      int detail_len, const char *hint, int hint_len) {
    pguana_free_saved_error();
    pguana_slot_store_n(pguana_sqlstate_code(sqlstate), message, message_len, detail, detail_len,
                        hint, hint_len);
}

void pguana_slot_set(uint64_t sqlstate, const char *message, const char *detail, const char *hint) {
    pguana_slot_setn(sqlstate, message, message == NULL ? 0 : (int)strlen(message), detail,
                     detail == NULL ? 0 : (int)strlen(detail), hint,
                     hint == NULL ? 0 : (int)strlen(hint));
}

void pguana_slot_clear(void) {
    pguana_free_saved_error();
    pguana_slot_store_n(0, NULL, 0, NULL, 0, NULL, 0);
    pguana_slot.sqlstate[0] = '\0';
}

const char *pguana_slot_sqlstate(void) {
    return pguana_slot.sqlstate;
}
const char *pguana_slot_message(void) {
    return pguana_slot.message;
}
const char *pguana_slot_detail(void) {
    return pguana_slot.detail;
}
const char *pguana_slot_hint(void) {
    return pguana_slot.hint;
}

bool pguana_is_poisoned(void) {
    return pguana_poisoned;
}
bool pguana_interrupts_pending(void) {
    return INTERRUPTS_PENDING_CONDITION();
}

bool pguana_is_cancel_pending(void) {
    return pguana_cancel_pending;
}
void pguana_set_poisoned(bool value) {
    pguana_poisoned = value;
}
void pguana_clear_all_flags(void) {
    pguana_poisoned = false;
    pguana_cancel_pending = false;
    if (!pguana_slot_live || pguana_slot_owner_depth == pguana_boundary_depth) {
        pguana_slot_propagating = false;
    }
}

void pguana_mark_handled(void) {
    if (pguana_slot_owner_depth == pguana_boundary_depth) {
        pguana_slot_propagating = false;
    }
}

bool pguana_slot_is_outer(void) {
    return (bool)(pguana_slot_live && pguana_slot_owner_depth < pguana_boundary_depth);
}

bool pguana_outer_error_propagating(void) {
    return (bool)(pguana_slot_is_outer() && pguana_slot_propagating);
}

void pguana_boundary_leave(bool clear_own) {
    PGUANA_ASSERT(pguana_boundary_depth > 0);
    uint64_t depth = pguana_boundary_depth;
    if (pguana_boundary_depth > 0) pguana_boundary_depth--;
    if (clear_own && pguana_slot_live && pguana_slot_owner_depth == depth) {
        pguana_free_saved_error();
        pguana_slot_store_n(0, NULL, 0, NULL, 0, NULL, 0);
        pguana_slot.sqlstate[0] = '\0';
    }
}

/* Raise the slot as a PostgreSQL ERROR. Does not return. */
void pguana_raise_slot(void) {
    if (!pguana_on_backend_thread()) {
        fprintf(stderr, "pguana: error raised from a non-backend thread\n");
        (void)fflush(stderr);
        abort();
    }
    pguana_poisoned = false;
    pguana_cancel_pending = false;
    pguana_slot_live = false;
    pguana_slot_propagating = false;
    pguana_slot_owner_depth = 0;
    if (pguana_saved_error != NULL) {
        ErrorData *edata = pguana_saved_error;
        pguana_saved_error = NULL;
        ReThrowError(edata);
        pg_unreachable();
    }
    if (errstart(ERROR, NULL)) {
        errcode(pguana_slot.code);
        errmsg_internal("%s", pguana_slot.message[0] ? pguana_slot.message : "pguana error");
        if (pguana_slot.detail[0]) {
            errdetail_internal("%s", pguana_slot.detail);
        }
        if (pguana_slot.hint[0]) {
            errhint("%s", pguana_slot.hint);
        }
        errfinish(__FILE__, __LINE__, __func__);
    }
    pg_unreachable();
}

/* --- the guard: catch a longjmp and capture its error ------------------ */

int pguana_try(pguana_thunk_fn thunk, void *ctx) {
    if (!pguana_on_backend_thread()) {
        fprintf(stderr, "pguana: guarded call from a non-backend thread\n");
        (void)fflush(stderr);
        abort();
    }
    sigjmp_buf *prev_stack = PG_exception_stack;
    ErrorContextCallback *prev_context = error_context_stack;
    MemoryContext prev_mc = CurrentMemoryContext;
    uint64_t prev_boundary_depth = pguana_boundary_depth;
    sigjmp_buf local;

    if (sigsetjmp(local, 0) == 0) {
        PG_exception_stack = &local;
        int status = thunk(ctx);
        PG_exception_stack = prev_stack;
        error_context_stack = prev_context;
        CurrentMemoryContext = prev_mc;
        pguana_boundary_depth = prev_boundary_depth;
        return status;
    }

    PG_exception_stack = prev_stack;
    error_context_stack = prev_context;
    MemoryContextSwitchTo(prev_mc);
    pguana_boundary_depth = prev_boundary_depth;

    bool had_pending =
        (bool)((pguana_slot_live && pguana_slot_propagating) || pguana_cancel_pending);
    bool is_cancel = geterrcode() == ERRCODE_QUERY_CANCELED;
    if (had_pending && !is_cancel) {
        FlushErrorState();
        pguana_poisoned = true;
        return 1;
    }
    pguana_init_error_context();
    pguana_free_saved_error();
    MemoryContext old_context = MemoryContextSwitchTo(pguana_error_context);
    ErrorData *edata = CopyErrorData();
    MemoryContextSwitchTo(old_context);
    pguana_slot_store(edata->sqlerrcode, edata->message, edata->detail, edata->hint);
    if (is_cancel) {
        pguana_cancel_pending = true;
    }
    pguana_poisoned = true;
    FlushErrorState();
    pguana_saved_error = edata;
    return 1;
}

static bool pguana_can_raise(void) {
    return (bool)(pguana_on_backend_thread() && PG_exception_stack != NULL);
}

void pguana_panic(const char *message) {
    if (pguana_can_raise()) {
        if (pguana_outer_error_propagating()) {
            pguana_raise_slot();
        }
        pguana_free_saved_error();
        pguana_slot_store(MAKE_SQLSTATE('X', 'X', '0', '0', '0'), message, NULL,
                          "a Zig panic inside a PostgreSQL backend");
        pguana_raise_slot();
    }
    fprintf(stderr, "pguana: panic outside a PostgreSQL backend: %s\n", message);
    (void)fflush(stderr);
    abort();
}

/* --- arrays ------------------------------------------------------------ */

Datum pguana_array_detoast(Datum d) {
    return PointerGetDatum(DatumGetArrayTypeP(d));
}
static Oid pguana_array_layout_oid = InvalidOid;
static int16 pguana_array_layout_len;
static bool pguana_array_layout_byval;
static char pguana_array_layout_align;

static void pguana_array_layout(Oid elmtype, int16 *typlen, bool *typbyval, char *typalign) {
    if (elmtype != pguana_array_layout_oid) {
        get_typlenbyvalalign(elmtype, &pguana_array_layout_len, &pguana_array_layout_byval,
                             &pguana_array_layout_align);
        pguana_array_layout_oid = elmtype;
    }
    *typlen = pguana_array_layout_len;
    *typbyval = pguana_array_layout_byval;
    *typalign = pguana_array_layout_align;
}

Oid pguana_array_oid(Oid elmtype) {
    return get_array_type(elmtype);
}

Datum pguana_array_make(const Datum *elems, const bool *nulls, int nelems, Oid elmtype) {
    if (nelems == 0) {
        return PointerGetDatum(construct_empty_array(elmtype));
    }
    int16 typlen;
    bool typbyval;
    char typalign;
    pguana_array_layout(elmtype, &typlen, &typbyval, &typalign);
    int dims[1] = {nelems};
    int lbs[1] = {1};
    ArrayType *a = construct_md_array((Datum *)elems, (bool *)nulls, 1, dims, lbs, elmtype, typlen,
                                      typbyval, typalign);
    return PointerGetDatum(a);
}

/* Split an array into palloc'd element and null arrays. */
void pguana_array_split(Datum datum, Oid elmtype, Datum **elems, bool **nulls, int *nelems) {
    ArrayType *a = DatumGetArrayTypeP(datum);
    int16 typlen;
    bool typbyval;
    char typalign;
    pguana_array_layout(elmtype, &typlen, &typbyval, &typalign);
    deconstruct_array(a, elmtype, typlen, typbyval, typalign, elems, nulls, nelems);
}

/* --- set-returning functions ------------------------------------------ */

/* Materialize mode: the executor's expected tuple descriptor describes the
 * columns for both RETURNS SETOF scalar and RETURNS TABLE. */
void pguana_srf_begin(FunctionCallInfo fcinfo, void **store, void **desc) {
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC);
    ReturnSetInfo *rsinfo = (ReturnSetInfo *)fcinfo->resultinfo;
    *store = rsinfo->setResult;
    *desc = rsinfo->setDesc;
}

/* Opaque TupleDesc accessors for the Zig side: keeping the pointer as void*
 * avoids materialising TupleDesc's CompactAttribute layout in PG19. */
int pguana_srf_ncols(void *desc) {
    return pguana_tupdesc_natts((TupleDesc)desc);
}

Oid pguana_srf_column_type(void *desc, int i) {
    return pguana_tupdesc_attr_typid((TupleDesc)desc, i);
}

void pguana_srf_put(void *store, void *desc, const Datum *values, const bool *nulls) {
    tuplestore_putvalues((Tuplestorestate *)store, (TupleDesc)desc, values, nulls);
}

/* Monotonic nanoseconds: the backend-side clock for pguana benchmarks. */
int64_t pguana_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

/* Zero-copy array views: the header fields of a flat ArrayType and one
 * element datum at a time, read in place. */
int pguana_array_len(Datum d) {
    ArrayType *arr = DatumGetArrayTypeP(d);
    if (ARR_NDIM(arr) == 0) return 0;
    return ArrayGetNItems(ARR_NDIM(arr), ARR_DIMS(arr));
}

void pguana_array_view(Datum d, const char **data, int *nitems, int *hasnull, int *ndim) {
    ArrayType *arr = DatumGetArrayTypeP(d);
    *ndim = ARR_NDIM(arr);
    *hasnull = ARR_HASNULL(arr) ? 1 : 0;
    if (ARR_NDIM(arr) == 0) {
        *nitems = 0;
        *data = NULL;
        return;
    }
    *nitems = ArrayGetNItems(ARR_NDIM(arr), ARR_DIMS(arr));
    *data = ARR_DATA_PTR(arr);
}

bool pguana_array_get(Datum d, int index, Datum *value, bool *isnull) {
    ArrayType *arr = DatumGetArrayTypeP(d);
    *value = 0;
    *isnull = true;
    if (ARR_NDIM(arr) == 0) return false;
    int nitems = ArrayGetNItems(ARR_NDIM(arr), ARR_DIMS(arr));
    if (index < 0 || index >= nitems) return false;
    bool hasnull = ARR_HASNULL(arr);
    uint8 *bitmap = hasnull ? ARR_NULLBITMAP(arr) : NULL;
    if (hasnull && bitmap && (((unsigned)bitmap[index / 8] & (1u << (unsigned)(index % 8))) == 0))
        return true;
    int16 typlen;
    bool typbyval;
    char typalign;
    pguana_array_layout(ARR_ELEMTYPE(arr), &typlen, &typbyval, &typalign);
    const char *p = ARR_DATA_PTR(arr);
    int align_bytes;
    switch (typalign) {
        case TYPALIGN_DOUBLE: align_bytes = 8; break;
        case TYPALIGN_INT: align_bytes = 4; break;
        case TYPALIGN_SHORT: align_bytes = 2; break;
        default: align_bytes = 1; break;
    }
    if (!hasnull && typlen > 0 && typlen % align_bytes == 0) {
        p += (Size)index * (Size)typlen;
    } else {
        for (int i = 0; i < index; i++) {
            if (hasnull && bitmap && (((unsigned)bitmap[i / 8] & (1u << (unsigned)(i % 8))) == 0))
                continue;
            // NOLINTNEXTLINE(performance-no-int-to-ptr): PostgreSQL alignment macros use uintptr_t
            p = (const char *)att_align_nominal((uintptr_t)p, typalign);
            p = att_addlength_pointer(p, typlen, p);
        }
        // NOLINTNEXTLINE(performance-no-int-to-ptr): PostgreSQL alignment macros use uintptr_t
        p = (const char *)att_align_nominal((uintptr_t)p, typalign);
    }
    *isnull = false;
    if (typlen == -1 || !typbyval) {
        *value = PointerGetDatum(p);
    } else {
        *value = fetch_att(p, true, typlen);
    }
    return true;
}

/* --- WAL reader ------------------------------------------------------- */

XLogReaderState *pguana_wal_reader_alloc(int wal_segment_size, bool wait) {
    XLogReaderRoutine routine;
    routine.page_read = wait ? read_local_xlog_page : read_local_xlog_page_no_wait;
    routine.segment_open = wal_segment_open;
    routine.segment_close = wal_segment_close;
    ReadLocalXLogPageNoWaitPrivate *priv = palloc0(sizeof(ReadLocalXLogPageNoWaitPrivate));
    return XLogReaderAllocate(wal_segment_size, NULL, &routine, priv);
}

void pguana_wal_reader_free(XLogReaderState *state) {
    XLogReaderFree(state);
}

uint64 pguana_wal_find_next(XLogReaderState *state, uint64 lsn) {
#if PG_VERSION_NUM >= 190000
    char *errormsg = NULL;
    XLogRecPtr found = XLogFindNextRecord(state, (XLogRecPtr)lsn, &errormsg);
    return (uint64)found;
#else
    return (uint64)XLogFindNextRecord(state, (XLogRecPtr)lsn);
#endif
}

uint64 pguana_wal_flush_lsn(void) {
    TimeLineID tli;
    return (uint64)GetFlushRecPtr(&tli);
}

uint64 pguana_wal_replay_lsn(void) {
    TimeLineID tli;
    return (uint64)GetXLogReplayRecPtr(&tli);
}

uint64 pguana_wal_current_lsn(void) {
    TimeLineID tli;
    if (RecoveryInProgress()) {
        return (uint64)GetXLogReplayRecPtr(&tli);
    }
    return (uint64)GetFlushRecPtr(&tli);
}

uint64 pguana_wal_reader_current_lsn(XLogReaderState *state) {
    return (uint64)state->EndRecPtr;
}

int pguana_wal_read_record(XLogReaderState *state, char **errormsg) {
    XLogRecord *record = XLogReadRecord(state, errormsg);
    return record != NULL ? 1 : 0;
}

uint64 pguana_wal_record_lsn(XLogReaderState *state) {
    return (uint64)state->record->lsn;
}

uint64 pguana_wal_record_end_lsn(XLogReaderState *state) {
    return (uint64)state->record->next_lsn;
}

uint64 pguana_wal_record_prev_lsn(XLogReaderState *state) {
    return (uint64)XLogRecGetPrev(state);
}

uint32 pguana_wal_record_total_len(XLogReaderState *state) {
    return XLogRecGetTotalLen(state);
}

uint32 pguana_wal_record_xid(XLogReaderState *state) {
    return (uint32)XLogRecGetXid(state);
}

uint8 pguana_wal_record_rmid(XLogReaderState *state) {
    return (uint8)XLogRecGetRmid(state);
}

uint8 pguana_wal_record_info(XLogReaderState *state) {
    return (uint8)XLogRecGetInfo(state);
}

uint32 pguana_wal_record_origin(XLogReaderState *state) {
    return (uint32)XLogRecGetOrigin(state);
}

uint32 pguana_wal_record_top_xid(XLogReaderState *state) {
    return (uint32)XLogRecGetTopXid(state);
}

const char *pguana_wal_record_data(XLogReaderState *state, uint32 *len) {
    *len = XLogRecGetDataLen(state);
    return XLogRecGetData(state);
}

int pguana_wal_record_max_block_id(XLogReaderState *state) {
    return XLogRecMaxBlockId(state);
}

bool pguana_wal_record_block_in_use(XLogReaderState *state, int block_id) {
    if (block_id < 0 || block_id > XLR_MAX_BLOCK_ID) {
        return false;
    }
    return XLogRecHasBlockRef(state, (uint8)block_id);
}

uint8 pguana_wal_record_block_flags(XLogReaderState *state, int block_id) {
    if (!pguana_wal_record_block_in_use(state, block_id)) {
        return 0;
    }
    return XLogRecGetBlock(state, (uint8)block_id)->flags;
}

bool pguana_wal_record_block_has_data(XLogReaderState *state, int block_id) {
    if (!pguana_wal_record_block_in_use(state, block_id)) {
        return false;
    }
    return XLogRecHasBlockData(state, (uint8)block_id);
}

bool pguana_wal_record_block_has_image(XLogReaderState *state, int block_id) {
    if (!pguana_wal_record_block_in_use(state, block_id)) {
        return false;
    }
    return XLogRecHasBlockImage(state, (uint8)block_id);
}

bool pguana_wal_record_block_apply_image(XLogReaderState *state, int block_id) {
    if (!pguana_wal_record_block_has_image(state, block_id)) {
        return false;
    }
    return XLogRecBlockImageApply(state, (uint8)block_id);
}

const char *pguana_wal_record_block_data(XLogReaderState *state, int block_id, uint32 *len) {
    Size size = 0;
    char *data = XLogRecGetBlockData(state, (uint8)block_id, &size);
    *len = (uint32)size;
    return data;
}

void pguana_wal_record_block_tag(XLogReaderState *state, int block_id, uint32 *spc_oid,
                                 uint32 *db_oid, uint32 *rel_number, uint8 *forknum,
                                 uint32 *blockno) {
    RelFileLocator locator;
    ForkNumber fork;
    BlockNumber block;
    XLogRecGetBlockTag(state, (uint8)block_id, &locator, &fork, &block);
    *spc_oid = (uint32)locator.spcOid;
    *db_oid = (uint32)locator.dbOid;
    *rel_number = (uint32)locator.relNumber;
    *forknum = (uint8)fork;
    *blockno = (uint32)block;
}

bool pguana_wal_record_block_image(XLogReaderState *state, int block_id, uint16 *hole_offset,
                                   uint16 *hole_length, uint16 *bimg_len, uint8 *bimg_info) {
    if (!pguana_wal_record_block_has_image(state, block_id)) {
        return false;
    }
    DecodedBkpBlock *block = XLogRecGetBlock(state, (uint8)block_id);
    *hole_offset = block->hole_offset;
    *hole_length = block->hole_length;
    *bimg_len = block->bimg_len;
    *bimg_info = block->bimg_info;
    return true;
}

bool pguana_wal_restore_block_image(XLogReaderState *state, int block_id, char *page) {
    return RestoreBlockImage(state, (uint8)block_id, page);
}

const char *pguana_rmgr_name(int rmid) {
    if (rmid < 0 || rmid > RM_MAX_ID) {
        return NULL;
    }
    return RmgrTable[rmid].rm_name;
}

const char *pguana_rmgr_identify(int rmid, uint8 info) {
    if (rmid < 0 || rmid > RM_MAX_ID) {
        return NULL;
    }
    RmgrData *data = &RmgrTable[rmid];
    if (data->rm_name == NULL || data->rm_identify == NULL) {
        return NULL;
    }
    return data->rm_identify(info);
}

char *pguana_rmgr_desc(XLogReaderState *state, int rmid, int *len) {
    *len = 0;
    if (rmid < 0 || rmid > RM_MAX_ID) {
        return NULL;
    }
    RmgrData *data = &RmgrTable[rmid];
    if (data->rm_name == NULL || data->rm_desc == NULL) {
        return NULL;
    }
    StringInfoData buf;
    initStringInfo(&buf);
    data->rm_desc(&buf, state);
    *len = buf.len;
    return buf.data;
}

/* --- logical decoding ------------------------------------------------- */

int pguana_logical_option_count(List *options) {
    return options == NULL ? 0 : list_length(options);
}

bool pguana_logical_option_at(List *options, int index, const char **name, const char **value) {
    if (options == NULL || index < 0 || index >= list_length(options)) {
        return false;
    }
    DefElem *def = (DefElem *)lfirst(list_nth_cell(options, index));
    *name = def->defname;
    if (def->arg == NULL) {
        *value = NULL;
        return false;
    }
    *value = defGetString(def);
    return true;
}

bool pguana_logical_parse_bool(const char *value, size_t len, bool *out) {
    return parse_bool_with_len(value, len, out);
}

const char *pguana_logical_slot_name(LogicalDecodingContext *ctx) {
    if (ctx == NULL || ctx->slot == NULL) {
        return NULL;
    }
    return NameStr(ctx->slot->data.name);
}

TimestampTz pguana_logical_txn_xact_time(ReorderBufferTXN *txn) {
#if PG_VERSION_NUM >= 190000
    return txn->commit_time;
#else
    return txn->xact_time.commit_time;
#endif
}

Oid pguana_logical_relation_oid(Relation rel) {
    return RelationGetRelid(rel);
}

const char *pguana_logical_relation_name(Relation rel) {
    return NameStr(rel->rd_rel->relname);
}

Oid pguana_logical_relation_namespace(Relation rel) {
    return rel->rd_rel->relnamespace;
}

uint32 pguana_logical_relation_relnumber(Relation rel) {
    return (uint32)rel->rd_locator.relNumber;
}

bool pguana_logical_relation_is_rewrite(Relation rel) {
    return OidIsValid(rel->rd_rel->relrewrite);
}

TupleDesc pguana_logical_relation_desc(Relation rel) {
    return RelationGetDescr(rel);
}

Datum pguana_logical_tuple_get(HeapTuple tup, TupleDesc desc, int col, bool *isnull,
                               bool *unchanged_toast) {
    Datum value = heap_getattr(tup, col + 1, desc, isnull);
    *unchanged_toast = false;
    if (!*isnull) {
        Form_pg_attribute attr = TupleDescAttr(desc, col);
        if (attr->attlen == -1 && VARATT_IS_EXTERNAL_ONDISK(DatumGetPointer(value))) {
            *unchanged_toast = true;
        }
    }
    return value;
}

char *pguana_logical_tuple_column_text(HeapTuple tup, TupleDesc desc, int col, bool *isnull,
                                       bool *unchanged_toast) {
    Datum value = pguana_logical_tuple_get(tup, desc, col, isnull, unchanged_toast);
    if (*isnull || *unchanged_toast) {
        return NULL;
    }
    Form_pg_attribute attr = TupleDescAttr(desc, col);
    if (attr->attisdropped || !OidIsValid(attr->atttypid)) {
        *isnull = true;
        return NULL;
    }
    Oid typoutput;
    bool typisvarlena;
    getTypeOutputInfo(attr->atttypid, &typoutput, &typisvarlena);
    return OidOutputFunctionCall(typoutput, value);
}

int pguana_logical_change_action(ReorderBufferChange *change) {
    return (int)change->action;
}

uint64 pguana_logical_change_lsn(ReorderBufferChange *change) {
    return (uint64)change->lsn;
}

uint32 pguana_logical_change_origin(ReorderBufferChange *change) {
    return (uint32)change->origin_id;
}

HeapTuple pguana_logical_change_old_tuple(ReorderBufferChange *change) {
    return change->data.tp.oldtuple;
}

HeapTuple pguana_logical_change_new_tuple(ReorderBufferChange *change) {
    return change->data.tp.newtuple;
}

void pguana_logical_change_rlocator(ReorderBufferChange *change, uint32 *spc_oid, uint32 *db_oid,
                                    uint32 *rel_number) {
    RelFileLocator locator = change->data.tp.rlocator;
    *spc_oid = (uint32)locator.spcOid;
    *db_oid = (uint32)locator.dbOid;
    *rel_number = (uint32)locator.relNumber;
}

bool pguana_logical_change_truncate_cascade(ReorderBufferChange *change) {
    return change->data.truncate.cascade;
}

bool pguana_logical_change_truncate_restart_sequences(ReorderBufferChange *change) {
    return change->data.truncate.restart_seqs;
}

void pguana_logical_prepare_write(LogicalDecodingContext *ctx, bool last_write) {
    OutputPluginPrepareWrite(ctx, last_write);
}

void pguana_logical_write(LogicalDecodingContext *ctx, bool last_write) {
    OutputPluginWrite(ctx, last_write);
}

void pguana_logical_append(LogicalDecodingContext *ctx, const char *data, int len) {
    appendBinaryStringInfo(ctx->out, data, len);
}

uint64 pguana_lsn_get(Datum d) {
    return (uint64)DatumGetLSN(d);
}

Datum pguana_lsn_make(uint64 value) {
    return LSNGetDatum((XLogRecPtr)value);
}

uint32 pguana_xid_get(Datum d) {
    return (uint32)DatumGetTransactionId(d);
}

Datum pguana_xid_make(uint32 value) {
    return TransactionIdGetDatum((TransactionId)value);
}

/* --- existing string GUC check hooks ----------------------------------- */

#if PG_VERSION_NUM >= 190000
static struct config_string *pguana_guc_string_record(void *record) {
    return &((struct config_generic *)record)->_string;
}
#else
static struct config_string *pguana_guc_string_record(void *record) {
    return (struct config_string *)record;
}
#endif

/* 0 = unknown, 1 = not a string GUC, 2 = custom placeholder, 3 = string GUC. */
int pguana_guc_string_lookup(const char *name, void **record) {
    struct config_generic *gen = find_option(name, false, true, 0);
    if (gen == NULL) return 0;
    if (gen->vartype != PGC_STRING) return 1;
    if (((unsigned int)gen->flags & (unsigned int)GUC_CUSTOM_PLACEHOLDER) != 0) return 2;
    *record = gen;
    return 3;
}

GucStringCheckHook pguana_guc_string_get_check_hook(void *record) {
    return pguana_guc_string_record(record)->check_hook;
}

void pguana_guc_string_set_check_hook(void *record, GucStringCheckHook hook) {
    pguana_guc_string_record(record)->check_hook = hook;
}

char *pguana_guc_dup_string(const char *data, size_t len) {
    if (len == (size_t)-1) return NULL;
    char *copy = (char *)guc_malloc(LOG, len + 1);
    if (copy == NULL) return NULL;
    if (len > 0) memcpy(copy, data, len);
    copy[len] = '\0';
    return copy;
}

void pguana_guc_free(void *ptr) {
    guc_free(ptr);
}

static int pguana_guc_text_len(size_t len) {
    return len > (size_t)INT_MAX ? INT_MAX : (int)len;
}

static char *pguana_guc_copy_text(const char *data, size_t len) {
    if (data == NULL) return NULL;
    pre_format_elog_string(errno, TEXTDOMAIN);
    return format_elog_string("%.*s", pguana_guc_text_len(len), data);
}

void pguana_guc_check_diagnostic(uint64_t sqlstate, const char *message, size_t message_len,
                                 const char *detail, size_t detail_len, const char *hint,
                                 size_t hint_len) {
    GUC_check_errcode(pguana_sqlstate_code(sqlstate));
    GUC_check_errmsg_string = pguana_guc_copy_text(message, message_len);
    GUC_check_errdetail_string = pguana_guc_copy_text(detail, detail_len);
    GUC_check_errhint_string = pguana_guc_copy_text(hint, hint_len);
}
