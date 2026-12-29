//! The names of a job's containers (`docker_containers.zig`;
//! docs/decisions/0041-one-network-per-job.md): one hosts file for all of them, bound at
//! `/etc/hosts` in each, so a container finds another by its name, its aliases and Compose's
//! service names, one started later too.
//!
//! Docker answers these names from a DNS server in each container's network. Here every container
//! has the job's one network, so a name is a line of a file: the job's address and the name. The
//! containers hold the file open by its bind mount, so it is changed **in place**, never replaced,
//! and a reader may be in the middle of it at any moment:
//!
//! - A name comes in as a whole line, appended by one write, or by turning an old line on again.
//! - It goes by its line's first byte, `#` instead of the address's first digit: a comment.
//! - An old line whose name is as long is written over, while it is a comment, so a job that runs
//!   thousands of containers keeps a file of the most names it had at once, not of all of them.
//!
//! What the job's own hosts file has (its `services:`, the host's lines) is below, one name a line.
//! A container named as one of those is found first, as on Docker, where a container's network
//! knows nothing of the job's services: the line of the job's is a comment while the name is held.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const Names = struct {
    gpa: Allocator,
    fd: linux.fd_t,
    size: u64 = 0,
    /// What every container's name stands for (`127.0.0.1`, or the job's own address).
    address: []const u8,
    lines: std.ArrayList(Line) = .empty,

    const Line = struct {
        /// Where the line starts in the file, and its first byte when it is not a comment.
        at: u64,
        first: u8,
        name: []const u8,
        /// How many containers have the name now; none is a comment.
        refs: u32 = 0,
    };

    /// The file made at `path`: `base` (the job's hosts file) with nothing held.
    pub fn open(gpa: Allocator, path: []const u8, base: []const u8, address: []const u8) !Names {
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        const rc = linux.open(z, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(rc) != .SUCCESS) return error.HostsFile;
        const fd = std.math.cast(linux.fd_t, rc) orelse return error.HostsFile;
        // Whatever the runner's umask: every user of a container reads it.
        _ = linux.fchmod(fd, 0o644);
        var n: Names = .{ .gpa = gpa, .fd = fd, .address = "" };
        errdefer n.close();
        n.address = try gpa.dupe(u8, address);
        try n.takeBase(base);
        return n;
    }

    pub fn close(n: *Names) void {
        _ = linux.close(n.fd);
        for (n.lines.items) |l| n.gpa.free(l.name);
        n.lines.deinit(n.gpa);
        n.gpa.free(n.address);
    }

    /// The job's own lines, before any container's. A line of the loopback's stays as it is
    /// (`localhost` is the container's, whatever is named so); any other gets a line per name, so
    /// one name can be covered without the rest.
    ///
    /// `::1` is not a container's `localhost`, whatever the host's file says: Docker's containers
    /// have no `::1`, so there a check such as `wget http://localhost:8080/` reaches a server that
    /// listens on IPv4 alone. busybox's `wget` tries only the first address it finds.
    fn takeBase(n: *Names, base: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(n.gpa);
        var it = std.mem.splitScalar(u8, base, '\n');
        while (it.next()) |raw| {
            const text = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
            var words = std.mem.tokenizeAny(u8, text, " \t\r");
            const address = words.next() orelse continue;
            if (std.mem.eql(u8, address, "::1")) {
                while (words.next()) |name| if (!std.ascii.eqlIgnoreCase(name, "localhost"))
                    try out.print(n.gpa, "::1\t{s}\n", .{name});
                continue;
            }
            if (std.mem.startsWith(u8, address, "127.")) {
                try out.print(n.gpa, "{s}\n", .{std.mem.trim(u8, text, " \t\r")});
                continue;
            }
            while (words.next()) |name| {
                const kept = try n.gpa.dupe(u8, name);
                errdefer n.gpa.free(kept);
                try n.lines.append(n.gpa, .{ .at = out.items.len, .first = address[0], .name = kept, .refs = base_line });
                try out.print(n.gpa, "{s}\t{s}\n", .{ address, name });
            }
        }
        if (!writeAt(n.fd, out.items, 0)) return error.HostsFile;
        n.size = out.items.len;
    }

    /// `Line.refs` of a line of the job's own.
    const base_line = std.math.maxInt(u32);

    /// One more container has `name`: it resolves, in every container, from here on.
    pub fn hold(n: *Names, name: []const u8) !void {
        std.debug.assert(valid(name));
        var spare: ?*Line = null;
        const line: *Line = for (n.lines.items) |*l| {
            if (l.refs == base_line) continue;
            if (std.ascii.eqlIgnoreCase(l.name, name)) {
                if (l.refs > 0) {
                    l.refs += 1;
                    return;
                }
                break l;
            }
            if (spare == null and l.refs == 0 and l.name.len == name.len) spare = l;
        } else if (spare) |l| reused: {
            const kept = try n.gpa.dupe(u8, name);
            // A comment meanwhile, so no reader takes half of either name.
            if (!writeAt(n.fd, kept, l.at + n.address.len + 1)) {
                n.gpa.free(kept);
                return error.HostsFile;
            }
            n.gpa.free(l.name);
            l.name = kept;
            break :reused l;
        } else return n.append(name);
        if (!writeAt(n.fd, &.{line.first}, line.at)) return error.HostsFile;
        line.refs = 1;
        n.cover(name, true);
    }

    fn append(n: *Names, name: []const u8) !void {
        const text = try std.fmt.allocPrint(n.gpa, "{s}\t{s}\n", .{ n.address, name });
        defer n.gpa.free(text);
        const kept = try n.gpa.dupe(u8, name);
        errdefer n.gpa.free(kept);
        try n.lines.ensureUnusedCapacity(n.gpa, 1);
        if (!writeAt(n.fd, text, n.size)) return error.HostsFile;
        n.lines.appendAssumeCapacity(.{ .at = n.size, .first = n.address[0], .name = kept, .refs = 1 });
        n.size += text.len;
        n.cover(name, true);
    }

    /// One container fewer has `name`; with the last, it resolves no more (or is the job's again).
    pub fn drop(n: *Names, name: []const u8) void {
        for (n.lines.items) |*l| {
            if (l.refs == base_line or l.refs == 0 or !std.ascii.eqlIgnoreCase(l.name, name)) continue;
            l.refs -= 1;
            if (l.refs > 0) return;
            n.cover(name, false);
            _ = writeAt(n.fd, "#", l.at);
            return;
        }
    }

    /// The job's own lines for `name` made comments, or lines again.
    fn cover(n: *Names, name: []const u8, covered: bool) void {
        for (n.lines.items) |l| {
            if (l.refs != base_line or !std.ascii.eqlIgnoreCase(l.name, name)) continue;
            _ = writeAt(n.fd, if (covered) "#" else &.{l.first}, l.at);
        }
    }
};

/// Whether a hosts file can hold `name`, and so whether an alias may be it: a DNS name's letters,
/// and `_`, which Docker's names have.
pub fn valid(name: []const u8) bool {
    if (name.len == 0 or name.len > 253) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

fn writeAt(fd: linux.fd_t, bytes: []const u8, at: u64) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const offset = std.math.cast(i64, at + done) orelse return false;
        const rc = linux.pwrite(fd, bytes[done..].ptr, bytes.len - done, offset);
        switch (linux.errno(rc)) {
            .SUCCESS => done += rc,
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

// --- tests ---

const testing = std.testing;

/// The addresses the file gives `name`, in its order, `,` after each: what a resolver would read.
fn lookup(a: Allocator, text: []const u8, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        // musl takes no space before the address.
        if (line.len > 0 and std.ascii.isWhitespace(line[0])) return error.TestUnexpectedResult;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const address = words.next() orelse continue;
        while (words.next()) |w| if (std.mem.eql(u8, w, name)) try out.print(a, "{s},", .{address});
    }
    return out.items;
}

test "a container's name resolves while one has it, in the file every container has open; the job's own line for it is covered meanwhile" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, "{s}/hosts", .{try tmp.dir.realPathFileAlloc(io, ".", a)});
    var n = try Names.open(testing.allocator, path, "127.0.0.1 localhost\n::1\tlocalhost ip6-localhost\n# a comment\n" ++
        "169.254.42.2\tpostgres pg # the job's\n", "10.0.0.7");
    defer n.close();
    // As a container sees it: opened before any name came.
    const f = try tmp.dir.openFile(io, "hosts", .{});
    defer f.close(io);
    const Reader = struct {
        fn now(al: Allocator, file: std.Io.File) ![]const u8 {
            const buf = try al.alloc(u8, 4096);
            const rc = linux.pread(file.handle, buf.ptr, buf.len, 0);
            if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
            return buf[0..rc];
        }
    };
    var text = try Reader.now(a, f);
    // 127.0.0.1 alone, as in a container of Docker's.
    try testing.expectEqualStrings("127.0.0.1,", try lookup(a, text, "localhost"));
    try testing.expectEqualStrings("::1,", try lookup(a, text, "ip6-localhost"));
    try testing.expectEqualStrings("169.254.42.2,", try lookup(a, text, "postgres"));
    try testing.expectEqualStrings("169.254.42.2,", try lookup(a, text, "pg"));

    // Two containers of one service, named as a service of the job's is.
    try n.hold("postgres");
    try n.hold("app-db-1");
    try n.hold("postgres");
    text = try Reader.now(a, f);
    try testing.expectEqualStrings("10.0.0.7,", try lookup(a, text, "postgres"));
    try testing.expectEqualStrings("10.0.0.7,", try lookup(a, text, "app-db-1"));
    try testing.expectEqualStrings("169.254.42.2,", try lookup(a, text, "pg"));
    n.drop("postgres");
    try testing.expectEqualStrings("10.0.0.7,", try lookup(a, try Reader.now(a, f), "postgres"));
    n.drop("postgres");
    n.drop("app-db-1");
    text = try Reader.now(a, f);
    try testing.expectEqualStrings("169.254.42.2,", try lookup(a, text, "postgres"));
    try testing.expectEqualStrings("", try lookup(a, text, "app-db-1"));

    // An old line is used again: the same name's, then one as long; the file does not grow.
    const before = text.len;
    try n.hold("app-db-1");
    n.drop("app-db-1");
    try n.hold("app-db-2");
    text = try Reader.now(a, f);
    try testing.expectEqual(before, text.len);
    try testing.expectEqualStrings("10.0.0.7,", try lookup(a, text, "app-db-2"));
    try testing.expectEqualStrings("", try lookup(a, text, "app-db-1"));
}

test "a name a hosts file cannot hold is no alias" {
    for ([_][]const u8{ "db", "app-db-1", "a_b.c", "X" }) |ok| try testing.expect(valid(ok));
    for ([_][]const u8{ "", "a b", "a\n1.2.3.4 github.com", "a#b", "\xc3\xa9", &@as([254]u8, @splat('x')) }) |bad| try testing.expect(!valid(bad));
}
