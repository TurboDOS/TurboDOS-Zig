//! Umbrella module for the pure-Zig TurboDOS user library (`libtdos`).

pub const sys = @import("sys.zig");
pub const tdos = @import("tdos.zig");
pub const fs_cap = @import("fs_cap.zig");
pub const net = @import("net.zig");
pub const socket = @import("socket.zig");
pub const comm = @import("comm.zig");
pub const terminal = @import("terminal.zig");
pub const wait = @import("wait.zig");
pub const calls = @import("calls.zig");
pub const random = @import("random.zig");
pub const path = @import("path.zig");
pub const args = @import("args.zig");
pub const date = @import("date.zig");
pub const io = @import("io.zig");
pub const Folder = @import("folder.zig");
/// For host tests.
pub const Fake = if (@import("builtin").is_test) @import("fake.zig") else void;
pub const files = @import("files.zig");
pub const wildcard = @import("wildcard.zig");
pub const prompt = @import("prompt.zig");
pub const mbr = @import("mbr.zig");
pub const users = @import("users.zig");
pub const logon = @import("logon.zig");
pub const service = @import("service.zig");
