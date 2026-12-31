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
#include "utils/elog.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/tuplestore.h"
#include "utils/typcache.h"
#include "parser/parse_type.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <string.h>

/* --- module magic and the v1 function record --------------------------- */

const Pg_magic_struct *pguana_magic(void) {
    static const Pg_magic_struct magic = PG_MODULE_MAGIC_DATA(.name = NULL);
    return &magic;
}

const Pg_finfo_record *pguana_finfo(void) {
    static const Pg_finfo_record record = { .api_version = 1 };
    return &record;
}

/* --- argument access --------------------------------------------------- */

Datum pguana_arg_value(FunctionCallInfo fcinfo, int i) {
    return fcinfo->args[i].value;
}

bool pguana_arg_isnull(FunctionCallInfo fcinfo, int i) {
    return fcinfo->args[i].isnull;
}

void pguana_set_isnull(FunctionCallInfo fcinfo, bool isnull) {
    fcinfo->isnull = isnull;
}

/* --- text and bytea varlena access ------------------------------------- */

int pguana_text_bytes(Datum d, const char **out) {
    struct varlena *v = pg_detoast_datum_packed((struct varlena *) DatumGetPointer(d));
    *out = VARDATA_ANY(v);
    return VARSIZE_ANY_EXHDR(v);
}

Datum pguana_make_text(const char *data, int len) {
    return PointerGetDatum(cstring_to_text_with_len(data, len));
}

int pguana_bytea_bytes(Datum d, const char **out) {
    bytea *b = DatumGetByteaPP(d);
    *out = VARDATA_ANY(b);
    return VARSIZE_ANY_EXHDR(b);
}

Datum pguana_make_bytea(const char *data, int len) {
    bytea *b = (bytea *) palloc((Size) len + VARHDRSZ);
    SET_VARSIZE(b, (Size) len + VARHDRSZ);
    if (len > 0) {
        memcpy(VARDATA(b), data, (Size) len);
    }
    return PointerGetDatum(b);
}

int pguana_arg_cstring_bytes(FunctionCallInfo fcinfo, int i, const char **out) {
    const char *s = DatumGetCString(fcinfo->args[i].value);
    *out = s;
    return (int) strlen(s);
}

int pguana_arg_stringinfo_bytes(FunctionCallInfo fcinfo, int i, const char **out) {
    StringInfo buf = (StringInfo) DatumGetPointer(fcinfo->args[i].value);
    int remaining = buf->len - buf->cursor;
    *out = buf->data + buf->cursor;
    buf->cursor = buf->len;
    return remaining;
}

Datum pguana_make_cstring(const char *data, int len) {
    char *s = (char *) palloc((Size) len + 1);
    if (len > 0) {
        memcpy(s, data, (Size) len);
    }
    s[len] = '\0';
    return CStringGetDatum(s);
}

/* --- scalar datum helpers ---------------------------------------------- */

void pguana_uuid_get(Datum d, uint8_t *out) {
    memcpy(out, DatumGetPointer(d), 16);
}

Datum pguana_uuid_make(const uint8_t *bytes) {
    uint8_t *p = (uint8_t *) palloc(16);
    memcpy(p, bytes, 16);
    return PointerGetDatum(p);
}

void pguana_interval_get(Datum d, int64 *time, int32 *day, int32 *month) {
    Interval *v = (Interval *) DatumGetPointer(d);
    *time = v->time;
    *day = v->day;
    *month = v->month;
}

Datum pguana_interval_make(int64 time, int32 day, int32 month) {
    Interval *v = (Interval *) palloc(sizeof(Interval));
    v->time = time;
    v->day = day;
    v->month = month;
    return PointerGetDatum(v);
}

void pguana_timetz_get(Datum d, int64 *time, int32 *zone) {
    TimeTzADT *v = (TimeTzADT *) DatumGetPointer(d);
    *time = v->time;
    *zone = v->zone;
}

Datum pguana_timetz_make(int64 time, int32 zone) {
    TimeTzADT *v = (TimeTzADT *) palloc(sizeof(TimeTzADT));
    v->time = time;
    v->zone = zone;
    return PointerGetDatum(v);
}

void pguana_name_get(Datum d, char *out) {
    Name n = DatumGetName(d);
    memcpy(out, NameStr(*n), NAMEDATALEN);
}

Datum pguana_name_make(const char *data) {
    Name n = (Name) palloc0(NAMEDATALEN);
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
    return (int) strlen(text);
}

Datum pguana_type_input_text(Oid typid, const char *data, int len) {
    Oid typinput;
    Oid typioparam;
    getTypeInputInfo(typid, &typinput, &typioparam);
    char *buf = (char *) palloc((Size) len + 1);
    if (len > 0) {
        memcpy(buf, data, (Size) len);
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
    return get_element_type(array_oid);
}

void pguana_log(int level, const char *msg) {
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
    Form_pg_attribute attr = TupleDescAttr(desc, i);
    return attr->attisdropped ? NULL : NameStr(attr->attname);
}

Oid pguana_tupdesc_attr_typid(TupleDesc desc, int i) {
    return TupleDescAttr(desc, i)->atttypid;
}

/* Resolve a SQL type name (possibly schema-qualified) to its OID. */
Oid pguana_type_oid(const char *name, int len) {
    char *buf = (char *) palloc((size_t) len + 1);
    memcpy(buf, name, (size_t) len);
    buf[len] = '\0';
    Oid oid = InvalidOid;
    int32 typmod = -1;
    parseTypeString(buf, &oid, &typmod, NULL);
    pfree(buf);
    return oid;
}

/* --- composite datums -------------------------------------------------- */

void pguana_composite_deform(
    Datum d,
    Datum **values,
    bool **nulls,
    Oid **types,
    int *natts
) {
    HeapTupleHeader td = DatumGetHeapTupleHeader(d);
    Oid type_id = HeapTupleHeaderGetTypeId(td);
    int32 typmod = HeapTupleHeaderGetTypMod(td);
    TupleDesc tupdesc = lookup_rowtype_tupdesc(type_id, typmod);
    int n = tupdesc->natts;

    Datum *vals = (Datum *) palloc(sizeof(Datum) * (Size) n);
    bool *nulls_arr = (bool *) palloc(sizeof(bool) * (Size) n);
    Oid *types_arr = (Oid *) palloc(sizeof(Oid) * (Size) n);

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
    Oid *types_arr = (Oid *) palloc(sizeof(Oid) * (Size) n);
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
        ereport(ERROR, (
            errcode(ERRCODE_DATATYPE_MISMATCH),
            errmsg("pguana: composite field count does not match the SQL type")
        ));
    }
    HeapTuple tuple = heap_form_tuple(tupdesc, (Datum *) values, (bool *) nulls);
    ReleaseTupleDesc(tupdesc);
    return HeapTupleGetDatum(tuple);
}

/* --- the error slot ---------------------------------------------------- */

#define PGUANA_SLOT_LEN 512

typedef struct {
    const char *sqlstate;
    const char *message;
    const char *detail;
    const char *hint;
} PguanaErrorSpec;

static struct {
    int code;
    char sqlstate[6];
    char message[PGUANA_SLOT_LEN];
    char detail[PGUANA_SLOT_LEN];
    char hint[PGUANA_SLOT_LEN];
} pguana_slot;

static void pguana_copy_slot(char *dst, const char *src) {
    if (src == NULL) {
        dst[0] = '\0';
        return;
    }
    strncpy(dst, src, PGUANA_SLOT_LEN - 1);
    dst[PGUANA_SLOT_LEN - 1] = '\0';
}

static void pguana_slot_store(int code, const char *message, const char *detail, const char *hint) {
    pguana_slot.code = code;
    if (code != 0) {
        const char *state = unpack_sql_state(code);
        memcpy(pguana_slot.sqlstate, state, 5);
        pguana_slot.sqlstate[5] = '\0';
    } else {
        pguana_slot.sqlstate[0] = '\0';
    }
    pguana_copy_slot(pguana_slot.message, message);
    pguana_copy_slot(pguana_slot.detail, detail);
    pguana_copy_slot(pguana_slot.hint, hint);
}

/* sqlstate is the five ASCII bytes packed big-endian, the tag of
 * pg.sqlstate.SqlState. */
void pguana_slot_set(uint64_t sqlstate, const char *message, const char *detail, const char *hint) {
    char bytes[5];
    bytes[0] = (char) ((sqlstate >> 32) & 0xff);
    bytes[1] = (char) ((sqlstate >> 24) & 0xff);
    bytes[2] = (char) ((sqlstate >> 16) & 0xff);
    bytes[3] = (char) ((sqlstate >> 8) & 0xff);
    bytes[4] = (char) (sqlstate & 0xff);
    int code = MAKE_SQLSTATE(bytes[0], bytes[1], bytes[2], bytes[3], bytes[4]);
    pguana_slot_store(code, message, detail, hint);
}

void pguana_slot_clear(void) {
    pguana_slot_store(0, NULL, NULL, NULL);
    pguana_slot.sqlstate[0] = '\0';
}

const char *pguana_slot_sqlstate(void) { return pguana_slot.sqlstate; }
const char *pguana_slot_message(void) { return pguana_slot.message; }
const char *pguana_slot_detail(void) { return pguana_slot.detail; }
const char *pguana_slot_hint(void) { return pguana_slot.hint; }

/* Raise the slot as a PostgreSQL ERROR. Does not return. */
void pguana_raise_slot(void) {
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

typedef int (*pguana_thunk_fn)(void *ctx);

int pguana_try(pguana_thunk_fn thunk, void *ctx) {
    sigjmp_buf *prev_stack = PG_exception_stack;
    ErrorContextCallback *prev_context = error_context_stack;
    MemoryContext prev_mc = CurrentMemoryContext;
    sigjmp_buf local;

    if (sigsetjmp(local, 0) == 0) {
        PG_exception_stack = &local;
        int status = thunk(ctx);
        PG_exception_stack = prev_stack;
        error_context_stack = prev_context;
        CurrentMemoryContext = prev_mc;
        return status;
    }

    PG_exception_stack = prev_stack;
    error_context_stack = prev_context;
    MemoryContextSwitchTo(prev_mc);

    ErrorData *edata = CopyErrorData();
    pguana_slot_store(edata->sqlerrcode, edata->message, edata->detail, edata->hint);
    FlushErrorState();
    FreeErrorData(edata);
    return 1;
}

bool pguana_can_raise(void) {
    return PG_exception_stack != NULL;
}

void pguana_panic(const char *message) {
    if (pguana_can_raise()) {
        pguana_slot_store(
            MAKE_SQLSTATE('X', 'X', '0', '0', '0'),
            message,
            NULL,
            "a Zig panic inside a PostgreSQL backend"
        );
        pguana_raise_slot();
    }
    fprintf(stderr, "pguana: panic outside a PostgreSQL backend: %s\n", message);
    fflush(stderr);
    abort();
}

/* --- arrays ------------------------------------------------------------ */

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
    get_typlenbyvalalign(elmtype, &typlen, &typbyval, &typalign);
    int dims[1] = { nelems };
    int lbs[1] = { 1 };
    ArrayType *a = construct_md_array(
        (Datum *) elems,
        (bool *) nulls,
        1,
        dims,
        lbs,
        elmtype,
        typlen,
        typbyval,
        typalign
    );
    return PointerGetDatum(a);
}

/* Split an array into palloc'd element and null arrays. */
void pguana_array_split(Datum datum, Oid elmtype, Datum **elems, bool **nulls, int *nelems) {
    ArrayType *a = DatumGetArrayTypeP(datum);
    int16 typlen;
    bool typbyval;
    char typalign;
    get_typlenbyvalalign(elmtype, &typlen, &typbyval, &typalign);
    deconstruct_array(a, elmtype, typlen, typbyval, typalign, elems, nulls, nelems);
}

/* --- set-returning functions ------------------------------------------ */

/* Materialize mode: the executor's expected tuple descriptor describes the
 * columns for both RETURNS SETOF scalar and RETURNS TABLE. */
void pguana_srf_begin(FunctionCallInfo fcinfo, void **store, void **desc) {
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC);
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    *store = rsinfo->setResult;
    *desc = rsinfo->setDesc;
}

int pguana_srf_ncols(void *desc) {
    return ((TupleDesc) desc)->natts;
}

Oid pguana_srf_column_type(void *desc, int i) {
    return TupleDescAttr((TupleDesc) desc, i)->atttypid;
}

void pguana_srf_put(void *store, void *desc, const Datum *values, const bool *nulls) {
    tuplestore_putvalues((Tuplestorestate *) store, (TupleDesc) desc, values, nulls);
}

/* Monotonic nanoseconds: the backend-side clock for pguana benchmarks. */
int64_t pguana_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t) ts.tv_sec * 1000000000LL + (int64_t) ts.tv_nsec;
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
    if (hasnull && bitmap && (bitmap[index / 8] & (1 << (index % 8))) == 0) return true;
    int16 typlen;
    bool typbyval;
    char typalign;
    get_typlenbyvalalign(ARR_ELEMTYPE(arr), &typlen, &typbyval, &typalign);
    const char *p = ARR_DATA_PTR(arr);
    for (int i = 0; i < index; i++) {
        if (hasnull && bitmap && (bitmap[i / 8] & (1 << (i % 8))) == 0) continue;
        p = (const char *) att_align_nominal((uintptr_t) p, typalign);
        p = att_addlength_pointer(p, typlen, p);
    }
    p = (const char *) att_align_nominal((uintptr_t) p, typalign);
    *isnull = false;
    if (typlen == -1) {
        *value = PointerGetDatum(p);
    } else if (typbyval) {
        *value = fetch_att(p, true, typlen);
    } else {
        *value = PointerGetDatum(p);
    }
    return true;
}
