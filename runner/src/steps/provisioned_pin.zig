//! The pre-provisioned default images the runner pulls instead of provisioning (provisioned.zig),
//! pinned by digest. Written by `.github/scripts/provisioned-pin.sh --update` after the
//! "provisioned image" workflow published them, never by hand. An empty digest pins none: the
//! runner provisions with apt, as it did before there was an image.

pub const root: Pin = .{
    .fingerprint = "d930166612ed",
    .digest = "sha256:ebd039ad51a1ee166641a46fcbed2dc4e1c4e74261b6d05203b0884a4feb6c78",
};
pub const runner: Pin = .{
    .fingerprint = "0e9bedc08bdf",
    .digest = "sha256:618981b012692d5db49b5404567d629a21d4fd12d824de66f78cb98d9290ea3e",
};

/// One variant's image: the fingerprint the image was built for (provisioned.zig, `fingerprint`;
/// the tag, with `-root` or `-runner`), and the digest of its multi-arch index.
pub const Pin = struct {
    fingerprint: []const u8,
    digest: []const u8,
};
