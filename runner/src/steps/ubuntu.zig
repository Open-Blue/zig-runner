//! The Ubuntu releases a job without `container:` can run in, and which one it gets: the one its
//! label names, as on GitHub, where `ubuntu-latest` is 26.04 and `ubuntu-24.04` stays what it says.
//! set_up.zig installs each release's packages and tools; provisioned.zig pulls it with them in.

const std = @import("std");

pub const Release = enum {
    noble,
    resolute,

    /// Pinned by its multi-arch index digest, which a moved tag cannot change: one pin serves
    /// amd64 and arm64/v8. The pins are moved by hand, and CI checks on every pull request that
    /// each is still an index for both (.github/scripts/lint/ubuntu-pin.sh), which prints the tags'
    /// digests too.
    pub fn image(r: Release) []const u8 {
        return switch (r) {
            .noble => "ubuntu:24.04" ++
                "@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09",
            .resolute => "ubuntu:26.04" ++
                "@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd",
        };
    }

    /// `24.04`.
    pub fn version(r: Release) []const u8 {
        return r.name()["ubuntu:".len..];
    }

    /// `ubuntu:24.04`, which a workflow's `container:` or the config's image may give.
    pub fn name(r: Release) []const u8 {
        const pinned = r.image();
        return pinned[0..std.mem.indexOfScalar(u8, pinned, '@').?];
    }

    /// The release an image is the pinned one of: any other tag or digest is the user's image.
    pub fn of(img: []const u8) ?Release {
        for (std.enums.values(Release)) |r| if (std.mem.eql(u8, img, r.image())) return r;
        return null;
    }

    /// What a label of GitHub's names, without regard to case, as GitHub matches labels. What is
    /// after a `:` is act_runner's (`ubuntu-latest:docker://node:20`), and not read here.
    fn ofLabel(label: []const u8) ?Release {
        const l = std.mem.trim(u8, label[0 .. std.mem.indexOfScalar(u8, label, ':') orelse label.len], " ");
        const names = [_]struct { []const u8, Release }{
            .{ "ubuntu-latest", .resolute },
            .{ "ubuntu-26.04", .resolute },
            .{ "ubuntu-26.04-arm", .resolute },
            .{ "ubuntu-24.04", .noble },
            .{ "ubuntu-24.04-arm", .noble },
        };
        for (names) |n| if (std.ascii.eqlIgnoreCase(l, n[0])) return n[1];
        return null;
    }
};

/// A job whose labels name no release.
pub const default: Release = .noble;

/// The pinned image for a release's bare name, any other image as given (a custom tag or digest is
/// the user's choice, used as is and not provisioned).
pub fn resolve(image: []const u8) []const u8 {
    for (std.enums.values(Release)) |r| if (std.mem.eql(u8, image, r.name())) return r.image();
    return image;
}

/// The releases a runner's own labels (`RUNNER_LABELS`) name. A runner of one release gives it to
/// every job; only one of several has to know what a job asked for.
pub const Offered = struct {
    set: std.EnumSet(Release) = .empty,

    pub const Buf = [std.enums.values(Release).len]Release;

    pub fn of(labels: []const u8) Offered {
        var o: Offered = .{};
        var it = std.mem.tokenizeScalar(u8, labels, ',');
        while (it.next()) |l| if (Release.ofLabel(l)) |r| o.set.insert(r);
        return o;
    }

    /// The release every job of this runner gets, or null when it depends on the job.
    pub fn only(o: Offered) ?Release {
        if (o.set.count() > 1) return null;
        var it = o.set.iterator();
        return it.next() orelse default;
    }

    /// The releases to have ready before a job comes.
    pub fn each(o: Offered, buf: *Buf) []const Release {
        if (o.only()) |r| {
            buf[0] = r;
            return buf[0..1];
        }
        var n: usize = 0;
        var it = o.set.iterator();
        while (it.next()) |r| : (n += 1) buf[n] = r;
        return buf[0..n];
    }
};

/// The release that a job's `runs-on` names, or the default.
pub fn asked(runs_on: []const []const u8) Release {
    for (runs_on) |l| if (Release.ofLabel(l)) |r| return r;
    return default;
}

test "each release is pinned by digest, and its bare name resolves to the pin" {
    for (std.enums.values(Release)) |r| {
        // A truncated or upper-case paste fails here, before CI's ubuntu-pin.sh asks Docker Hub.
        const digest = r.image()[r.name().len..];
        try std.testing.expect(std.mem.startsWith(u8, digest, "@sha256:"));
        try std.testing.expectEqual(@as(usize, 64 + "@sha256:".len), digest.len);
        for (digest["@sha256:".len..]) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
        try std.testing.expectEqualStrings(r.image(), resolve(r.name()));
        try std.testing.expectEqualStrings(r.image(), resolve(r.image()));
        try std.testing.expectEqual(r, Release.of(r.image()).?);
    }
    // Another tag, or another digest of the same tag, is the user's image, as given.
    for ([_][]const u8{ "ubuntu:22.04", "ubuntu:latest", "ubuntu", "ubuntu:24.04@sha256:0000000000000000000000000000000000000000000000000000000000000000" }) |other| {
        try std.testing.expectEqualStrings(other, resolve(other));
        try std.testing.expectEqual(null, Release.of(other));
    }
}

test "a runner's labels say which releases it offers, and a job's which it gets" {
    var buf: Offered.Buf = undefined;
    for ([_]struct { []const u8, ?Release, usize }{
        .{ "self-hosted,linux,zig", default, 1 },
        .{ "", default, 1 },
        .{ "self-hosted, Ubuntu-Latest", .resolute, 1 },
        .{ "ubuntu-26.04,ubuntu-latest", .resolute, 1 },
        .{ "ubuntu-24.04,ubuntu-24.04-arm", .noble, 1 },
        .{ "ubuntu-latest:docker://node:20", .resolute, 1 },
        .{ "ubuntu-latest,ubuntu-24.04", null, 2 },
        // No release of theirs is made here: such a job gets the default.
        .{ "ubuntu-22.04,ubuntu-slim", default, 1 },
    }) |case| {
        const offered: Offered = .of(case[0]);
        try std.testing.expectEqual(case[1], offered.only());
        try std.testing.expectEqual(case[2], offered.each(&buf).len);
    }
    try std.testing.expectEqual(Release.resolute, asked(&.{ "self-hosted", "ubuntu-latest" }));
    try std.testing.expectEqual(Release.noble, asked(&.{"UBUNTU-24.04"}));
    try std.testing.expectEqual(default, asked(&.{ "self-hosted", "gpu" }));
    try std.testing.expectEqual(default, asked(&.{}));
}
