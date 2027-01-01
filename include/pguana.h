/* The PostgreSQL headers pguana translates into Zig declarations.
 *
 * translate-c turns this file into the `pguana_c` module. Add a header here
 * when an extension needs it, or pass `.extra_headers` to the build helper in
 * the extension's build.zig.
 */

#ifndef PGUANA_H
#define PGUANA_H

#include "postgres.h"
/* translate-c derives a container member alias named after every function
 * that takes the struct; extract_variadic_args would collide with the
 * flexible-array accessor for FunctionCallInfoBaseData.args. Rename the
 * field in this translation unit only. */
#define args pguana_fcinfo_args
#include "fmgr.h"
#undef args
#include "access/rmgr.h"
#include "access/xlog.h"
#include "access/xlog_internal.h"
#include "access/xlogreader.h"
#include "access/xlogrecord.h"
#include "access/xlogrecovery.h"
#include "access/xlogutils.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "varatt.h"
#include "access/table.h"
#include "catalog/namespace.h"
#include "catalog/pg_attribute.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "catalog/pg_type.h"
#include "executor/spi.h"
#include "lib/stringinfo.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "nodes/pg_list.h"
#include "postmaster/bgworker.h"
#include "postmaster/interrupt.h"
#include "storage/latch.h"
#include "utils/wait_classes.h"
#include "utils/wait_event.h"
#include "parser/analyze.h"
#include "parser/parse_expr.h"
#include "parser/parse_type.h"
#include "tcop/tcopprot.h"
#include "tcop/utility.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/elog.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/syscache.h"
#include "utils/resowner.h"
#include "utils/tuplestore.h"
#include "commands/defrem.h"
#include "catalog/pg_class.h"
#include "replication/logical.h"
#include "replication/output_plugin.h"
#include "replication/reorderbuffer.h"
#include "replication/slot.h"
#include "utils/pg_lsn.h"
#include "utils/rel.h"
#include "utils/relcache.h"

#endif
