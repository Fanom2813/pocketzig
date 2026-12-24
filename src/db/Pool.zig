// Partial port of: core/db_retry.go (missing: execLockRetry's "failed query" suffix, goes with the query builder)
// Partial port of: core/db_tx.go (missing: RunInTransaction of the App and its tx clone, go with the App)
//! Many readers and one writer for a database file.
//!
//! A connection belongs to whoever took it, not to a thread: fibers move between threads.
//! Do not take a second writer while holding one (also not `write` inside a transaction):
//! it waits for itself until the query timeout.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sqlite = @import("sqlite.zig");
const Value = @import("value.zig").Value;
const Connection = sqlite.Connection;
const Diagnostic = sqlite.Diagnostic;

const Pool = @This();

pub const Error = sqlite.Error || Io.Cancelable;
/// Waiting for a connection counts against the query timeout.
pub const WaitError = Io.Cancelable || error{Timeout};

pub const Options = struct {
    max_readers: u32 = 120,
    /// Readers that `trim` leaves open although nobody uses them (DataMaxIdleConns).
    idle_readers: u32 = 15,
    query_timeout: ?Io.Duration = .fromSeconds(30),
    busy_timeout_ms: u31 = 10_000,
    max_lock_retries: u32 = 12,
    reader_cache_size_kib: u31 = 8_000,
    writer_cache_size_kib: u31 = 32_000,
    statement_limit: u32 = 128,
};

const none = std.math.maxInt(u32);

const Slot = struct {
    /// Opened on first use. Belongs to whoever popped the slot.
    connection: ?*Connection = null,
    /// The `round` when it was last given back.
    used: u32 = 0,
    next: std.atomic.Value(u32),
};

gpa: Allocator,
io: Io,
/// Owned.
path: []const u8,
options: Options,
writer: *Connection,
queue: Queue = .{},
slots: []Slot,
/// Stack of the free slots: a change counter in the high half (against ABA), the top index in the low one.
free: std.atomic.Value(u64),
/// Callers that found no free slot, and the futex they sleep on.
waiting: std.atomic.Value(u32) = .init(0),
released: std.atomic.Value(u32) = .init(0),
/// Counts the calls of `trim`.
round: std.atomic.Value(u32) = .init(0),

/// `path` must be a file: connections to ":memory:" would not see each other.
/// `gpa` must be thread safe.
pub fn init(gpa: Allocator, io: Io, path: []const u8, options: Options) sqlite.Error!*Pool {
    std.debug.assert(options.max_readers > 0);
    const pool = try gpa.create(Pool);
    errdefer gpa.destroy(pool);
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);
    const slots = try gpa.alloc(Slot, options.max_readers);
    errdefer gpa.free(slots);
    // The stack is last in, first out, so open connections are reused before new ones are opened.
    for (slots, 0..) |*slot, i| {
        slot.* = .{ .next = .init(if (i + 1 < slots.len) @intCast(i + 1) else none) };
    }

    // The writer is opened first: it creates the file and switches it to WAL.
    const writer = try Connection.open(gpa, io, owned_path, .{
        .busy_timeout_ms = options.busy_timeout_ms,
        .cache_size_kib = options.writer_cache_size_kib,
        .timeout = options.query_timeout,
        .statement_limit = options.statement_limit,
    });
    pool.* = .{
        .gpa = gpa,
        .io = io,
        .path = owned_path,
        .options = options,
        .writer = writer,
        .slots = slots,
        .free = .init(0),
    };
    return pool;
}

/// Every connection must have been given back.
pub fn deinit(pool: *Pool) void {
    for (pool.slots) |slot| {
        if (slot.connection) |connection| connection.close();
    }
    pool.writer.close();
    const gpa = pool.gpa;
    gpa.free(pool.slots);
    gpa.free(pool.path);
    gpa.destroy(pool);
}

/// A connection for reading, the caller's own until `release`.
pub fn acquire(pool: *Pool) (sqlite.Error || Io.Cancelable)!*Connection {
    const index = pool.pop() orelse try pool.waitForSlot();
    const slot = &pool.slots[index];
    if (slot.connection) |connection| return connection;

    errdefer pool.push(index);
    const connection = try Connection.open(pool.gpa, pool.io, pool.path, .{
        .busy_timeout_ms = pool.options.busy_timeout_ms,
        .cache_size_kib = pool.options.reader_cache_size_kib,
        .timeout = pool.options.query_timeout,
        .statement_limit = pool.options.statement_limit,
    });
    connection.owner_index = index;
    slot.connection = connection;
    return connection;
}

/// Its statements must be finished.
pub fn release(pool: *Pool, connection: *Connection) void {
    pool.clean(connection);
    pool.slots[connection.owner_index].used = pool.round.load(.monotonic);
    pool.push(connection.owner_index);
}

/// Closes readers that nobody used in the last `rounds` calls, except the `idle_readers` used last.
/// To be called now and then, by one task.
pub fn trim(pool: *Pool, rounds: u32) Allocator.Error!void {
    const now = pool.round.fetchAdd(1, .monotonic) +% 1;
    const taken = try pool.gpa.alloc(u32, pool.slots.len);
    defer pool.gpa.free(taken);
    const closing = try pool.gpa.alloc(*Connection, pool.slots.len);
    defer pool.gpa.free(closing);

    // The one used last is on top. Whoever finds none in this moment waits and is woken by `push`.
    var held: usize = 0;
    while (held < taken.len) : (held += 1) taken[held] = pool.pop() orelse break;
    var open: u32 = 0;
    var closed: usize = 0;
    for (taken[0..held]) |index| {
        const slot = &pool.slots[index];
        const connection = slot.connection orelse continue;
        open += 1;
        if (open <= pool.options.idle_readers or now -% slot.used <= rounds) continue;
        slot.connection = null;
        closing[closed] = connection;
        closed += 1;
    }
    // Back in the same order, with the empty ones below those that are open.
    for ([_]bool{ false, true }) |is_open| {
        var i = held;
        while (i > 0) {
            i -= 1;
            // Read before the push: afterwards it belongs to someone else.
            if (taken[i] != none and (pool.slots[taken[i]].connection != null) == is_open) {
                pool.push(taken[i]);
                taken[i] = none;
            }
        }
    }
    for (closing[0..closed]) |connection| connection.close();
}

/// Nothing of one owner may reach the next.
fn clean(pool: *Pool, connection: *Connection) void {
    connection.cancel = null;
    connection.expect_transaction = false;
    if (connection.inTransaction()) {
        connection.timeout = null;
        // If it fails the connection stays in the transaction and the next release tries again.
        connection.exec("ROLLBACK", &.{}) catch {};
    }
    connection.timeout = pool.options.query_timeout;
}

fn pop(pool: *Pool) ?u32 {
    var old = pool.free.load(.seq_cst);
    while (true) {
        const index: u32 = @truncate(old);
        if (index == none) return null;
        const next = pool.slots[index].next.load(.monotonic);
        old = pool.free.cmpxchgWeak(old, changed(old, next), .seq_cst, .seq_cst) orelse return index;
    }
}

fn push(pool: *Pool, index: u32) void {
    var old = pool.free.load(.monotonic);
    while (true) {
        pool.slots[index].next.store(@truncate(old), .monotonic);
        old = pool.free.cmpxchgWeak(old, changed(old, index), .seq_cst, .monotonic) orelse break;
    }
    // Sequentially consistent with `waitForSlot`: either this sees the waiter or the waiter sees the slot.
    if (pool.waiting.load(.seq_cst) > 0) pool.wakeOne();
}

fn changed(old: u64, index: u32) u64 {
    return ((old >> 32) +% 1) << 32 | index;
}

fn wakeOne(pool: *Pool) void {
    _ = pool.released.fetchAdd(1, .seq_cst);
    pool.io.futexWake(u32, &pool.released.raw, 1);
}

fn waitForSlot(pool: *Pool) WaitError!u32 {
    const deadline = pool.waitDeadline();
    _ = pool.waiting.fetchAdd(1, .seq_cst);
    defer _ = pool.waiting.fetchSub(1, .seq_cst);
    // A wake that this caller got but does not use goes to the next one.
    errdefer pool.wakeOne();
    while (true) {
        const seen = pool.released.load(.seq_cst);
        if (pool.pop()) |index| return index;
        if (deadline == .deadline and deadline.deadline.durationFromNow(pool.io).raw.nanoseconds <= 0) return error.Timeout;
        try pool.io.futexWaitTimeout(u32, &pool.released.raw, seen, deadline);
    }
}

fn waitDeadline(pool: *Pool) Io.Timeout {
    const duration = pool.options.query_timeout orelse return .none;
    return .{ .deadline = .fromNow(pool.io, .{ .raw = duration, .clock = .awake }) };
}

/// The writer, in the order of the calls. Give it back with `releaseWriter`.
pub fn acquireWriter(pool: *Pool) WaitError!*Connection {
    _ = try pool.queue.lock(pool.io, pool.waitDeadline(), null);
    return pool.writer;
}

/// A transaction left open is rolled back.
pub fn releaseWriter(pool: *Pool, connection: *Connection) void {
    std.debug.assert(connection == pool.writer);
    pool.clean(connection);
    pool.queue.unlock(pool.io);
}

pub const WriteResult = struct { changes: i64, last_insert_row_id: i64 };

/// A single write, which another caller may run for the one that waits.
const Job = struct {
    sql: []const u8,
    values: []const Value,
    diagnostic: ?*Diagnostic,
    result: Error!WriteResult = undefined,

    /// Only statements that can not begin or end a transaction. Several in one text are refused later.
    fn shareable(job: Job) bool {
        const sql = std.mem.trimStart(u8, job.sql, " \t\r\n");
        for ([_][]const u8{ "INSERT ", "UPDATE ", "DELETE " }) |word| {
            if (std.ascii.startsWithIgnoreCase(sql, word)) return true;
        }
        return false;
    }

    fn finish(job: *Job, conn: *Connection, outcome: Error!void) void {
        if (outcome) |_| {
            job.result = .{ .changes = conn.changes(), .last_insert_row_id = conn.lastInsertRowId() };
        } else |err| {
            if (job.diagnostic) |d| d.* = conn.last_error;
            job.result = err;
        }
    }
};

/// The most writes in one commit.
const max_shared = 64;

/// One write, retried while the database is locked. Writes that wait at the same time share a commit:
/// the first one runs them all. It returns after the commit, and one that fails does not touch the others.
/// `diagnostic` gets SQLite's message on failure.
pub fn write(pool: *Pool, sql: []const u8, values: []const Value, diagnostic: ?*Diagnostic) Error!WriteResult {
    var job: Job = .{ .sql = sql, .values = values, .diagnostic = diagnostic };
    const share = job.shareable();
    if (!try pool.queue.lock(pool.io, pool.waitDeadline(), if (share) &job else null)) return job.result;
    defer pool.releaseWriter(pool.writer);

    var buffer: [max_shared]*Queue.Waiter = undefined;
    var others: []*Queue.Waiter = buffer[0..0];
    if (share) {
        // Requests that are ready to run get to the queue first. Returns at once when there are none.
        try pool.io.sleep(.zero, .awake);
        others = pool.queue.takeJobs(pool.io, buffer[0 .. max_shared - 1]);
    }
    if (others.len == 0) {
        pool.writeAlone(&job);
        return job.result;
    }

    // The others must not fail because this caller is canceled.
    const protection = pool.io.swapCancelProtection(.blocked);
    defer _ = pool.io.swapCancelProtection(protection);
    if (!pool.writeTogether(&job, others)) {
        pool.writeAlone(&job);
        for (others) |waiter| pool.writeAlone(waiter.job.?);
    }
    // A waiter is gone as soon as it is told.
    for (others) |waiter| waiter.turn.set(pool.io);
    return job.result;
}

fn writeAlone(pool: *Pool, job: *Job) void {
    job.finish(pool.writer, pool.execRetrying(pool.writer, job.sql, job.values));
}

/// False when nothing was saved and each has to run alone.
fn writeTogether(pool: *Pool, first: *Job, others: []const *Queue.Waiter) bool {
    const conn = pool.writer;
    pool.execRetrying(conn, "BEGIN IMMEDIATE", &.{}) catch |err| {
        first.finish(conn, err);
        for (others) |waiter| waiter.job.?.finish(conn, err);
        return true;
    };
    for (0..others.len + 1) |i| {
        const job = if (i == 0) first else others[i - 1].job.?;
        const outcome = conn.execOne(job.sql, job.values);
        // A failed statement undoes only itself, except for the errors where SQLite ends the transaction.
        if (!conn.inTransaction()) return false;
        if (outcome) |_| {} else |err| if (err == error.MultipleStatements) return pool.undoShared(first, others);
        job.finish(conn, outcome);
    }
    pool.execRetrying(conn, "COMMIT", &.{}) catch return pool.undoShared(first, others);
    return true;
}

fn undoShared(pool: *Pool, first: *Job, others: []const *Queue.Waiter) bool {
    const conn = pool.writer;
    if (!conn.inTransaction()) return false;
    conn.exec("ROLLBACK", &.{}) catch |err| {
        // Still in the transaction: another write now would report a success that is never committed.
        if (!conn.inTransaction()) return false;
        first.finish(conn, err);
        for (others) |waiter| waiter.job.?.finish(conn, err);
        return true;
    };
    return false;
}

fn execRetrying(pool: *Pool, connection: *Connection, sql: []const u8, values: []const Value) Error!void {
    const Exec = struct {
        connection: *Connection,
        sql: []const u8,
        values: []const Value,

        fn run(e: @This(), attempt: u32) sqlite.Error!void {
            _ = attempt;
            return e.connection.exec(e.sql, e.values);
        }
    };
    const exec: Exec = .{ .connection = connection, .sql = sql, .values = values };
    return lockRetry(pool.io, pool.options.max_lock_retries, exec, Exec.run);
}

/// The waits between retries, in milliseconds.
const retry_intervals = [_]u16{ 50, 100, 150, 200, 300, 400, 500, 700, 1000 };

pub fn retryInterval(attempt: i64) Io.Duration {
    const last = retry_intervals.len - 1;
    const index: usize = if (attempt < 0 or attempt > last) last else @intCast(attempt);
    return .fromMilliseconds(retry_intervals[index]);
}

/// Calls `operation` again while it fails with a locked database or table. Attempts count from 1.
pub fn lockRetry(
    io: Io,
    max_retries: u32,
    context: anytype,
    comptime operation: fn (@TypeOf(context), u32) sqlite.Error!void,
) Error!void {
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        operation(context, attempt) catch |err| {
            if (attempt > max_retries or (err != error.Busy and err != error.Locked)) return err;
            try io.sleep(retryInterval(attempt), .awake);
            continue;
        };
        return;
    }
}

/// Takes the writer until `commit` or `rollback`.
pub fn begin(pool: *Pool) Error!Transaction {
    const connection = try pool.acquireWriter();
    errdefer pool.releaseWriter(connection);
    // IMMEDIATE takes the write lock now, where the busy timeout applies. A deferred transaction
    // fails without waiting when it has read before another process wrote.
    try pool.execRetrying(connection, "BEGIN IMMEDIATE", &.{});
    connection.expect_transaction = true;
    return .{ .pool = pool, .conn = connection };
}

/// Runs `func` in `current` when there is one, else in a new transaction that commits
/// when `func` succeeds.
pub fn runInTransaction(
    pool: *Pool,
    current: ?*Transaction,
    context: anytype,
    comptime func: fn (@TypeOf(context), *Transaction) anyerror!void,
) anyerror!void {
    if (current) |tx| return func(context, tx);

    var tx = try pool.begin();
    func(context, &tx) catch |err| {
        // The error of `func` is the one to report, not one of a callback.
        tx.end(err) catch {};
        return err;
    };
    try tx.commit();
}

pub const Transaction = struct {
    pool: *Pool,
    /// Reads inside the transaction go here too.
    conn: *Connection,
    callbacks: std.ArrayList(Callback) = .empty,
    done: bool = false,
    /// SQLite's message when `commit` fails.
    diagnostic: Diagnostic = .{},

    pub const Callback = struct {
        context: ?*anyopaque,
        /// `failure` is null after a commit.
        func: *const fn (context: ?*anyopaque, failure: ?anyerror) anyerror!void,
    };

    pub fn connection(tx: *Transaction) *Connection {
        std.debug.assert(!tx.done);
        return tx.conn;
    }

    pub fn exec(tx: *Transaction, sql: []const u8, values: []const Value) sqlite.Error!void {
        return tx.connection().exec(sql, values);
    }

    /// Called after the transaction ends and the writer is free again.
    pub fn onComplete(tx: *Transaction, callback: Callback) Allocator.Error!void {
        std.debug.assert(!tx.done);
        try tx.callbacks.append(tx.pool.gpa, callback);
    }

    /// All callbacks run. Fails with the commit's error, else with the first callback error.
    pub fn commit(tx: *Transaction) anyerror!void {
        std.debug.assert(!tx.done);
        var failure: ?anyerror = null;
        if (tx.conn.inTransaction()) {
            tx.conn.expect_transaction = false;
            tx.conn.timeout = null;
            tx.pool.execRetrying(tx.conn, "COMMIT", &.{}) catch |err| {
                tx.diagnostic = tx.conn.last_error;
                failure = err;
            };
        } else {
            failure = error.TransactionAborted;
        }
        return tx.end(failure);
    }

    /// Does nothing after `commit`, so it can be deferred.
    pub fn rollback(tx: *Transaction) void {
        if (tx.done) return;
        // Callback errors have nowhere to go from a deferred rollback.
        tx.end(error.RolledBack) catch {};
    }

    fn end(tx: *Transaction, failure: ?anyerror) anyerror!void {
        if (tx.done) return;
        tx.done = true;
        const pool = tx.pool;
        pool.releaseWriter(tx.conn); // rolls back what is still open
        defer tx.callbacks.deinit(pool.gpa);
        var callback_failure: ?anyerror = null;
        for (tx.callbacks.items) |callback| {
            callback.func(callback.context, failure) catch |err| {
                if (callback_failure == null) callback_failure = err;
            };
        }
        if (failure) |err| return err;
        if (callback_failure) |err| return err;
    }
};

/// A lock served in the order of arrival, waiting through `Io`.
const Queue = struct {
    mutex: Io.Mutex = .init,
    locked: bool = false,
    waiters: std.DoublyLinkedList = .{},
    count: u32 = 0,

    const Waiter = struct {
        node: std.DoublyLinkedList.Node = .{},
        turn: Io.Event = .unset,
        /// What to do for it, when whoever has the lock may do that.
        job: ?*Job = null,
        /// Its job is done by another: `turn` then means finished, not locked.
        taken: bool = false,
    };

    /// False when another caller did `job`, and the lock is not held.
    fn lock(queue: *Queue, io: Io, timeout: Io.Timeout, job: ?*Job) WaitError!bool {
        queue.mutex.lockUncancelable(io);
        if (!queue.locked) {
            queue.locked = true;
            queue.mutex.unlock(io);
            return true;
        }
        var waiter: Waiter = .{ .job = job };
        queue.waiters.append(&waiter.node);
        queue.count += 1;
        queue.mutex.unlock(io);

        waiter.turn.waitTimeout(io, timeout) catch |err| {
            queue.mutex.lockUncancelable(io);
            if (waiter.taken) {
                queue.mutex.unlock(io);
                // Too late to stop: the other one still uses this frame, and the result is real.
                waiter.turn.waitUncancelable(io);
                if (err == error.Canceled) io.recancel();
                return false;
            }
            const granted = waiter.turn.isSet();
            if (!granted) {
                queue.waiters.remove(&waiter.node);
                queue.count -= 1;
            }
            queue.mutex.unlock(io);
            // The turn came together with the failure: pass it on.
            if (granted) queue.unlock(io);
            return err;
        };
        return !waiter.taken;
    }

    /// Takes the jobs at the head of the queue, in their order. Each needs its `turn` set when done.
    fn takeJobs(queue: *Queue, io: Io, buffer: []*Waiter) []*Waiter {
        queue.mutex.lockUncancelable(io);
        defer queue.mutex.unlock(io);
        var n: usize = 0;
        while (n < buffer.len) : (n += 1) {
            const node = queue.waiters.first orelse break;
            const waiter: *Waiter = @alignCast(@fieldParentPtr("node", node));
            if (waiter.job == null) break;
            queue.waiters.remove(node);
            queue.count -= 1;
            waiter.taken = true;
            buffer[n] = waiter;
        }
        return buffer[0..n];
    }

    fn unlock(queue: *Queue, io: Io) void {
        queue.mutex.lockUncancelable(io);
        defer queue.mutex.unlock(io);
        const node = queue.waiters.popFirst() orelse {
            queue.locked = false;
            return;
        };
        queue.count -= 1;
        const waiter: *Waiter = @alignCast(@fieldParentPtr("node", node));
        waiter.turn.set(io);
    }

    fn len(queue: *Queue, io: Io) u32 {
        queue.mutex.lockUncancelable(io);
        defer queue.mutex.unlock(io);
        return queue.count;
    }
};

const testing = std.testing;

const TestPool = struct {
    tmp: testing.TmpDir,
    buffer: [128]u8 = undefined,
    path: []const u8 = undefined,
    pool: *Pool = undefined,

    fn init(t: *TestPool, options: Options) !void {
        t.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer t.tmp.cleanup();
        t.path = try std.fmt.bufPrint(&t.buffer, ".zig-cache/tmp/{s}/data.db", .{t.tmp.sub_path});
        t.pool = try Pool.init(testing.allocator, testing.io, t.path, options);
    }

    fn deinit(t: *TestPool) void {
        t.pool.deinit();
        t.tmp.cleanup();
    }
};

fn count(connection: *Connection, sql: []const u8) !i64 {
    const statement = try connection.prepare(sql);
    defer statement.finish();
    try testing.expect(try statement.step());
    return statement.column(0).integer;
}

fn readCount(pool: *Pool, sql: []const u8) !i64 {
    const connection = try pool.acquire();
    defer pool.release(connection);
    return count(connection, sql);
}

fn pause() void {
    testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
}

// Ported from: core/db_retry_test.go
test retryInterval {
    try testing.expectEqual(1000, retryInterval(-1).toMilliseconds());
    try testing.expectEqual(1000, retryInterval(999).toMilliseconds());
    try testing.expectEqual(200, retryInterval(3).toMilliseconds());
}

test lockRetry {
    const Scenario = struct {
        err: ?sqlite.Error,
        fail_until_attempt: u32,
        expected_attempts: u32,
        last_attempt: u32 = 0,

        fn run(s: *@This(), attempt: u32) sqlite.Error!void {
            s.last_attempt = attempt;
            if (attempt < s.fail_until_attempt) {
                if (s.err) |err| return err;
            }
        }
    };
    var scenarios = [_]Scenario{
        .{ .err = null, .fail_until_attempt = 3, .expected_attempts = 1 },
        .{ .err = error.Sqlite, .fail_until_attempt = 3, .expected_attempts = 1 }, // Go: "test"
        .{ .err = error.Busy, .fail_until_attempt = 3, .expected_attempts = 3 }, // "database is locked"
        .{ .err = error.Locked, .fail_until_attempt = 3, .expected_attempts = 3 }, // "table is locked"
    };
    for (&scenarios) |*s| {
        const result = lockRetry(testing.io, s.fail_until_attempt + 2, s, Scenario.run);
        try testing.expectEqual(s.expected_attempts, s.last_attempt);
        if (s.fail_until_attempt == s.expected_attempts or s.err == null) {
            try result;
        } else {
            try testing.expectError(s.err.?, result);
        }
    }
}

test "readers are opened when needed and reused" {
    var t: TestPool = undefined;
    try t.init(.{ .max_readers = 4 });
    defer t.deinit();

    const first = try t.pool.acquire();
    const second = try t.pool.acquire();
    try testing.expect(first != second);
    try testing.expectEqual(-8000, try count(first, "PRAGMA cache_size"));
    try testing.expectEqual(-32000, try count(t.pool.writer, "PRAGMA cache_size"));
    t.pool.release(first);
    try testing.expectEqual(first, try t.pool.acquire());
    t.pool.release(first);
    t.pool.release(second);

    var opened: usize = 0;
    for (t.pool.slots) |slot| opened += @intFromBool(slot.connection != null);
    try testing.expectEqual(2, opened);
}

test "trim closes the readers that were idle for long" {
    var t: TestPool = undefined;
    try t.init(.{ .max_readers = 6, .idle_readers = 1 });
    defer t.deinit();
    const Opened = struct {
        fn count(pool: *Pool) usize {
            var n: usize = 0;
            for (pool.slots) |slot| n += @intFromBool(slot.connection != null);
            return n;
        }
    };
    var readers: [4]*Connection = undefined;
    for (&readers) |*reader| reader.* = try t.pool.acquire();
    // One stays with its owner, whatever happens.
    for (readers[0..3]) |reader| t.pool.release(reader);
    try t.pool.trim(2);
    try t.pool.trim(2);
    try testing.expectEqual(4, Opened.count(t.pool));
    // The one that is in use keeps its place among the open ones.
    const busy = try t.pool.acquire();
    try testing.expectEqual(readers[2], busy);
    t.pool.release(busy);
    try t.pool.trim(2);
    try testing.expectEqual(2, Opened.count(t.pool));
    try testing.expectEqual(readers[2], try t.pool.acquire());
    try testing.expectEqual(1, try count(readers[3], "SELECT 1"));
    t.pool.release(readers[2]);
    t.pool.release(readers[3]);
    // Every slot is still there.
    var all: [6]*Connection = undefined;
    for (&all) |*reader| reader.* = try t.pool.acquire();
    try testing.expectEqual(null, t.pool.pop());
    for (all) |reader| t.pool.release(reader);
}

test "release rolls back a transaction that was left open" {
    var t: TestPool = undefined;
    try t.init(.{ .max_readers = 1 });
    defer t.deinit();

    const connection = try t.pool.acquire();
    try connection.exec("BEGIN", &.{});
    var cancel: std.atomic.Value(bool) = .init(true);
    connection.cancel = &cancel;
    t.pool.release(connection);
    try testing.expect(!connection.inTransaction());
    try testing.expectEqual(null, connection.cancel);
}

test "8 readers while the writer commits" {
    var t: TestPool = undefined;
    try t.init(.{ .max_readers = 4 });
    defer t.deinit();
    _ = try t.pool.write("CREATE TABLE t (x)", &.{}, null);

    const Shared = struct {
        pool: *Pool,
        stop: std.atomic.Value(bool) = .init(false),
        failures: std.atomic.Value(u32) = .init(0),
        reads: std.atomic.Value(u32) = .init(0),

        fn read(s: *@This()) void {
            var last: i64 = 0;
            while (!s.stop.load(.acquire)) {
                const rows = readCount(s.pool, "SELECT count(*) FROM t") catch return s.fail();
                // Only whole transactions are visible, and none goes away again.
                if (@mod(rows, 2) != 0 or rows < last) return s.fail();
                last = rows;
                _ = s.reads.fetchAdd(1, .monotonic);
            }
        }

        fn fail(s: *@This()) void {
            _ = s.failures.fetchAdd(1, .monotonic);
        }
    };
    var shared: Shared = .{ .pool = t.pool };
    var threads: [8]std.Thread = undefined;
    var started: usize = 0;
    {
        defer {
            shared.stop.store(true, .release);
            for (threads[0..started]) |thread| thread.join();
        }
        while (started < threads.len) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, Shared.read, .{&shared});
        }
        for (0..100) |_| {
            var tx = try t.pool.begin();
            defer tx.rollback();
            try tx.exec("INSERT INTO t VALUES (1)", &.{});
            try tx.exec("INSERT INTO t VALUES (2)", &.{});
            try tx.commit();
        }
        while (shared.reads.load(.monotonic) < 100 and shared.failures.load(.monotonic) == 0) pause();
    }
    try testing.expectEqual(0, shared.failures.load(.monotonic));
    try testing.expectEqual(200, try readCount(t.pool, "SELECT count(*) FROM t"));
}

test "a full pool makes the next reader wait" {
    var t: TestPool = undefined;
    try t.init(.{ .max_readers = 2 });
    defer t.deinit();

    const first = try t.pool.acquire();
    const second = try t.pool.acquire();

    const Waiting = struct {
        pool: *Pool,
        got: std.atomic.Value(?*Connection) = .init(null),

        fn run(w: *@This()) void {
            const connection = w.pool.acquire() catch return;
            w.got.store(connection, .release);
            w.pool.release(connection);
        }
    };
    var waiting: Waiting = .{ .pool = t.pool };
    const thread = try std.Thread.spawn(.{}, Waiting.run, .{&waiting});
    while (t.pool.waiting.load(.seq_cst) == 0) pause();
    const early = waiting.got.load(.acquire);
    t.pool.release(second);
    thread.join();
    t.pool.release(first);
    try testing.expectEqual(null, early);
    try testing.expectEqual(second, waiting.got.load(.acquire));
}

test "many threads share few readers" {
    var t: TestPool = undefined;
    try t.init(.{ .max_readers = 2 });
    defer t.deinit();

    const Shared = struct {
        pool: *Pool,
        failures: std.atomic.Value(u32) = .init(0),

        fn run(s: *@This()) void {
            for (0..200) |_| {
                const got = readCount(s.pool, "SELECT 1") catch 0;
                if (got != 1) _ = s.failures.fetchAdd(1, .monotonic);
            }
        }
    };
    var shared: Shared = .{ .pool = t.pool };
    var threads: [6]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    while (started < threads.len) : (started += 1) {
        threads[started] = try std.Thread.spawn(.{}, Shared.run, .{&shared});
    }
    for (threads) |thread| thread.join();
    started = 0;
    try testing.expectEqual(0, shared.failures.load(.monotonic));
}

test "waiting for a connection counts against the query timeout" {
    var t: TestPool = undefined;
    try t.init(.{ .max_readers = 1, .query_timeout = .fromMilliseconds(100) });
    defer t.deinit();

    const reader = try t.pool.acquire();
    try testing.expectError(error.Timeout, t.pool.acquire());
    t.pool.release(reader);
    t.pool.release(try t.pool.acquire());

    const writer = try t.pool.acquireWriter();
    try testing.expectError(error.Timeout, t.pool.acquireWriter());
    try testing.expectEqual(0, t.pool.queue.len(testing.io));
    t.pool.releaseWriter(writer);
    t.pool.releaseWriter(try t.pool.acquireWriter());
}

test "the writer is served in the order of the calls" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();

    const Shared = struct {
        pool: *Pool,
        order: [4]usize = undefined,
        served: usize = 0,

        fn run(s: *@This(), id: usize) void {
            const connection = s.pool.acquireWriter() catch return;
            defer s.pool.releaseWriter(connection);
            s.order[s.served] = id;
            s.served += 1;
        }
    };
    var shared: Shared = .{ .pool = t.pool };
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    {
        const writer = try t.pool.acquireWriter();
        defer {
            t.pool.releaseWriter(writer);
            for (threads[0..started]) |thread| thread.join();
        }
        while (started < threads.len) {
            threads[started] = try std.Thread.spawn(.{}, Shared.run, .{ &shared, started });
            started += 1;
            while (t.pool.queue.len(testing.io) < started) pause();
        }
    }
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, &shared.order);
}

test "a cancelled wait for the writer leaves the queue" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();

    const writer = try t.pool.acquireWriter();
    var future = try testing.io.concurrent(acquireWriter, .{t.pool});
    while (t.pool.queue.len(testing.io) == 0) pause();
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    try testing.expectEqual(0, t.pool.queue.len(testing.io));
    t.pool.releaseWriter(writer);
    t.pool.releaseWriter(try t.pool.acquireWriter());
}

/// Records the calls and writes from the callback, which needs the writer to be free.
const Completion = struct {
    pool: *Pool,
    calls: u32 = 0,
    failure: ?anyerror = null,
    result: anyerror!void = {},

    fn run(context: ?*anyopaque, failure: ?anyerror) anyerror!void {
        const completion: *Completion = @ptrCast(@alignCast(context.?));
        completion.calls += 1;
        completion.failure = failure;
        _ = try completion.pool.write("INSERT INTO log VALUES (1)", &.{}, null);
        return completion.result;
    }

    fn callback(completion: *Completion) Transaction.Callback {
        return .{ .context = completion, .func = run };
    }
};

fn createTables(pool: *Pool) !void {
    _ = try pool.write("CREATE TABLE t (x UNIQUE); CREATE TABLE log (x)", &.{}, null);
}

test "a transaction that rolls back" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();
    try createTables(t.pool);
    var completion: Completion = .{ .pool = t.pool };

    {
        var tx = try t.pool.begin();
        defer tx.rollback();
        try tx.onComplete(completion.callback());
        try tx.exec("INSERT INTO t VALUES (1)", &.{});
        // Seen inside, not outside.
        try testing.expectEqual(1, try count(tx.connection(), "SELECT count(*) FROM t"));
        try testing.expectEqual(0, try readCount(t.pool, "SELECT count(*) FROM t"));
    }
    try testing.expectEqual(1, completion.calls);
    try testing.expectEqual(error.RolledBack, completion.failure.?);
    try testing.expectEqual(0, try readCount(t.pool, "SELECT count(*) FROM t"));
}

// The cases of core/db_tx_test.go TestRunInTransaction, on plain rows.
test "nested transactions join the outer one" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();
    try createTables(t.pool);
    _ = try t.pool.write("INSERT INTO t VALUES (1)", &.{}, null);

    const Run = struct {
        pool: *Pool,
        inner_result: anyerror!void,
        completion: Completion,

        fn outer(r: *@This(), tx: *Transaction) anyerror!void {
            try tx.onComplete(r.completion.callback());
            try r.pool.runInTransaction(tx, r, inner);
        }

        fn inner(r: *@This(), tx: *Transaction) anyerror!void {
            try tx.exec("DELETE FROM t", &.{});
            return r.inner_result;
        }
    };

    var failing: Run = .{ .pool = t.pool, .inner_result = error.Test, .completion = .{ .pool = t.pool } };
    try testing.expectError(error.Test, t.pool.runInTransaction(null, &failing, Run.outer));
    try testing.expectEqual(error.Test, failing.completion.failure.?);
    try testing.expectEqual(1, try readCount(t.pool, "SELECT count(*) FROM t"));

    var successful: Run = .{ .pool = t.pool, .inner_result = {}, .completion = .{ .pool = t.pool } };
    try t.pool.runInTransaction(null, &successful, Run.outer);
    try testing.expectEqual(1, successful.completion.calls);
    try testing.expectEqual(null, successful.completion.failure);
    try testing.expectEqual(0, try readCount(t.pool, "SELECT count(*) FROM t"));
    try testing.expectEqual(2, try readCount(t.pool, "SELECT count(*) FROM log"));

    // A failing callback does not undo the commit, but is reported.
    successful.completion.result = error.Callback;
    try testing.expectError(error.Callback, t.pool.runInTransaction(null, &successful, Run.outer));
}

test "a failing commit rolls back and keeps the message" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();
    try createTables(t.pool);
    _ = try t.pool.write(
        "CREATE TABLE p (id INTEGER PRIMARY KEY); CREATE TABLE ch (p REFERENCES p (id) DEFERRABLE INITIALLY DEFERRED)",
        &.{},
        null,
    );
    var completion: Completion = .{ .pool = t.pool };

    var tx = try t.pool.begin();
    defer tx.rollback();
    try tx.onComplete(completion.callback());
    try tx.exec("INSERT INTO ch VALUES (5)", &.{});
    try testing.expectError(error.Constraint, tx.commit());
    try testing.expectEqualStrings("constraint failed: FOREIGN KEY constraint failed (787)", tx.diagnostic.message());
    try testing.expectEqual(error.Constraint, completion.failure.?);
    try testing.expectEqual(0, try readCount(t.pool, "SELECT count(*) FROM ch"));
}

test "nothing runs after SQLite rolled the transaction back by itself" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();
    try createTables(t.pool);

    var tx = try t.pool.begin();
    defer tx.rollback();
    try tx.exec("INSERT INTO t VALUES (1)", &.{});
    try testing.expectError(error.Constraint, tx.exec("INSERT OR ROLLBACK INTO t VALUES (1)", &.{}));
    try testing.expectError(error.TransactionAborted, tx.exec("INSERT INTO t VALUES (2)", &.{}));
    try testing.expectError(error.TransactionAborted, tx.commit());
    try testing.expectEqual(0, try readCount(t.pool, "SELECT count(*) FROM t"));
}

test "a busy database" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();
    try createTables(t.pool);

    // A second pool stands for another process.
    const other = try Pool.init(testing.allocator, testing.io, t.path, .{ .busy_timeout_ms = 0, .max_lock_retries = 1 });
    defer other.deinit();

    var tx = try t.pool.begin();
    defer tx.rollback();
    try tx.exec("INSERT INTO t VALUES (1)", &.{});

    var diagnostic: Diagnostic = .{};
    try testing.expectError(error.Busy, other.write("INSERT INTO t VALUES (2)", &.{}, &diagnostic));
    try testing.expectEqualStrings("database is locked (5) (SQLITE_BUSY)", diagnostic.message());
    try testing.expectError(error.Busy, other.begin());
    // Readers are not blocked by the writer.
    try testing.expectEqual(0, try readCount(other, "SELECT count(*) FROM t"));

    // The retries get through once the lock is gone.
    other.options.max_lock_retries = 12;
    const Write = struct {
        fn run(pool: *Pool, done: *std.atomic.Value(bool)) void {
            _ = pool.write("INSERT INTO t VALUES (2)", &.{}, null) catch return;
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Write.run, .{ other, &done });
    testing.io.sleep(.fromMilliseconds(120), .awake) catch {};
    const committed = tx.commit();
    thread.join();
    try committed;
    try testing.expect(done.load(.acquire));
    try testing.expectEqual(2, try readCount(other, "SELECT count(*) FROM t"));
}

/// Runs `statements` as writes that wait together behind a held writer.
fn writeWaiting(t: *TestPool, statements: []const []const u8, results: []Error!WriteResult) !void {
    const Writer = struct {
        fn run(pool: *Pool, sql: []const u8, result: *Error!WriteResult) void {
            result.* = pool.write(sql, &.{}, null);
        }
    };
    const held = try t.pool.acquireWriter();
    var group: Io.Group = .init;
    for (statements, results, 1..) |sql, *result, waiting| {
        group.concurrent(testing.io, Writer.run, .{ t.pool, sql, result }) catch |err| {
            t.pool.releaseWriter(held);
            group.cancel(testing.io);
            return err;
        };
        // One after another, so that the order is known.
        while (t.pool.queue.len(testing.io) < waiting) try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    t.pool.releaseWriter(held);
    try group.await(testing.io);
}

test "waiting writes share a commit and fail alone" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();
    _ = try t.pool.write("CREATE TABLE t (id INTEGER PRIMARY KEY, x UNIQUE)", &.{}, null);
    const c = @import("c");
    const Commits = struct {
        fn countOne(context: ?*anyopaque) callconv(.c) c_int {
            const n: *u32 = @ptrCast(@alignCast(context.?));
            n.* += 1;
            return 0;
        }
    };
    var commits: u32 = 0;
    _ = c.sqlite3_commit_hook(t.pool.writer.db, Commits.countOne, &commits);
    defer _ = c.sqlite3_commit_hook(t.pool.writer.db, null, null);
    var results: [4]Error!WriteResult = undefined;
    try writeWaiting(&t, &.{
        "INSERT INTO t (x) VALUES (1)",
        "INSERT INTO t (x) VALUES (1)",
        "INSERT INTO t (x) VALUES (2), (3)",
        "UPDATE t SET x = 4 WHERE x = 2",
    }, &results);
    try testing.expectEqual(1, commits);
    try testing.expectEqual(1, (try results[0]).last_insert_row_id);
    try testing.expectError(error.Constraint, results[1]);
    try testing.expectEqual(2, (try results[2]).changes);
    try testing.expectEqual(1, (try results[3]).changes);
    try testing.expectEqual(3, try count(t.pool.writer, "SELECT count(*) FROM t"));
}

test "a write that ends the shared transaction or fails its commit takes no other with it" {
    var t: TestPool = undefined;
    try t.init(.{});
    defer t.deinit();
    _ = try t.pool.write("CREATE TABLE t (x UNIQUE); CREATE TABLE child (t REFERENCES t (x) DEFERRABLE INITIALLY DEFERRED); INSERT INTO t VALUES (1)", &.{}, null);
    var results: [3]Error!WriteResult = undefined;
    try writeWaiting(&t, &.{ "INSERT INTO t VALUES (2)", "INSERT OR ROLLBACK INTO t VALUES (1)", "INSERT INTO t VALUES (3)" }, &results);
    _ = try results[0];
    try testing.expectError(error.Constraint, results[1]);
    _ = try results[2];

    try writeWaiting(&t, &.{ "INSERT INTO t VALUES (4)", "INSERT INTO child VALUES (99)", "INSERT INTO t VALUES (5); INSERT INTO t VALUES (6)" }, &results);
    _ = try results[0];
    try testing.expectError(error.Constraint, results[1]);
    _ = try results[2];
    try testing.expectEqual(6, try count(t.pool.writer, "SELECT count(*) FROM t"));
    try testing.expectEqual(0, try count(t.pool.writer, "SELECT count(*) FROM child"));
    try testing.expect(!t.pool.writer.inTransaction());
}
