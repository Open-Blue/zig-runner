//! What happened to the job's containers, for `GET /events` (`docker events`, and `docker compose
//! up`, which learns from it that a container started or ended).
//!
//! The last `max_events` are kept, as Docker keeps them: a client asks for those since a moment
//! that has passed, then for what comes. Nothing waits for a slow client, which misses what is
//! gone before it reads it. An event is a container's: images, networks and volumes tell none.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Label = @import("images.zig").Label;

/// The most events kept, Docker's own number.
const max_events = 256;

/// The most bytes they take, whatever labels the job's containers have: the oldest go first.
const max_bytes = 4 << 20;

pub const Event = struct {
    /// Its place among all there were, from 1.
    seq: u64,
    /// Nanoseconds since the epoch.
    ns: i128,
    /// Docker's word: `start`, `die`, `health_status: healthy`.
    action: []const u8,
    /// The container's ID.
    id: [64]u8,
    /// The container's labels, then `image`, `name` and what the action has of its own
    /// (`exitCode`). One given twice is its last.
    attributes: []const Label,

    fn free(e: Event, gpa: Allocator) void {
        gpa.free(e.action);
        for (e.attributes) |l| {
            gpa.free(l.name);
            gpa.free(l.value);
        }
        gpa.free(e.attributes);
    }

    fn size(e: Event) usize {
        var n = e.action.len + @sizeOf(Event);
        for (e.attributes) |l| n += l.name.len + l.value.len + @sizeOf(Label);
        return n;
    }

    fn dupe(e: Event, a: Allocator) !Event {
        var out = e;
        out.action = try a.dupe(u8, e.action);
        errdefer a.free(out.action);
        const attrs = try a.alloc(Label, e.attributes.len);
        var n: usize = 0;
        errdefer {
            for (attrs[0..n]) |l| {
                a.free(l.name);
                a.free(l.value);
            }
            a.free(attrs);
        }
        for (e.attributes, attrs) |l, *o| {
            const name = try a.dupe(u8, l.name);
            errdefer a.free(name);
            o.* = .{ .name = name, .value = try a.dupe(u8, l.value) };
            n += 1;
        }
        out.attributes = attrs;
        return out;
    }

    fn attribute(e: Event, name: []const u8) ?[]const u8 {
        var i = e.attributes.len;
        while (i > 0) {
            i -= 1;
            if (eql(e.attributes[i].name, name)) return e.attributes[i].value;
        }
        return null;
    }

    /// One line of the answer, as Docker's daemon writes it.
    pub fn write(e: Event, a: Allocator, w: *std.Io.Writer) !void {
        var attrs: std.json.ArrayHashMap([]const u8) = .{};
        for (e.attributes) |l| try attrs.map.put(a, l.name, l.value);
        try std.json.Stringify.value(.{
            .Type = "container",
            .Action = e.action,
            .Actor = .{ .ID = &e.id, .Attributes = attrs },
            .scope = "local",
            .time = std.math.lossyCast(i64, @divFloor(e.ns, std.time.ns_per_s)),
            .timeNano = std.math.lossyCast(i64, e.ns),
        }, .{}, w);
        try w.writeByte('\n');
    }
};

/// The events kept, oldest first. Under its table's lock.
pub const Log = struct {
    list: std.ArrayList(Event) = .empty,
    bytes: usize = 0,
    /// The newest event's `seq`; 0 before any.
    last: u64 = 0,

    pub fn deinit(l: *Log, gpa: Allocator) void {
        for (l.list.items) |e| e.free(gpa);
        l.list.deinit(gpa);
    }

    /// `e` (copied, its `seq` given here), the newest.
    pub fn add(l: *Log, gpa: Allocator, e: Event) !void {
        var kept = try e.dupe(gpa);
        errdefer kept.free(gpa);
        kept.seq = l.last + 1;
        try l.list.ensureUnusedCapacity(gpa, 1);
        l.list.appendAssumeCapacity(kept);
        l.last += 1;
        l.bytes += kept.size();
        while (l.list.items.len > max_events or (l.bytes > max_bytes and l.list.items.len > 1)) {
            const old = l.list.orderedRemove(0);
            l.bytes -= old.size();
            old.free(gpa);
        }
    }

    /// Those after `seq`, copied into `a`.
    pub fn after(l: *const Log, a: Allocator, seq: u64) ![]const Event {
        const all = l.list.items;
        var i = all.len;
        while (i > 0 and all[i - 1].seq > seq) i -= 1;
        const out = try a.alloc(Event, all.len - i);
        for (all[i..], out) |e, *o| o.* = try e.dupe(a);
        return out;
    }
};

/// `docker events -f`: each key's values are one or another, and every key given must hold.
/// Another key is refused by name.
pub const Filters = struct {
    type: []const []const u8 = &.{},
    event: []const []const u8 = &.{},
    container: []const []const u8 = &.{},
    image: []const []const u8 = &.{},
    label: []const []const u8 = &.{},
    scope: []const []const u8 = &.{},

    pub const keys: []const []const u8 = std.meta.fieldNames(Filters);

    pub fn has(f: Filters, e: Event) bool {
        return oneOf(f.type, "container") and
            (f.event.len == 0 or for (f.event) |want| {
                // `health_status` is every `health_status: healthy`, and any other word itself.
                if (eql(want, e.action) or (std.mem.startsWith(u8, e.action, want) and e.action[want.len] == ':')) break true;
            } else false) and
            (f.container.len == 0 or for (f.container) |want| {
                if (std.mem.startsWith(u8, &e.id, want) or eql(want, e.attribute("name") orelse "")) break true;
            } else false) and
            (f.image.len == 0 or for (f.image) |want| {
                const image = e.attribute("image") orelse "";
                if (eql(want, image) or (std.mem.startsWith(u8, image, want) and image[want.len] == ':')) break true;
            } else false) and
            // Every label asked for, as Docker's.
            (for (f.label) |want| {
                const eq = std.mem.indexOfScalar(u8, want, '=');
                const have = e.attribute(want[0 .. eq orelse want.len]) orelse break false;
                if (eq) |at| if (!eql(want[at + 1 ..], have)) break false;
            } else true) and
            oneOf(f.scope, "local");
    }

    fn oneOf(wants: []const []const u8, have: []const u8) bool {
        if (wants.len == 0) return true;
        return for (wants) |w| {
            if (eql(w, have)) break true;
        } else false;
    }
};

/// A moment as the CLI sends it (`since=1798466851.958913061`), in nanoseconds since the epoch;
/// null when it is none.
pub fn momentOf(text: []const u8) ?i128 {
    const dot = std.mem.indexOfScalar(u8, text, '.');
    const secs = std.fmt.parseInt(i64, text[0 .. dot orelse text.len], 10) catch return null;
    const whole = @as(i128, secs) * std.time.ns_per_s;
    const frac = text[(dot orelse return whole) + 1 ..];
    if (frac.len == 0 or frac.len > 9) return null;
    var ns: i128 = std.fmt.parseInt(u32, frac, 10) catch return null;
    for (frac.len..9) |_| ns *= 10;
    return whole + ns;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

fn testEvent(action: []const u8, attributes: []const Label) Event {
    return .{ .seq = 0, .ns = 1_798_466_851_958_913_061, .action = action, .id = @splat('a'), .attributes = attributes };
}

test "docker api events: the last ones are kept, by number and by size, and read from a place on" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: Log = .{};
    defer l.deinit(testing.allocator);
    for (0..max_events + 3) |_| try l.add(testing.allocator, testEvent("start", &.{.{ .name = "name", .value = "db" }}));
    try testing.expectEqual(@as(usize, max_events), l.list.items.len);
    try testing.expectEqual(@as(u64, 4), l.list.items[0].seq);
    try testing.expectEqual(@as(usize, 2), (try l.after(a, l.last - 2)).len);
    try testing.expectEqual(@as(usize, 0), (try l.after(a, l.last)).len);
    // One as large as they may all be is there alone; the next small one takes its place.
    const big = try a.alloc(u8, max_bytes);
    @memset(big, 'x');
    try l.add(testing.allocator, testEvent("create", &.{.{ .name = "l", .value = big }}));
    try testing.expectEqual(@as(usize, 1), l.list.items.len);
    try l.add(testing.allocator, testEvent("start", &.{}));
    try testing.expectEqual(@as(usize, 1), l.list.items.len);
    try testing.expectEqualStrings("start", l.list.items[0].action);
    try testing.expect(l.bytes < 1024);
}

test "docker api events: Docker's line, the filters, and the moments a client names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = testEvent("health_status: healthy", &.{
        .{ .name = "com.docker.compose.project", .value = "app" }, .{ .name = "name", .value = "a label's" },
        .{ .name = "image", .value = "redis:7" },                  .{ .name = "name", .value = "app-db-1" },
    });
    var out: std.Io.Writer.Allocating = .init(a);
    try e.write(a, &out.writer);
    try testing.expectEqualStrings("{\"Type\":\"container\",\"Action\":\"health_status: healthy\",\"Actor\":{\"ID\":\"" ++ &@as([64]u8, @splat('a')) ++
        "\",\"Attributes\":{\"com.docker.compose.project\":\"app\",\"name\":\"app-db-1\",\"image\":\"redis:7\"}}," ++
        "\"scope\":\"local\",\"time\":1798466851,\"timeNano\":1798466851958913061}\n", out.written());

    const yes = [_]Filters{
        .{},
        .{ .type = &.{ "network", "container" }, .label = &.{ "com.docker.compose.project=app", "com.docker.compose.project" }, .scope = &.{"local"} },
        .{ .event = &.{"health_status"} },
        .{ .event = &.{ "die", "health_status: healthy" } },
        .{ .container = &.{"app-db-1"} },
        .{ .container = &.{"aaaa"} },
        .{ .image = &.{"redis"} },
        .{ .image = &.{"redis:7"} },
    };
    for (yes, 0..) |f, i| testing.expect(f.has(e)) catch |err| {
        std.debug.print("ERROR filters {d}\n", .{i});
        return err;
    };
    const no = [_]Filters{
        .{ .type = &.{"network"} },
        .{ .event = &.{"health"} },
        .{ .container = &.{"a label's"} },
        .{ .image = &.{"red"} },
        .{ .label = &.{ "com.docker.compose.project", "com.docker.compose.project=other" } },
        .{ .label = &.{"nothing"} },
        .{ .scope = &.{"swarm"} },
    };
    for (no, 0..) |f, i| testing.expect(!f.has(e)) catch |err| {
        std.debug.print("ERROR filters {d}\n", .{i});
        return err;
    };

    try testing.expectEqual(@as(?i128, 1_798_466_851_958_913_061), momentOf("1798466851.958913061"));
    try testing.expectEqual(@as(?i128, 1_500_000_000), momentOf("1.5"));
    try testing.expectEqual(@as(?i128, 0), momentOf("0"));
    for ([_][]const u8{ "", "x", "1.", "1.-5", "1.0000000001", "2026-12-28" }) |bad| try testing.expectEqual(@as(?i128, null), momentOf(bad));
}
