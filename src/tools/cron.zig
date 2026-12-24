// Ported from: tools/cron/cron.go, job.go, schedule.go
const std = @import("std");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const second: i64 = 1_000_000_000;

/// A parsed single time moment. `day_of_week` is 0 for Sunday.
pub const Moment = struct {
    minute: u32 = 0,
    hour: u32 = 0,
    day: u32 = 0,
    month: u32 = 0,
    day_of_week: u32 = 0,

    /// `seconds` since the Unix epoch, already shifted to the wanted time zone. Earlier times give the epoch.
    pub fn init(seconds: i64) Moment {
        // Not negative after @max, and a remainder of 7 is small.
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) };
        const day = epoch.getEpochDay();
        const month_day = day.calculateYearDay().calculateMonthDay();
        const time = epoch.getDaySeconds();
        return .{
            .minute = time.getMinutesIntoHour(),
            .hour = time.getHoursIntoDay(),
            .day = @as(u32, month_day.day_index) + 1,
            .month = @backingInt(month_day.month),
            // 1970-01-01 was a Thursday.
            .day_of_week = @intCast((@as(u64, day.day) + 4) % 7),
        };
    }
};

/// Go's time.Location as far as cron needs it. A `tz` value is borrowed and must outlive the cron.
pub const Zone = union(enum) {
    /// Seconds east of UTC.
    fixed: i32,
    tz: *const std.tz.Tz,

    pub const utc: Zone = .{ .fixed = 0 };

    pub fn offset(zone: Zone, seconds: i64) i32 {
        switch (zone) {
            .fixed => |value| return value,
            .tz => |tz| {
                var i = tz.transitions.len;
                while (i > 0) : (i -= 1) {
                    if (tz.transitions[i - 1].ts <= seconds) return tz.transitions[i - 1].timetype.offset;
                }
                return if (tz.timetypes.len > 0) tz.timetypes[0].offset else 0;
            },
        }
    }
};

/// Holds the message of a schedule that could not be parsed, as Go words it.
pub const Diagnostic = struct {
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) Bytes {
        return self.buf[0..self.len];
    }

    fn fail(self: ?*Diagnostic, comptime format: []const u8, args: anytype) error{InvalidExpression} {
        if (self) |diag| {
            var writer: std.Io.Writer = .fixed(&diag.buf);
            writer.print(format, args) catch {};
            diag.len = writer.end;
        }
        return error.InvalidExpression;
    }
};

const macros = [_][2]Bytes{
    .{ "@yearly", "0 0 1 1 *" },  .{ "@annually", "0 0 1 1 *" }, .{ "@monthly", "0 0 1 * *" },
    .{ "@weekly", "0 0 * * 0" },  .{ "@daily", "0 0 * * *" },    .{ "@midnight", "0 0 * * *" },
    .{ "@hourly", "0 * * * *" },
};

/// The slots of each segment as bit sets: bit `n` is set when the value `n` is due.
pub const Schedule = struct {
    minutes: u64,
    hours: u64,
    days: u64,
    months: u64,
    days_of_week: u64,

    pub fn isDue(s: Schedule, m: Moment) bool {
        return has(s.minutes, m.minute) and has(s.hours, m.hour) and has(s.days, m.day) and
            has(s.days_of_week, m.day_of_week) and has(s.months, m.month);
    }

    fn has(set: u64, value: u32) bool {
        return value < 64 and set >> @intCast(value) & 1 != 0;
    }

    pub fn parse(expression: Bytes, diag: ?*Diagnostic) error{InvalidExpression}!Schedule {
        return parseExpanded(expand(expression), diag);
    }

    /// The expression with a macro replaced.
    pub fn expand(expression: Bytes) Bytes {
        for (macros) |macro| if (std.mem.eql(u8, macro[0], expression)) return macro[1];
        return expression;
    }

    fn parseExpanded(expression: Bytes, diag: ?*Diagnostic) error{InvalidExpression}!Schedule {
        var segments: [5]Bytes = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, expression, ' ');
        while (it.next()) |segment| : (count += 1) {
            if (count < 5) segments[count] = segment;
        }
        if (count != 5) return Diagnostic.fail(diag, "invalid cron expression - must be a valid macro or to have exactly 5 space separated segments", .{});
        return .{
            .minutes = try parseSegment(segments[0], 0, 59, diag),
            .hours = try parseSegment(segments[1], 0, 23, diag),
            .days = try parseSegment(segments[2], 1, 31, diag),
            .months = try parseSegment(segments[3], 1, 12, diag),
            .days_of_week = try parseSegment(segments[4], 0, 6, diag),
        };
    }

    /// Go's strconv.Atoi: no digit separators.
    fn atoi(source: Bytes, diag: ?*Diagnostic) error{InvalidExpression}!i64 {
        const shown = source[0..@min(source.len, 80)];
        if (std.mem.findScalar(u8, source, '_') != null) return Diagnostic.fail(diag, "strconv.Atoi: parsing \"{s}\": invalid syntax", .{shown});
        return std.fmt.parseInt(i64, source, 10) catch |err| Diagnostic.fail(diag, "strconv.Atoi: parsing \"{s}\": {s}", .{
            shown, if (err == error.Overflow) "value out of range" else "invalid syntax",
        });
    }

    fn split(source: Bytes, separator: u8) ?struct { Bytes, ?Bytes } {
        var it = std.mem.splitScalar(u8, source, separator);
        const first = it.next().?;
        const next = it.next();
        if (it.next() != null) return null;
        return .{ first, next };
    }

    fn parseSegment(segment: Bytes, min: i64, max: i64, diag: ?*Diagnostic) error{InvalidExpression}!u64 {
        var slots: u64 = 0;
        var list = std.mem.splitScalar(u8, segment, ',');
        while (list.next()) |part| {
            const step_parts = split(part, '/') orelse return Diagnostic.fail(diag, "invalid segment step format - must be in the format */n or 1-30/n", .{});
            var step: i64 = 1;
            if (step_parts[1]) |raw| {
                step = try atoi(raw, diag);
                if (step < 1 or step > max) return Diagnostic.fail(diag, "invalid segment step boundary - the step must be between 1 and the {d}", .{max});
            }
            var low = min;
            var high = max;
            if (!std.mem.eql(u8, step_parts[0], "*")) {
                const range = split(step_parts[0], '-') orelse return Diagnostic.fail(diag, "invalid segment range format - the range must have 1 or 2 parts", .{});
                if (range[1]) |raw| {
                    low = try atoi(range[0], diag);
                    if (low < min or low > max) return Diagnostic.fail(diag, "invalid segment range minimum - must be between {d} and {d}", .{ min, max });
                    high = try atoi(raw, diag);
                    if (high < low or high > max) return Diagnostic.fail(diag, "invalid segment range maximum - must be between {d} and {d}", .{ low, max });
                } else {
                    if (step != 1) return Diagnostic.fail(diag, "invalid segment step - step > 1 could be used only with the wildcard or range format", .{});
                    low = try atoi(range[0], diag);
                    if (low < min or low > max) return Diagnostic.fail(diag, "invalid segment value - must be between the min and max of the segment", .{});
                    high = low;
                }
            }
            var i = low;
            while (i <= high) : (i += step) slots |= @as(u64, 1) << @intCast(i); // `high` is below 64.
        }
        return slots;
    }
};

/// What a job runs. `free` is called once, when the job is gone and its last run has ended.
pub const Task = struct {
    ctx: ?*anyopaque = null,
    run: *const fn (?*anyopaque) void,
    free: ?*const fn (?*anyopaque) void = null,
};

/// A registered job. Reference counted, so that a running or listed job survives its removal.
pub const Job = struct {
    gpa: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    id: Bytes,
    expression: Bytes,
    schedule: Schedule,
    task: Task,

    pub fn retain(self: *Job) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Job) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.task.free) |free| free(self.task.ctx);
        self.gpa.free(self.id);
        self.gpa.free(self.expression);
        self.gpa.destroy(self);
    }

    pub fn run(self: *const Job) void {
        self.task.run(self.task.ctx);
    }

    pub fn write(self: *const Job, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"id\":");
        try json.writeString(writer, self.id);
        try writer.writeAll(",\"expression\":");
        try json.writeString(writer, self.expression);
        try writer.writeByte('}');
    }
};

/// Where the ticker gets its time from, all in nanoseconds.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    /// Since the Unix epoch.
    real: *const fn (?*anyopaque, std.Io) i96 = systemReal,
    monotonic: *const fn (?*anyopaque, std.Io) i96 = systemMonotonic,
    sleep: *const fn (?*anyopaque, std.Io, i96) std.Io.Cancelable!void = systemSleep,

    fn systemReal(_: ?*anyopaque, io: std.Io) i96 {
        return std.Io.Timestamp.now(io, .real).toNanoseconds();
    }
    fn systemMonotonic(_: ?*anyopaque, io: std.Io) i96 {
        return std.Io.Timestamp.now(io, .awake).toNanoseconds();
    }
    fn systemSleep(_: ?*anyopaque, io: std.Io, nanoseconds: i96) std.Io.Cancelable!void {
        return io.sleep(.fromNanoseconds(nanoseconds), .awake);
    }
};

/// The time until the next multiple of `interval`, counted like Go's Time.Truncate from year 1.
pub fn alignedDelay(now: i96, interval: i64) i96 {
    const since_year_one = now + 62135596800 * @as(i96, second) + interval;
    return interval - @mod(since_year_one, interval);
}

/// Jobs and their ticker. It must not move after `start`.
pub const Cron = struct {
    gpa: Allocator,
    io: std.Io,
    clock: Clock = .{},
    /// Guards `jobs`, `interval` and `zone`.
    lock: std.Io.RwLock = .init,
    jobs: std.ArrayList(*Job) = .empty,
    interval: i64 = 60 * second,
    zone: Zone = .utc,
    zone_owner: ?std.heap.ArenaAllocator = null,
    /// Guards `ticker`.
    control: std.Io.Mutex = .init,
    ticker: ?std.Io.Future(std.Io.Cancelable!void) = null,
    ticking: std.atomic.Value(bool) = .init(false),
    running: std.Io.Group = .init,

    pub fn init(gpa: Allocator, io: std.Io) Cron {
        return .{ .gpa = gpa, .io = io };
    }

    /// Stops the ticker and waits for the running jobs.
    pub fn deinit(self: *Cron) void {
        self.stop();
        self.wait();
        self.removeAll();
        self.jobs.deinit(self.gpa);
        if (self.zone_owner) |owner| owner.deinit();
    }

    /// Waits for the jobs that are running. Only for a stopped cron.
    pub fn wait(self: *Cron) void {
        self.running.await(self.io) catch {};
    }

    /// Changes the tick interval (usually at least a minute) and restarts a ticking cron.
    pub fn setInterval(self: *Cron, nanoseconds: i64) !void {
        std.debug.assert(nanoseconds > 0);
        self.lock.lockUncancelable(self.io);
        self.interval = nanoseconds;
        self.lock.unlock(self.io);
        if (self.hasStarted()) try self.start();
    }

    pub fn setZone(self: *Cron, zone: Zone) void {
        self.replaceZone(zone, null);
    }

    /// Takes ownership of the zone's backing storage, if any.
    pub fn replaceZone(self: *Cron, zone: Zone, owner: ?std.heap.ArenaAllocator) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.zone_owner) |previous| previous.deinit();
        self.zone_owner = owner;
        self.zone = zone;
    }

    fn find(self: *Cron, id: Bytes) ?usize {
        for (self.jobs.items, 0..) |job, i| if (std.mem.eql(u8, job.id, id)) return i;
        return null;
    }

    /// Registers a job, replacing the one with the same id. `task.free` is also called when this fails.
    pub fn add(self: *Cron, id: Bytes, expression: Bytes, task: Task, diag: ?*Diagnostic) !void {
        const job = self.create(id, expression, task, diag) catch |err| {
            if (task.free) |free| free(task.ctx);
            return err;
        };
        var old: ?*Job = null;
        {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            self.jobs.ensureUnusedCapacity(self.gpa, 1) catch |err| {
                job.release();
                return err;
            };
            if (self.find(id)) |i| old = self.jobs.orderedRemove(i);
            self.jobs.appendAssumeCapacity(job);
        }
        if (old) |previous| previous.release();
    }

    fn create(self: *Cron, id: Bytes, expression: Bytes, task: Task, diag: ?*Diagnostic) !*Job {
        const expanded = Schedule.expand(expression);
        const schedule = Schedule.parseExpanded(expanded, diag) catch |err| {
            if (diag) |d| {
                var copy = d.*;
                _ = Diagnostic.fail(d, "failed to add new cron job: {s}", .{copy.message()}) catch {};
            }
            return err;
        };
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        const owned_id = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(owned_id);
        job.* = .{ .gpa = self.gpa, .id = owned_id, .expression = try self.gpa.dupe(u8, expanded), .schedule = schedule, .task = task };
        return job;
    }

    pub fn remove(self: *Cron, id: Bytes) void {
        self.lock.lockUncancelable(self.io);
        const old = if (self.find(id)) |i| self.jobs.orderedRemove(i) else null;
        self.lock.unlock(self.io);
        if (old) |job| job.release();
    }

    pub fn removeAll(self: *Cron) void {
        self.lock.lockUncancelable(self.io);
        var old = self.jobs;
        self.jobs = .empty;
        self.lock.unlock(self.io);
        for (old.items) |job| job.release();
        old.deinit(self.gpa);
    }

    pub fn total(self: *Cron) usize {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.jobs.items.len;
    }

    /// The registered jobs in the order they were added. The caller releases each of them.
    pub fn list(self: *Cron, arena: Allocator) ![]*Job {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        const result = try arena.dupe(*Job, self.jobs.items);
        for (result) |job| job.retain();
        return result;
    }

    pub fn stop(self: *Cron) void {
        self.control.lockUncancelable(self.io);
        defer self.control.unlock(self.io);
        self.stopLocked();
    }

    fn stopLocked(self: *Cron) void {
        if (self.ticker) |*ticker| ticker.cancel(self.io) catch {};
        self.ticker = null;
        self.ticking.store(false, .release);
    }

    /// Starts, or restarts, the ticker. The first run is at the next multiple of the interval.
    pub fn start(self: *Cron) std.Io.ConcurrentError!void {
        self.control.lockUncancelable(self.io);
        defer self.control.unlock(self.io);
        self.stopLocked();
        self.ticker = try self.io.concurrent(tick, .{self});
    }

    /// As in Go, true only once the first aligned time has passed.
    pub fn hasStarted(self: *Cron) bool {
        return self.ticking.load(.acquire);
    }

    fn currentInterval(self: *Cron) i64 {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        return self.interval;
    }

    fn tick(self: *Cron) std.Io.Cancelable!void {
        const clock = self.clock;
        try clock.sleep(clock.ctx, self.io, alignedDelay(clock.real(clock.ctx, self.io), self.currentInterval()));
        const interval = self.currentInterval();
        self.ticking.store(true, .release);
        var deadline = clock.monotonic(clock.ctx, self.io);
        while (true) {
            // Seconds of a clock reading fit in 64 bits.
            self.runDue(@intCast(@divFloor(clock.real(clock.ctx, self.io), second)));
            deadline += interval;
            const now = clock.monotonic(clock.ctx, self.io);
            // Ticks that were missed are dropped.
            if (deadline <= now) deadline += (@divFloor(now - deadline, interval) + 1) * interval;
            try clock.sleep(clock.ctx, self.io, deadline - now);
        }
    }

    fn runJob(job: *Job) void {
        defer job.release();
        job.run();
    }

    /// Starts, concurrently, every job that is due at `seconds` since the Unix epoch.
    pub fn runDue(self: *Cron, seconds: i64) void {
        self.lock.lockSharedUncancelable(self.io);
        defer self.lock.unlockShared(self.io);
        const moment: Moment = .init(seconds + self.zone.offset(seconds));
        for (self.jobs.items) |job| {
            if (!job.schedule.isDue(moment)) continue;
            job.retain();
            self.running.concurrent(self.io, runJob, .{job}) catch self.running.async(self.io, runJob, .{job});
        }
    }
};

const testing = std.testing;

/// Go's JSON of a schedule, which its tests compare: the keys are sorted as text.
fn writeSet(writer: *std.Io.Writer, name: Bytes, set: u64) !void {
    try writer.print("\"{s}\":{{", .{name});
    var keys: [64][2]u8 = undefined;
    var sorted: [64]Bytes = undefined;
    var n: usize = 0;
    for (0..64) |i| {
        if (set >> @intCast(i) & 1 == 0) continue;
        sorted[n] = try std.fmt.bufPrint(&keys[n], "{d}", .{i});
        n += 1;
    }
    std.mem.sort(Bytes, sorted[0..n], {}, struct {
        fn less(_: void, a: Bytes, b: Bytes) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (sorted[0..n], 0..) |key, i| try writer.print("{s}\"{s}\":{{}}", .{ if (i == 0) "" else ",", key });
    try writer.writeByte('}');
}

fn expectSchedule(schedule: Schedule, expected: Bytes) !void {
    var buf: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const names = [_]Bytes{ "minutes", "hours", "days", "months", "daysOfWeek" };
    const sets = [_]u64{ schedule.minutes, schedule.hours, schedule.days, schedule.months, schedule.days_of_week };
    for (names, sets, 0..) |name, set, i| {
        try writer.writeByte(if (i == 0) '{' else ',');
        try writeSet(&writer, name, set);
    }
    try writer.writeByte('}');
    try testing.expectEqualStrings(expected, writer.buffered());
}

// The expected JSON of Go's cases is built from the values, written out as short lists.
fn mask(comptime items: []const [3]u8) u64 {
    var set: u64 = 0;
    for (items) |item| {
        var i: u32 = item[0];
        while (i <= item[1]) : (i += item[2]) set |= @as(u64, 1) << @intCast(i);
    }
    return set;
}

test "NewMoment" {
    // 2023-05-09 15:20
    const m: Moment = .init(1683645600);
    try testing.expectEqual(Moment{ .minute = 20, .hour = 15, .day = 9, .month = 5, .day_of_week = 2 }, m);
}

const every_minute = "\"minutes\":{\"0\":{},\"1\":{},\"10\":{},\"11\":{},\"12\":{},\"13\":{},\"14\":{},\"15\":{},\"16\":{},\"17\":{},\"18\":{},\"19\":{},\"2\":{},\"20\":{},\"21\":{},\"22\":{},\"23\":{},\"24\":{},\"25\":{},\"26\":{},\"27\":{},\"28\":{},\"29\":{},\"3\":{},\"30\":{},\"31\":{},\"32\":{},\"33\":{},\"34\":{},\"35\":{},\"36\":{},\"37\":{},\"38\":{},\"39\":{},\"4\":{},\"40\":{},\"41\":{},\"42\":{},\"43\":{},\"44\":{},\"45\":{},\"46\":{},\"47\":{},\"48\":{},\"49\":{},\"5\":{},\"50\":{},\"51\":{},\"52\":{},\"53\":{},\"54\":{},\"55\":{},\"56\":{},\"57\":{},\"58\":{},\"59\":{},\"6\":{},\"7\":{},\"8\":{},\"9\":{}}";
const every_hour = "\"hours\":{\"0\":{},\"1\":{},\"10\":{},\"11\":{},\"12\":{},\"13\":{},\"14\":{},\"15\":{},\"16\":{},\"17\":{},\"18\":{},\"19\":{},\"2\":{},\"20\":{},\"21\":{},\"22\":{},\"23\":{},\"3\":{},\"4\":{},\"5\":{},\"6\":{},\"7\":{},\"8\":{},\"9\":{}}";
const every_day = "\"days\":{\"1\":{},\"10\":{},\"11\":{},\"12\":{},\"13\":{},\"14\":{},\"15\":{},\"16\":{},\"17\":{},\"18\":{},\"19\":{},\"2\":{},\"20\":{},\"21\":{},\"22\":{},\"23\":{},\"24\":{},\"25\":{},\"26\":{},\"27\":{},\"28\":{},\"29\":{},\"3\":{},\"30\":{},\"31\":{},\"4\":{},\"5\":{},\"6\":{},\"7\":{},\"8\":{},\"9\":{}}";
const every_month = "\"months\":{\"1\":{},\"10\":{},\"11\":{},\"12\":{},\"2\":{},\"3\":{},\"4\":{},\"5\":{},\"6\":{},\"7\":{},\"8\":{},\"9\":{}}";
const every_weekday = "\"daysOfWeek\":{\"0\":{},\"1\":{},\"2\":{},\"3\":{},\"4\":{},\"5\":{},\"6\":{}}";

test "NewSchedule" {
    const invalid = [_]Bytes{
        "invalid",    "* * * *",    "* * * * * *", "2/3 * * * *", "-1 * * * *", "60 * * * *",
        "* -1 * * *", "* 24 * * *", "* * 0 * *",   "* * 32 * *",  "* * * 0 *",  "* * * 13 *",
        "* * * * -1", "* * * * 7",
    };
    for (invalid) |expression| try testing.expectError(error.InvalidExpression, Schedule.parse(expression, null));

    const all = "{" ++ every_minute ++ "," ++ every_hour ++ "," ++ every_day ++ "," ++ every_month ++ "," ++ every_weekday ++ "}";
    try expectSchedule(try .parse("* * * * *", null), all);
    try expectSchedule(try .parse("*/2 */3 */5 */4 */2", null), "{\"minutes\":{\"0\":{},\"10\":{},\"12\":{},\"14\":{},\"16\":{},\"18\":{},\"2\":{},\"20\":{},\"22\":{},\"24\":{},\"26\":{},\"28\":{},\"30\":{},\"32\":{},\"34\":{},\"36\":{},\"38\":{},\"4\":{},\"40\":{},\"42\":{},\"44\":{},\"46\":{},\"48\":{},\"50\":{},\"52\":{},\"54\":{},\"56\":{},\"58\":{},\"6\":{},\"8\":{}},\"hours\":{\"0\":{},\"12\":{},\"15\":{},\"18\":{},\"21\":{},\"3\":{},\"6\":{},\"9\":{}},\"days\":{\"1\":{},\"11\":{},\"16\":{},\"21\":{},\"26\":{},\"31\":{},\"6\":{}},\"months\":{\"1\":{},\"5\":{},\"9\":{}},\"daysOfWeek\":{\"0\":{},\"2\":{},\"4\":{},\"6\":{}}}");

    // The other cases give the value sets: minutes, hours, days, months, days of week; null is every value.
    const minutes = mask(&.{.{ 0, 59, 1 }});
    const hours = mask(&.{.{ 0, 23, 1 }});
    const days = mask(&.{.{ 1, 31, 1 }});
    const months = mask(&.{.{ 1, 12, 1 }});
    const weekdays = mask(&.{.{ 0, 6, 1 }});
    const zero = mask(&.{.{ 0, 0, 1 }});
    const first = mask(&.{.{ 1, 1, 1 }});
    const cases = [_]struct { Bytes, Schedule }{
        .{ "0 * * * *", .{ .minutes = zero, .hours = hours, .days = days, .months = months, .days_of_week = weekdays } },
        .{ "59 * * * *", .{ .minutes = mask(&.{.{ 59, 59, 1 }}), .hours = hours, .days = days, .months = months, .days_of_week = weekdays } },
        .{ "1,2,5,7,40-50/2 * * * *", .{ .minutes = mask(&.{ .{ 1, 2, 1 }, .{ 5, 7, 2 }, .{ 40, 50, 2 } }), .hours = hours, .days = days, .months = months, .days_of_week = weekdays } },
        .{ "* 0 * * *", .{ .minutes = minutes, .hours = zero, .days = days, .months = months, .days_of_week = weekdays } },
        .{ "* 23 * * *", .{ .minutes = minutes, .hours = mask(&.{.{ 23, 23, 1 }}), .days = days, .months = months, .days_of_week = weekdays } },
        .{ "* 3,4,8-16/3,7 * * *", .{ .minutes = minutes, .hours = mask(&.{ .{ 3, 4, 1 }, .{ 8, 14, 3 }, .{ 7, 7, 1 } }), .days = days, .months = months, .days_of_week = weekdays } },
        .{ "* * 1 * *", .{ .minutes = minutes, .hours = hours, .days = first, .months = months, .days_of_week = weekdays } },
        .{ "* * 31 * *", .{ .minutes = minutes, .hours = hours, .days = mask(&.{.{ 31, 31, 1 }}), .months = months, .days_of_week = weekdays } },
        .{ "* * 5,6,20-30/3,1 * *", .{ .minutes = minutes, .hours = hours, .days = mask(&.{ .{ 5, 6, 1 }, .{ 20, 29, 3 }, .{ 1, 1, 1 } }), .months = months, .days_of_week = weekdays } },
        .{ "* * * 1 *", .{ .minutes = minutes, .hours = hours, .days = days, .months = first, .days_of_week = weekdays } },
        .{ "* * * 12 *", .{ .minutes = minutes, .hours = hours, .days = days, .months = mask(&.{.{ 12, 12, 1 }}), .days_of_week = weekdays } },
        .{ "* * * 1,4,5-10/2 *", .{ .minutes = minutes, .hours = hours, .days = days, .months = mask(&.{ .{ 1, 4, 3 }, .{ 5, 9, 2 } }), .days_of_week = weekdays } },
        .{ "* * * * 0", .{ .minutes = minutes, .hours = hours, .days = days, .months = months, .days_of_week = zero } },
        .{ "* * * * 6", .{ .minutes = minutes, .hours = hours, .days = days, .months = months, .days_of_week = mask(&.{.{ 6, 6, 1 }}) } },
        .{ "* * * * 1,2-5/2", .{ .minutes = minutes, .hours = hours, .days = days, .months = months, .days_of_week = mask(&.{ .{ 1, 2, 1 }, .{ 4, 4, 1 } }) } },
        .{ "@yearly", .{ .minutes = zero, .hours = zero, .days = first, .months = first, .days_of_week = weekdays } },
        .{ "@annually", .{ .minutes = zero, .hours = zero, .days = first, .months = first, .days_of_week = weekdays } },
        .{ "@monthly", .{ .minutes = zero, .hours = zero, .days = first, .months = months, .days_of_week = weekdays } },
        .{ "@weekly", .{ .minutes = zero, .hours = zero, .days = days, .months = months, .days_of_week = zero } },
        .{ "@daily", .{ .minutes = zero, .hours = zero, .days = days, .months = months, .days_of_week = weekdays } },
        .{ "@midnight", .{ .minutes = zero, .hours = zero, .days = days, .months = months, .days_of_week = weekdays } },
        .{ "@hourly", .{ .minutes = zero, .hours = hours, .days = days, .months = months, .days_of_week = weekdays } },
    };
    for (cases) |case| try testing.expectEqual(case[1], try Schedule.parse(case[0], null));
}

test "Schedule.IsDue" {
    const one: Moment = .{ .minute = 1, .hour = 1, .day = 1, .month = 1, .day_of_week = 1 };
    const cases = [_]struct { Bytes, Moment, bool }{
        .{ "* * * * *", .{}, false },
        .{ "* * * * *", one, true },
        .{ "5 * * * *", one, false },
        .{ "5 * * * *", .{ .minute = 5, .hour = 1, .day = 1, .month = 1, .day_of_week = 1 }, true },
        .{ "* 2-6 * * 2,3", .{ .minute = 1, .hour = 2, .day = 1, .month = 1, .day_of_week = 1 }, false },
        .{ "* 2-6 * * 2,3", .{ .minute = 1, .hour = 2, .day = 1, .month = 1, .day_of_week = 3 }, true },
        .{ "* * 1,2,5,15-18 * *", .{ .minute = 1, .hour = 1, .day = 6, .month = 1, .day_of_week = 1 }, false },
        .{ "* * 1,2,5,15-18/2 * *", .{ .minute = 1, .hour = 1, .day = 2, .month = 1, .day_of_week = 1 }, true },
        .{ "* * 1,2,5,15-18/2 * *", .{ .minute = 1, .hour = 1, .day = 18, .month = 1, .day_of_week = 1 }, false },
        .{ "* * 1,2,5,15-18/2 * *", .{ .minute = 1, .hour = 1, .day = 17, .month = 1, .day_of_week = 1 }, true },
    };
    for (cases) |case| try testing.expectEqual(case[2], (try Schedule.parse(case[0], null)).isDue(case[1]));
}

test "parse messages" {
    const cases = [_][2]Bytes{
        .{ "x * * * *", "strconv.Atoi: parsing \"x\": invalid syntax" },
        .{ "1_0 * * * *", "strconv.Atoi: parsing \"1_0\": invalid syntax" },
        .{ "1//2 * * * *", "invalid segment step format - must be in the format */n or 1-30/n" },
        .{ "1-2-3 * * * *", "invalid segment range format - the range must have 1 or 2 parts" },
        .{ "5-2 * * * *", "invalid segment range maximum - must be between 5 and 59" },
        .{ "*/60 * * * *", "invalid segment step boundary - the step must be between 1 and the 59" },
    };
    for (cases) |case| {
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidExpression, Schedule.parse(case[0], &diag));
        try testing.expectEqualStrings(case[1], diag.message());
    }
}

const Count = struct {
    value: std.atomic.Value(usize) = .init(0),
    freed: std.atomic.Value(usize) = .init(0),
    fn run(ctx: ?*anyopaque) void {
        _ = @as(*Count, @ptrCast(@alignCast(ctx.?))).value.fetchAdd(1, .monotonic);
    }
    fn free(ctx: ?*anyopaque) void {
        _ = @as(*Count, @ptrCast(@alignCast(ctx.?))).freed.fetchAdd(1, .monotonic);
    }
    fn task(self: *Count) Task {
        return .{ .ctx = self, .run = run, .free = free };
    }
};

fn nothing(_: ?*anyopaque) void {}
const idle: Task = .{ .run = nothing };

test "New, SetInterval, SetTimezone" {
    var c: Cron = .init(testing.allocator, testing.io);
    defer c.deinit();
    try testing.expectEqual(60 * second, c.interval);
    try testing.expectEqual(Zone.utc, c.zone);
    try testing.expectEqual(0, c.total());
    try testing.expectEqual(null, c.ticker);
    try c.setInterval(120 * second);
    try testing.expectEqual(120 * second, c.interval);
    c.setZone(.{ .fixed = 9 * 3600 });
    try testing.expectEqual(9 * 3600, c.zone.offset(0));
}

test "Add, Remove, RemoveAll, Total" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var count: Count = .{};
    var c: Cron = .init(testing.allocator, testing.io);
    defer c.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidExpression, c.add("test1", "invalid", count.task(), &diag));
    try testing.expectEqualStrings("failed to add new cron job: invalid cron expression - must be a valid macro or to have exactly 5 space separated segments", diag.message());
    try testing.expectEqual(1, count.freed.load(.monotonic));
    try c.add("test2", "* * * * *", count.task(), null);
    try c.add("test3", "* * * * *", idle, null);
    try c.add("test4", "* * * * *", idle, null);
    try c.add("test2", "1 2 3 4 5", idle, null);
    try testing.expectEqual(2, count.freed.load(.monotonic));
    try c.add("test5", "1 2 3 4 5", idle, null);
    c.remove("test4");
    c.remove("missing");

    const jobs = try c.list(arena.allocator());
    defer for (jobs) |job| job.release();
    try testing.expectEqual(3, jobs.len);
    for (jobs, [_]Bytes{ "test3", "test2", "test5" }) |job, id| try testing.expectEqualStrings(id, job.id);
    const fixed: Schedule = .{ .minutes = 1 << 1, .hours = 1 << 2, .days = 1 << 3, .months = 1 << 4, .days_of_week = 1 << 5 };
    try testing.expectEqual(fixed, jobs[1].schedule);
    try testing.expectEqual(fixed, jobs[2].schedule);
    try testing.expectEqual(try Schedule.parse("* * * * *", null), jobs[0].schedule);

    c.removeAll();
    try testing.expectEqual(0, c.total());
    // A listed job outlives its removal.
    try testing.expectEqualStrings("test3", jobs[0].id);
}

test "Jobs and Job" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var a: Count = .{};
    var b: Count = .{};
    var c: Cron = .init(testing.allocator, testing.io);
    defer c.deinit();
    try c.add("a", "1 * * * *", a.task(), null);
    try c.add("b", "2 * * * *", idle, null);
    try c.add("b", "3 * * * *", b.task(), null);
    try testing.expectEqual(2, c.total());
    const jobs = try c.list(arena.allocator());
    defer for (jobs) |job| job.release();
    for (jobs) |job| job.run();
    try testing.expectEqual(1, a.value.load(.monotonic));
    try testing.expectEqual(1, b.value.load(.monotonic));
    try testing.expectEqualStrings("3 * * * *", jobs[1].expression);

    try c.add("test_id", "1 2 3 4 5", idle, null);
    const all = try c.list(arena.allocator());
    defer for (all) |job| job.release();
    var buf: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try all[2].write(&writer);
    try testing.expectEqualStrings("{\"id\":\"test_id\",\"expression\":\"1 2 3 4 5\"}", writer.buffered());
}

test "runDue follows the zone" {
    var count: Count = .{};
    var c: Cron = .init(testing.allocator, testing.io);
    defer c.deinit();
    try c.add("a", "20 15 9 5 2", count.task(), null);
    c.runDue(1683645600 - 9 * 3600);
    c.setZone(.{ .fixed = 9 * 3600 });
    c.runDue(1683645600);
    c.runDue(1683645600 - 9 * 3600);
    c.wait();
    try testing.expectEqual(1, count.value.load(.monotonic));
}

test "aligned delay" {
    try testing.expectEqual(60 * second, alignedDelay(0, 60 * second));
    try testing.expectEqual(1, alignedDelay(60 * second - 1, 60 * second));
    try testing.expectEqual(250_000_000, alignedDelay(0, 250_000_000));
    // Go counts from year 1, which is not where the Unix epoch starts for an interval of 7 minutes.
    try testing.expectEqual(360 * second, alignedDelay(0, 7 * 60 * second));
}

/// A clock that only moves when the test says so.
const Fake = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    now: i96 = 0,
    wake_at: ?i96 = null,

    fn get(ctx: ?*anyopaque, io: std.Io) i96 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.now;
    }

    fn sleep(ctx: ?*anyopaque, io: std.Io, nanoseconds: i96) std.Io.Cancelable!void {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const end = self.now + nanoseconds;
        self.wake_at = end;
        defer self.wake_at = null;
        self.changed.broadcast(io);
        while (self.now < end) try self.changed.wait(io, &self.mutex);
    }

    /// Returns once the ticker sleeps beyond the new time, so every due job has been started.
    fn advance(self: *Fake, io: std.Io, nanoseconds: i96) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const end = self.now + nanoseconds;
        while (true) {
            while (self.wake_at == null or self.wake_at.? <= self.now) self.changed.waitUncancelable(io, &self.mutex);
            if (self.wake_at.? > end) break;
            self.now = self.wake_at.?;
            self.changed.broadcast(io);
        }
        self.now = end;
    }
};

test "Start and Stop" {
    var fake: Fake = .{};
    var a: Count = .{};
    var b: Count = .{};
    var c: Cron = .init(testing.allocator, testing.io);
    defer c.deinit();
    c.clock = .{ .ctx = &fake, .real = Fake.get, .monotonic = Fake.get, .sleep = Fake.sleep };
    try c.setInterval(250_000_000);
    try c.add("test1", "* * * * *", a.task(), null);
    try c.add("test2", "* * * * *", b.task(), null);

    try c.start();
    try c.start();
    try testing.expect(!c.hasStarted());
    fake.advance(testing.io, 500_000_000);
    try testing.expect(c.hasStarted());
    c.stop();
    c.stop();
    try testing.expect(!c.hasStarted());
    c.wait();
    try testing.expectEqual(2, a.value.load(.monotonic));
    try testing.expectEqual(2, b.value.load(.monotonic));

    try c.start();
    fake.advance(testing.io, 1_000_000_000);
    c.stop();
    c.wait();
    try testing.expectEqual(6, a.value.load(.monotonic));
    try testing.expectEqual(6, b.value.load(.monotonic));
}

fn ownedTask(gpa: Allocator) !Task {
    const Owned = struct {
        gpa: Allocator,

        fn free(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?)); // The pointer made below.
            self.gpa.destroy(self);
        }
    };
    const owned = try gpa.create(Owned);
    owned.* = .{ .gpa = gpa };
    return .{ .ctx = owned, .run = nothing, .free = Owned.free };
}

fn useCron(gpa: Allocator) !void {
    var cron: Cron = .init(gpa, testing.io);
    defer cron.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try cron.add("a", "* * * * *", try ownedTask(gpa), null);
    try cron.add("a", "@daily", try ownedTask(gpa), null);
    try cron.add("b", "*/5 * * * *", try ownedTask(gpa), null);
    cron.add("c", "broken", try ownedTask(gpa), null) catch |err| switch (err) {
        error.InvalidExpression => {},
        else => return err,
    };
    for (try cron.list(arena.allocator())) |job| job.release();
    cron.remove("a");
}

test "survives every failed allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, useCron, .{});
}
