/* Declarations for the shim functions called from Zig.
 * They have external linkage even though no C caller sees a declaration;
 * keep this list in sync with shim.c so clang-tidy knows they are ABI. */
#ifndef PGUANA_SHIM_H
#define PGUANA_SHIM_H

#include "pguana.h"

#include <stdint.h>

/* Boundary and error flags shared with the Zig runtime (src/err.zig). */
extern bool pguana_poisoned;
extern bool pguana_cancel_pending;
extern bool pguana_slot_live;
extern bool pguana_slot_propagating;
extern uint64_t pguana_slot_owner_depth;
extern uint64_t pguana_boundary_depth;

typedef int (*pguana_thunk_fn)(void *ctx);
typedef bool (*pguana_visit_fn)(Node *node, void *ctx);
bool pguana_walk_tree(Node *node, pguana_visit_fn visit, void *ctx);

Datum pguana_heap_getattr(HeapTuple tup, int attnum, TupleDesc desc, bool *isnull);
const char *pguana_tupdesc_attr_name(TupleDesc desc, int i);
Oid pguana_extension_type_oid(const char *extname, int extlen, const char *typename, int typelen);
void *pguana_portal_by_name(const char *name);
const char *pguana_portal_name(void *portal);
Datum pguana_datum_copy(Datum d, Oid oid);
void pguana_composite_deform(Datum d, Datum **values, bool **nulls, Oid **types, int *natts);
Datum pguana_composite_make(Oid typid, const Datum *values, const bool *nulls, int n);
void pguana_slot_setn(uint64_t sqlstate, const char *message, int message_len, const char *detail,
                      int detail_len, const char *hint, int hint_len);
Datum pguana_array_make(const Datum *elems, const bool *nulls, int nelems, Oid elmtype);
void pguana_srf_begin(FunctionCallInfo fcinfo, void **store, void **desc);
int pguana_srf_ncols(void *desc);
Oid pguana_srf_column_type(void *desc, int i);
void pguana_srf_put(void *store, void *desc, const Datum *values, const bool *nulls);
XLogReaderState *pguana_wal_reader_alloc(int wal_segment_size, bool wait);
uint64 pguana_wal_record_lsn(XLogReaderState *state);
uint64 pguana_wal_record_end_lsn(XLogReaderState *state);
uint8 pguana_wal_record_rmid(XLogReaderState *state);
uint32 pguana_wal_record_origin(XLogReaderState *state);
const char *pguana_wal_record_data(XLogReaderState *state, uint32 *len);
const char *pguana_wal_record_block_data(XLogReaderState *state, int block_id, uint32 *len);
void pguana_wal_record_block_tag(XLogReaderState *state, int block_id, uint32 *spc_oid,
                                 uint32 *db_oid, uint32 *rel_number, uint8 *forknum,
                                 uint32 *blockno);
const char *pguana_rmgr_identify(int rmid, uint8 info);
const char *pguana_logical_slot_name(LogicalDecodingContext *ctx);
Oid pguana_logical_relation_oid(Relation rel);
Datum pguana_logical_tuple_get(HeapTuple tup, TupleDesc desc, int col, bool *isnull,
                               bool *unchanged_toast);
int pguana_logical_change_action(ReorderBufferChange *change);
uint32 pguana_logical_change_origin(ReorderBufferChange *change);
void pguana_logical_change_rlocator(ReorderBufferChange *change, uint32 *spc_oid, uint32 *db_oid,
                                    uint32 *rel_number);
void pguana_logical_append(LogicalDecodingContext *ctx, const char *data, int len);
uint32 pguana_xid_get(Datum d);
const Pg_magic_struct *pguana_magic(void);
const Pg_finfo_record *pguana_finfo(void);
int pguana_text_bytes_inline(Datum d, const char **out);
int pguana_text_bytes(Datum d, const char **out);
Datum pguana_make_text(const char *data, int len);
int pguana_bytea_bytes(Datum d, const char **out);
Datum pguana_make_bytea(const char *data, int len);
int pguana_arg_cstring_bytes(FunctionCallInfo fcinfo, int i, const char **out);
int pguana_arg_stringinfo_bytes(FunctionCallInfo fcinfo, int i, const char **out);
Datum pguana_make_cstring(const char *data, int len);
void pguana_uuid_get(Datum d, uint8_t *out);
Datum pguana_uuid_make(const uint8_t *bytes);
void pguana_interval_get(Datum d, int64 *time, int32 *day, int32 *month);
Datum pguana_interval_make(int64 time, int32 day, int32 month);
void pguana_timetz_get(Datum d, int64 *time, int32 *zone);
Datum pguana_timetz_make(int64 time, int32 zone);
void pguana_name_get(Datum d, char *out);
Datum pguana_name_make(const char *data);
int pguana_type_output_text(Datum d, Oid typid, const char **out);
Datum pguana_type_input_text(Oid typid, const char *data, int len);
Oid pguana_fn_arg_type(FunctionCallInfo fcinfo, int argnum);
Oid pguana_fn_ret_type(FunctionCallInfo fcinfo);
Oid pguana_array_element_type(Oid array_oid);
void pguana_log(int level, const char *msg);
int pguana_guc_string_lookup(const char *name, void **record);
GucStringCheckHook pguana_guc_string_get_check_hook(void *record);
void pguana_guc_string_set_check_hook(void *record, GucStringCheckHook hook);
char *pguana_guc_dup_string(const char *data, size_t len);
void pguana_guc_free(void *ptr);
void pguana_guc_check_diagnostic(uint64_t sqlstate, const char *message, size_t message_len,
                                 const char *detail, size_t detail_len, const char *hint,
                                 size_t hint_len);
Datum pguana_pointer_datum(const void *ptr);
int pguana_tupdesc_natts(TupleDesc desc);
Oid pguana_tupdesc_attr_typid(TupleDesc desc, int i);
Oid pguana_base_type(Oid oid);
void pguana_cursor_fetch(void *portal, bool forward, long count);
void pguana_cursor_close(void *portal);
Oid pguana_type_oid(const char *name, int len);
void pguana_composite_field_types(Oid typid, Oid **types, int *natts);
void pguana_slot_set(uint64_t sqlstate, const char *message, const char *detail, const char *hint);
void pguana_slot_clear(void);
const char *pguana_slot_sqlstate(void);
const char *pguana_slot_message(void);
const char *pguana_slot_detail(void);
const char *pguana_slot_hint(void);
bool pguana_is_poisoned(void);
bool pguana_interrupts_pending(void);
bool pguana_is_cancel_pending(void);
void pguana_set_poisoned(bool value);
void pguana_clear_all_flags(void);
void pguana_mark_handled(void);
bool pguana_slot_is_outer(void);
bool pguana_outer_error_propagating(void);
void pguana_boundary_leave(bool clear_own);
void pguana_raise_slot(void);
int pguana_try(pguana_thunk_fn thunk, void *ctx);
void pguana_panic(const char *message);
Datum pguana_array_detoast(Datum d);
Oid pguana_array_oid(Oid elmtype);
void pguana_array_split(Datum datum, Oid elmtype, Datum **elems, bool **nulls, int *nelems);
int64_t pguana_now_ns(void);
int pguana_array_len(Datum d);
void pguana_array_view(Datum d, const char **data, int *nitems, int *hasnull, int *ndim);
bool pguana_array_get(Datum d, int index, Datum *value, bool *isnull);
void pguana_wal_reader_free(XLogReaderState *state);
uint64 pguana_wal_find_next(XLogReaderState *state, uint64 lsn);
uint64 pguana_wal_flush_lsn(void);
uint64 pguana_wal_replay_lsn(void);
uint64 pguana_wal_current_lsn(void);
uint64 pguana_wal_reader_current_lsn(XLogReaderState *state);
int pguana_wal_read_record(XLogReaderState *state, char **errormsg);
uint64 pguana_wal_record_prev_lsn(XLogReaderState *state);
uint32 pguana_wal_record_total_len(XLogReaderState *state);
uint32 pguana_wal_record_xid(XLogReaderState *state);
uint8 pguana_wal_record_info(XLogReaderState *state);
uint32 pguana_wal_record_top_xid(XLogReaderState *state);
int pguana_wal_record_max_block_id(XLogReaderState *state);
bool pguana_wal_record_block_in_use(XLogReaderState *state, int block_id);
uint8 pguana_wal_record_block_flags(XLogReaderState *state, int block_id);
bool pguana_wal_record_block_has_data(XLogReaderState *state, int block_id);
bool pguana_wal_record_block_has_image(XLogReaderState *state, int block_id);
bool pguana_wal_record_block_apply_image(XLogReaderState *state, int block_id);
bool pguana_wal_record_block_image(XLogReaderState *state, int block_id, uint16 *hole_offset,
                                   uint16 *hole_length, uint16 *bimg_len, uint8 *bimg_info);
bool pguana_wal_restore_block_image(XLogReaderState *state, int block_id, char *page);
const char *pguana_rmgr_name(int rmid);
char *pguana_rmgr_desc(XLogReaderState *state, int rmid, int *len);
int pguana_logical_option_count(List *options);
bool pguana_logical_option_at(List *options, int index, const char **name, const char **value);
bool pguana_logical_parse_bool(const char *value, size_t len, bool *out);
TimestampTz pguana_logical_txn_xact_time(ReorderBufferTXN *txn);
const char *pguana_logical_relation_name(Relation rel);
Oid pguana_logical_relation_namespace(Relation rel);
uint32 pguana_logical_relation_relnumber(Relation rel);
bool pguana_logical_relation_is_rewrite(Relation rel);
TupleDesc pguana_logical_relation_desc(Relation rel);
char *pguana_logical_tuple_column_text(HeapTuple tup, TupleDesc desc, int col, bool *isnull,
                                       bool *unchanged_toast);
uint64 pguana_logical_change_lsn(ReorderBufferChange *change);
HeapTuple pguana_logical_change_old_tuple(ReorderBufferChange *change);
HeapTuple pguana_logical_change_new_tuple(ReorderBufferChange *change);
bool pguana_logical_change_truncate_cascade(ReorderBufferChange *change);
bool pguana_logical_change_truncate_restart_sequences(ReorderBufferChange *change);
void pguana_logical_prepare_write(LogicalDecodingContext *ctx, bool last_write);
void pguana_logical_write(LogicalDecodingContext *ctx, bool last_write);
uint64 pguana_lsn_get(Datum d);
Datum pguana_lsn_make(uint64 value);
Datum pguana_xid_make(uint32 value);

#endif
