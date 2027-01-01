const c = @import("pguana_c");

/// A PostgreSQL relation lock mode. Use .none only if no lock is necessary.
pub const LockMode = enum(c.LOCKMODE) {
    none = c.NoLock,
    access_share = c.AccessShareLock,
    row_share = c.RowShareLock,
    row_exclusive = c.RowExclusiveLock,
    share_update_exclusive = c.ShareUpdateExclusiveLock,
    share = c.ShareLock,
    share_row_exclusive = c.ShareRowExclusiveLock,
    exclusive = c.ExclusiveLock,
    access_exclusive = c.AccessExclusiveLock,
};
