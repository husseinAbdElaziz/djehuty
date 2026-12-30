//! All tools we have completion data for, one file per tool.
//! Order matters, here and in the files: the most used one goes first.
//! Types are in src/specs.zig.

const Cmd = @import("../specs.zig").Cmd;

const aws = @import("aws.zig");
const brew = @import("brew.zig");
const bun = @import("bun.zig");
const cargo = @import("cargo.zig");
const claude = @import("claude.zig");
const djehuty = @import("djehuty.zig");
const docker = @import("docker.zig");
const gh = @import("gh.zig");
const git = @import("git.zig");
const glab = @import("glab.zig");
const go = @import("go.zig");
const kubectl = @import("kubectl.zig");
const macos = @import("macos.zig");
const ng = @import("ng.zig");
const node = @import("node.zig");
const python = @import("python.zig");
const terraform = @import("terraform.zig");
const unix = @import("unix.zig");
const vault = @import("vault.zig");
const zig = @import("zig.zig");

pub const commands: []const Cmd = &.{
    git.cmd,
    docker.docker,
    docker.compose,
    kubectl.cmd,
    node.npm,
    node.pnpm,
    node.yarn,
    bun.bun,
    bun.bunx,
    node.npx,
    ng.cmd,
    brew.cmd,
    cargo.cmd,
    zig.cmd,
    gh.cmd,
    glab.cmd,
    go.cmd,
    unix.make,
    unix.ssh,
    unix.curl,
    unix.tar,
    unix.grep,
    terraform.cmd,
    vault.cmd,
    aws.cmd,
    python.python3,
    python.python,
    python.pip,
    python.pip3,
    node.node,
    macos.launchctl,
    macos.defaults,
    macos.open,
    claude.cmd,
    djehuty.cmd,
};
