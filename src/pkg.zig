//! Package support: manifests, in-place edits, versions, and lockfiles (doc 92).
//!
//! Shared by both the CLI and the language server (`src/lsp/`).

pub const toml_lex = @import("pkg/toml_lex.zig");
pub const version = @import("pkg/version.zig");
pub const manifest = @import("pkg/manifest.zig");
pub const manifest_edit = @import("pkg/manifest_edit.zig");
pub const lockfile = @import("pkg/lockfile.zig");
pub const project = @import("pkg/project.zig");
pub const select = @import("pkg/select.zig");
pub const archive = @import("pkg/archive.zig");
pub const cache = @import("pkg/cache.zig");
pub const index = @import("pkg/index.zig");
pub const credentials = @import("pkg/credentials.zig");

test {
    _ = toml_lex;
    _ = version;
    _ = manifest;
    _ = manifest_edit;
    _ = lockfile;
    _ = project;
    _ = select;
    _ = archive;
    _ = cache;
    _ = index;
    _ = credentials;
    _ = @import("pkg/select_test.zig");
    _ = @import("pkg/archive_test.zig");
    _ = @import("pkg/cache_test.zig");
}
