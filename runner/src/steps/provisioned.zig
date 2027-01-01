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

pub const Pin = pin.Pin;
/// A variant with nothing pinned.
pub const none: Pin = .{ .fingerprint = "", .digest = "" };

/// The variants' pins, and the repository they are in (the tests' registry, in the tests).
pub const Pins = struct {
    of: std.EnumArray(Variant, Pin),
    repository: []const u8 = repository,
};

/// What this build was released with.
pub const pinned: Pins = .{ .of = .init(pin.pins) };

/// Where the images are, one tag per variant and fingerprint: `<fingerprint>-root`.
pub const repository = "ghcr.io/open-blue/zig-runner-base";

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

test "a pin is used only for the script and image it was published for" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const root_fp = fingerprint(.@"24.04-root");
    const current: Pins = .{ .of = .initDefault(none, .{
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
    const stale: Pins = .{ .of = .initDefault(none, .{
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
