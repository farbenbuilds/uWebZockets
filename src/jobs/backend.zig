//! Keep worker and transaction identity checks at the SQL boundary.
const features = @import("module_options");
const sql = @import("../sql/root.zig");
const lifecycle = @import("../modules/service.zig");
const timer = @import("../core/timer.zig");
const Loop = @import("../core/loop.zig").Loop;
const types = @import("types.zig");
const pg = @import("postgres.zig");
const lite = if (features.sqlite) @import("sqlite.zig") else struct {};

/// A stable per-request slot. The inactive SQLite backend contributes no storage.
pub const Operation = struct {
    postgres: pg.Operation = .{},
    sqlite: if (features.sqlite) lite.Operation else void = if (features.sqlite) .{} else {},
};

/// PostgreSQL transactions pin a connection. SQLite uses its active connection.
pub const Transaction = union(enum) {
    postgres: *sql.Tx,
    sqlite: if (features.sqlite) *sql.sqlite.Db else void,
};

/// The caller retains the store and its worker-local database until after shutdown.
pub const Backend = union(enum) {
    postgres: *pg.Store,
    sqlite: if (features.sqlite) *lite.Store else void,

    pub fn validate(self: Backend, migrations: ?*sql.MigrationService) types.Error!void {
        switch (self) {
            .postgres => |store| {
                try store.validate();
                if (migrations) |service| {
                    if (service.runner.db != store.db) return error.InvalidConfiguration;
                }
            },
            .sqlite => |store| {
                if (!features.sqlite or migrations != null) return error.InvalidConfiguration;
                if (!store.db.sealed or store.db.handle == null) return error.InvalidConfiguration;
            },
        }
    }

    pub fn check_worker(self: Backend, worker: *const lifecycle.WorkerContext, scheduler: *timer.Scheduler) lifecycle.ServiceError!void {
        const loop: *Loop = @ptrCast(@alignCast(worker.loop));
        if (scheduler.loop != loop.get_xev_loop()) return error.InvalidConfiguration;
        if (self != .postgres) return;
        const db = self.postgres.db;
        if (!db.started or db.stopping or db.pool.worker_index != worker.worker_index) return error.InvalidConfiguration;
        if (db.loop != loop or db.scheduler != scheduler) return error.InvalidConfiguration;
    }

    pub fn ready(self: Backend) bool {
        return switch (self) {
            .postgres => |store| store.db.ready(),
            .sqlite => |store| features.sqlite and store.db.handle != null,
        };
    }

    pub fn enqueue(
        self: Backend,
        op: *Operation,
        tx: Transaction,
        job: types.Enqueue,
        context: *anyopaque,
        callback: types.Callback,
    ) types.Error!void {
        switch (self) {
            .postgres => |store| {
                if (tx != .postgres) return error.InvalidTransaction;
                try store.enqueue(&op.postgres, tx.postgres, job, context, callback);
            },
            .sqlite => |store| {
                if (!features.sqlite or tx != .sqlite or tx.sqlite != store.db) return error.InvalidTransaction;
                try store.enqueue(&op.sqlite, job, context, callback);
            },
        }
    }

    pub fn submit(
        self: Backend,
        op: *Operation,
        action: types.Action,
        context: *anyopaque,
        callback: types.Callback,
    ) types.Error!void {
        switch (self) {
            .postgres => |store| try store.submit(&op.postgres, action, context, callback),
            .sqlite => |store| {
                if (!features.sqlite) return error.InvalidConfiguration;
                try store.submit(&op.sqlite, action, context, callback);
            },
        }
    }
};
