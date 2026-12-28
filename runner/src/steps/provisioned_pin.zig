//! The pre-provisioned default images the runner pulls instead of provisioning (provisioned.zig),
//! pinned by digest. Written by `.github/scripts/provisioned-pin.sh --update` after the
//! "provisioned image" workflow published them, never by hand. An empty digest pins none: the
//! runner provisions with apt, as it did before there was an image.

pub const root: Pin = .{
    .fingerprint = "be1ef2c22bb0",
    .digest = "sha256:fbb77526b6f836a895c1e4498e7195b8adeb60ec7675747d1d43e2df00b497fc",
};
pub const runner: Pin = .{
    .fingerprint = "579ae53fedab",
    .digest = "sha256:40eda523e769a582b395014317f7b8cdca1171f303699ecc5f488eb694dfbb0a",
};

/// One variant's image: the fingerprint the image was built for (provisioned.zig, `fingerprint`;
/// the tag, with `-root` or `-runner`), and the digest of its multi-arch index.
pub const Pin = struct {
    fingerprint: []const u8,
    digest: []const u8,
};
