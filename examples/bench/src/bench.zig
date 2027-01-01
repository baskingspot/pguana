//! The benchmark registry: each row names a function in bench_impl.zig.

const pguana = @import("pguana");

const impl = @import("bench_impl.zig");

pub const benchmarks = .{
    pguana.benchmark("NoopCall", impl.benchNoopCall),
    pguana.benchmark("AddCall", impl.benchAddCall),
    pguana.benchmark("AllocPrint", impl.benchAllocPrint),
    pguana.benchmark("GuardCall", impl.benchGuardCall),
    pguana.benchmark("FmgrCalls32", impl.benchFmgrCalls),
    pguana.benchmark("FmgrCalls32Outer", impl.benchFmgrCallsOuter),
    pguana.benchmark("SpiExec", impl.benchSpiExec),
    pguana.benchmark("SpiQuery", impl.benchSpiQuery),
    pguana.benchmark("SpiPrepared", impl.benchSpiPrepared),
    pguana.benchmark("SpiArrayParam", impl.benchSpiArrayParam),
    pguana.benchmark("HookPostParseDirect", impl.benchHookPostParseDirect),
    pguana.benchmark("HookPostParseGuarded", impl.benchHookPostParseGuarded),
    pguana.benchmark("HookExecutorDirect", impl.benchHookExecutorDirect),
    pguana.benchmark("HookExecutorGuarded", impl.benchHookExecutorGuarded),
};
