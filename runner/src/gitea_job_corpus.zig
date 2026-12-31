//! What `.github/tools/giteajobcorpus.zig` compares with Gitea's workflow model, under one module root (a
//! file may belong to one module only, and `testing/job_oracle.zig` imports the runner's own files
//! by path).
pub const oracle = @import("testing/job_oracle.zig");
