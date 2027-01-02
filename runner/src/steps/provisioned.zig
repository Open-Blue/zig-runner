//! The default images with `set_up.provisionScript` already run, published to GHCR by the
//! "provisioned image" workflow and pinned by digest (provisioned_pin.zig): a pull instead of an
//! `apt-get install` that takes 22 to 45 s and needs Ubuntu's mirrors.
//!
//! One image per Ubuntu release (`ubuntu.zig`) and way steps run: as root, or as the runner user,
//! which the script then adds. Each is tagged by its `fingerprint`, a hash of the script and of the
//! image it runs on, so a changed script, or a new Ubuntu digest, names an image that does not
//! exist yet. The pin carries the fingerprint it was published for, and `choose` gives the image
//! only when that is still the current one: a stale pin means provisioning with apt, never running
//! an image the current script did not make. A test fails the build in that state, so it is a pull
//! request's to fix (`provisioned-pin.sh update`), not a runner's to find.
//!
//! The native backend pulls it as any image (`Backend.fetchRootfs`), and falls back to
//! provisioning when the pull fails.

const std = @import("std");
const Sha256 = @import("../sha256.zig").Sha256;
const set_up = @import("set_up.zig");
const ubuntu = @import("ubuntu.zig");
const pin = @import("provisioned_pin.zig");
const ratelimit = @import("../github/ratelimit.zig");

pub const Pin = pin.Pin;
/// A variant with nothing pinned.
pub const none: Pin = .{ .fingerprint = "", .digest = "" };

/// The variants' pins, and the repository they are in (the tests' registry, in the tests).
pub const Pins = struct {
    of: std.EnumArray(Variant, Pin),
    /// The day their packages are of.
    made_s: i64,
    repository: []const u8 = repository,
};

/// What this build was released with.
pub const pinned: Pins = .{ .of = .init(pin.pins), .made_s = layout_day_s };

/// Where the images are, one tag per variant and fingerprint: `<fingerprint>-root`.
pub const repository = "ghcr.io/open-blue/zig-runner-base";

/// What the operator chose (`RUNNER_PROVISIONED_IMAGE`).
pub const Setting = enum {
    /// Provision with apt.
    off,
    /// The published image as it is.
    pinned,
    /// The published image, its packages kept up to date here.
    updated,
};

/// Named as its tag ends, and as the workflow and provisioned-pin.sh say it.
pub const Variant = enum {
    @"24.04-root",
    @"24.04-runner",
    @"26.04-root",
    @"26.04-runner",

    pub fn of(r: ubuntu.Release, as_runner: bool) Variant {
        return switch (r) {
            .noble => if (as_runner) .@"24.04-runner" else .@"24.04-root",
            .resolute => if (as_runner) .@"26.04-runner" else .@"26.04-root",
        };
    }

    pub fn release(v: Variant) ubuntu.Release {
        return switch (v) {
            .@"24.04-root", .@"24.04-runner" => .noble,
            .@"26.04-root", .@"26.04-runner" => .resolute,
        };
    }

    /// The script the image is made by: the one a locally provisioned base runs.
    pub fn script(v: Variant) []const u8 {
        return set_up.provisionScript(v.release(), v == .@"24.04-runner" or v == .@"26.04-runner");
    }
};

const fingerprint_len = 12;

/// How the workflow packs the image (provisioned-image.yml), and the day `provisioned-pin.sh refresh`
/// last asked for new packages. Both are here because a tag is never replaced.
const layout = "zstd, 2027-01-01";
const layout_day_s = dayS(layout["zstd, ".len..]);

/// `YYYY-MM-DD` in seconds since 1970.
fn dayS(comptime date: []const u8) i64 {
    const bad = "not a day: " ++ date;
    return std.time.s_per_day * ratelimit.daysFromCivil(
        std.fmt.parseInt(u16, date[0..4], 10) catch @compileError(bad),
        std.fmt.parseInt(u4, date[5..7], 10) catch @compileError(bad),
        std.fmt.parseInt(u5, date[8..10], 10) catch @compileError(bad),
    );
}

/// The script and the image it runs on, hashed: `sha256(image ++ "\n" ++ script ++ "\n" ++ layout)`,
/// 12 hex digits. Not the installed packages' fingerprint (`set_up.package_fingerprint_script`), which
/// follows the archive's day and so cannot be known before the image is built; the workflow logs
/// that one.
pub fn fingerprint(v: Variant) [fingerprint_len]u8 {
    var h: Sha256 = .init(.{});
    h.update(v.release().image());
    h.update("\n");
    h.update(v.script());
    h.update("\n" ++ layout);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest[0 .. fingerprint_len / 2].*, .lower);
}

/// What `pins` says of `v`.
pub const Choice = union(enum) {
    /// `<repository>:<fingerprint>-<variant>@<digest>`.
    image: []const u8,
    /// Nothing is pinned.
    unpinned,
    /// The pin is for another script or base image than this build's.
    stale,
};

pub fn choose(arena: std.mem.Allocator, pins: Pins, v: Variant) !Choice {
    const p = pins.of.get(v);
    if (p.digest.len == 0) return .unpinned;
    const now = fingerprint(v);
    if (!std.mem.eql(u8, p.fingerprint, &now)) return .stale;
    return .{ .image = try std.fmt.allocPrint(arena, "{s}:{s}-{s}@{s}", .{
        pins.repository, p.fingerprint, @tagName(v), p.digest,
    }) };
}

/// The image to pull for a job or the warm, or null to provision with apt. `enabled` is the
/// operator's setting (`RUNNER_PROVISIONED_IMAGE`).
pub fn reference(arena: std.mem.Allocator, enabled: bool, pins: Pins, v: Variant) !?[]const u8 {
    if (!enabled) return null;
    return switch (try choose(arena, pins, v)) {
        .image => |ref| ref,
        .unpinned, .stale => null,
    };
}

/// The default image's newest tree, as the store's record says: `<tree> <checked> <tried>`, the last
/// two in seconds since 1970 (`Backend.provisionFrom`).
pub const Kept = struct {
    tree: []const u8,
    /// When its packages were last known to be the archive's newest; 0 is not known.
    checked_s: i64 = 0,
    /// When an update last failed.
    tried_s: i64 = 0,

    /// The background looks for updates this often, when the pool has no job.
    pub const daily_s: i64 = std.time.s_per_day;
    /// A job updates an image not checked for this long itself, before its first step.
    pub const oldest_s: i64 = 14 * std.time.s_per_day;
    /// An update that failed is not tried again sooner: each try may wait for a mirror that is down.
    pub const retry_s: i64 = std.time.s_per_hour;

    pub fn parse(text: []const u8) ?Kept {
        var words = std.mem.tokenizeAny(u8, text, " \n");
        const tree = words.next() orelse return null;
        if (tree.len != 64) return null;
        for (tree) |c| if (!std.ascii.isHex(c)) return null;
        return .{
            .tree = tree,
            .checked_s = std.fmt.parseInt(i64, words.next() orelse return null, 10) catch return null,
            .tried_s = std.fmt.parseInt(i64, words.next() orelse return null, 10) catch return null,
        };
    }

    /// The seconds until an update is due, 0 when it is. A time ahead of the clock says nothing.
    pub fn dueIn(k: Kept, now_s: i64, max_age_s: i64) u64 {
        const checked = if (k.checked_s > now_s) 0 else k.checked_s;
        const tried = if (k.tried_s > now_s) 0 else k.tried_s;
        return std.math.lossyCast(u64, @max(checked +| max_age_s, tried +| retry_s) -| now_s);
    }

    /// For "Set up job".
    pub fn age(k: Kept, arena: std.mem.Allocator, now_s: i64) ![]const u8 {
        if (k.checked_s <= 0 or k.checked_s > now_s) return "on an unknown day";
        const hours = @divTrunc(now_s - k.checked_s, std.time.s_per_hour);
        if (hours < 48) return std.fmt.allocPrint(arena, "{d} h ago", .{hours});
        return std.fmt.allocPrint(arena, "{d} days ago", .{@divTrunc(hours, 24)});
    }
};

/// "Set up job" when the image was used.
pub fn usedNote(arena: std.mem.Allocator, ref: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "Provisioned image: {s} (no apt-get install)", .{ref});
}

/// "Set up job" when it could not be pulled.
pub fn fallbackNote(arena: std.mem.Allocator, ref: []const u8, why: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "Provisioned image: could not pull {s} ({s}); provisioning with apt-get instead",
        .{ ref, why },
    );
}

/// What `--provisioned-image=VARIANT` prints for the workflow, which builds the image from it:
/// the image to build on and the fingerprint to tag with.
pub fn describe(w: *std.Io.Writer, v: Variant) !void {
    try w.print("{s} {s}\n", .{ v.release().image(), fingerprint(v) });
}

test "the pins' day is the one their layout names" {
    try std.testing.expectEqual(1798761600, comptime dayS("2027-01-01"));
}

test "the fingerprint follows the script and the image, and names each variant apart" {
    const variants = std.enums.values(Variant);
    for (variants, 0..) |v, i| {
        for (fingerprint(v)) |c| try std.testing.expect(std.ascii.isHex(c));
        for (variants[0..i]) |before| try std.testing.expect(!std.mem.eql(u8, &fingerprint(v), &fingerprint(before)));
        // The tag's end says what is in it.
        try std.testing.expect(std.mem.startsWith(u8, @tagName(v), v.release().version()));
        try std.testing.expectEqual(v, Variant.of(v.release(), std.mem.endsWith(u8, @tagName(v), "-runner")));
    }
    const root = fingerprint(.@"24.04-root");
    var h: Sha256 = .init(.{});
    h.update(ubuntu.Release.noble.image());
    h.update("\n");
    h.update(set_up.provisionScript(.noble, false));
    h.update("\n" ++ layout);
    var d: [32]u8 = undefined;
    h.final(&d);
    const want = std.fmt.bytesToHex(d, .lower);
    try std.testing.expectEqualStrings(want[0..fingerprint_len], &root);
}

test "an image made here is due for an update by its age, later after a failed one, and at once when its record says nothing" {
    const day = Kept.daily_s;
    const now: i64 = 1000 * day;
    const tree: [64]u8 = @splat('a');
    for ([_]struct { checked: i64, tried: i64 = 0, max: i64 = day, want: u64 }{
        .{ .checked = now, .want = day },
        .{ .checked = now - day + 5, .want = 5 },
        .{ .checked = now - day, .want = 0 },
        .{ .checked = now - 13 * day, .max = Kept.oldest_s, .want = day },
        .{ .checked = now - 14 * day, .max = Kept.oldest_s, .want = 0 },
        .{ .checked = 0, .want = 0 },
        // A failed try a minute ago, and one long ago.
        .{ .checked = 0, .tried = now - 60, .want = Kept.retry_s - 60 },
        .{ .checked = 0, .tried = now - day, .want = 0 },
        // The clock was ahead when it was written.
        .{ .checked = now + day, .tried = now + day, .want = 0 },
    }) |c| {
        const k: Kept = .{ .tree = &tree, .checked_s = c.checked, .tried_s = c.tried };
        try std.testing.expectEqual(c.want, k.dueIn(now, c.max));
    }
    const read = Kept.parse(tree ++ " 12 34\n").?;
    try std.testing.expectEqualStrings(&tree, read.tree);
    try std.testing.expectEqual(@as(i64, 12), read.checked_s);
    try std.testing.expectEqual(@as(i64, 34), read.tried_s);
    // Cut short by a crash, or not a tree's name.
    for ([_][]const u8{ "", tree ++ "", tree ++ " 12", tree[0..63] ++ " 1 2", "../" ++ tree[3..] ++ " 1 2" }) |bad|
        try std.testing.expect(Kept.parse(bad) == null);
}

test "a pin is used only for the script and image it was published for" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const root_fp = fingerprint(.@"24.04-root");
    const current: Pins = .{ .made_s = 0, .of = .initDefault(none, .{
        .@"24.04-root" = .{ .fingerprint = &root_fp, .digest = digest },
    }) };
    // Current: pulled by tag and digest.
    const ref = (try reference(arena, true, current, .@"24.04-root")).?;
    try std.testing.expectEqualStrings(repository ++ ":" ++ root_fp ++ "-24.04-root@" ++ digest, ref);
    // The operator turned it off.
    try std.testing.expect((try reference(arena, false, current, .@"24.04-root")) == null);
    // Nothing pinned for the runner variant: apt.
    try std.testing.expect(try choose(arena, current, .@"24.04-runner") == .unpinned);
    try std.testing.expect((try reference(arena, true, current, .@"24.04-runner")) == null);
    // A pin made for another script (or another Ubuntu digest) is stale, whatever its digest.
    const stale: Pins = .{ .made_s = 0, .of = .initDefault(none, .{
        .@"24.04-root" = .{ .fingerprint = "000000000000", .digest = digest },
    }) };
    try std.testing.expect(try choose(arena, stale, .@"24.04-root") == .stale);
    try std.testing.expect((try reference(arena, true, stale, .@"24.04-root")) == null);
}

test "the pins this build carries are for its provision scripts (provisioned-pin.sh update after a change)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    for (std.enums.values(Variant)) |v| {
        // An empty digest pins none, which is allowed; a pin of a script that has changed is not.
        try std.testing.expect(try choose(a.allocator(), pinned, v) != .stale);
        const p = pinned.of.get(v);
        if (p.digest.len > 0) try std.testing.expect(std.mem.startsWith(u8, p.digest, "sha256:") and p.digest.len == 71);
    }
}
