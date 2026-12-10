const std = @import("std");
const privops = @import("privops.zig");
const blockops = @import("blockops.zig");
const format = @import("../helpers/format.zig");

// UI-agnostic operation pipeline shared by the GTK app and the TUI.
// submit() runs the privileged work on a worker thread, then hands the Op to
// the frontend's Post hook, which must call finish() on its own UI thread.

pub const Outcome = struct {
    ok: bool,
    cancelled: bool,
    message: []const u8,
};

pub const Reporter = struct {
    setBusy: *const fn (ud: ?*anyopaque, busy: bool) void,
    report: *const fn (ud: ?*anyopaque, outcome: Outcome) void,
    ud: ?*anyopaque,
};

pub const Post = struct {
    func: *const fn (ud: ?*anyopaque, op: *Op) void,
    ud: ?*anyopaque = null,
};

const UnitRef = struct { unit: []const u8, where: []const u8 };

pub const Request = union(enum) {
    create: struct {
        device_name: []const u8,
        uuid: []const u8,
        fs_type: []const u8,
        description: []const u8,
        mount_point: []const u8,
        options: []const u8,
    },
    edit: struct {
        old_unit: []const u8,
        fs_type: []const u8,
        description: []const u8,
        mount_point: []const u8,
        options: []const u8,
    },
    remove: struct { unit: []const u8 },
    start: UnitRef,
    unmount: UnitRef,
    format: struct {
        path: []const u8,
        name: []const u8,
        fs_type: []const u8,
        label: []const u8,
        erase: bool,
        whole_disk: bool,
    },
    create_table: struct {
        path: []const u8,
        name: []const u8,
        table_type: []const u8,
    },
    create_partition: struct {
        disk_path: []const u8,
        disk_name: []const u8,
        offset: u64,
        size: u64,
        part_name: []const u8,
        fs_type: []const u8,
        label: []const u8,
    },
    delete_partition: struct { path: []const u8, name: []const u8 },
    resize: struct { path: []const u8, name: []const u8, size: u64 },
};

const Result = struct {
    ok: bool,
    cancelled: bool,
    detail: []const u8,
};

pub const Op = struct {
    reporter: Reporter,
    req: Request,
    post: Post,
    result: ?Result = null,
};

pub fn submit(reporter: Reporter, req: Request, post: Post) void {
    const op = std.heap.page_allocator.create(Op) catch {
        freeRequest(req);
        return;
    };
    op.* = .{ .reporter = reporter, .req = req, .post = post };

    reporter.setBusy(reporter.ud, true);
    _ = std.Thread.spawn(.{}, runOp, .{op}) catch {
        std.heap.page_allocator.destroy(op);
        freeRequest(req);
        reporter.setBusy(reporter.ud, false);
    };
}

fn runOp(op: *Op) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const res: Result = switch (op.req) {
        .create => |c| fromPrivops(privops.createMountUnit(alloc, c.description, c.uuid, c.mount_point, c.fs_type, c.options) catch null),
        .edit => |e| fromPrivops(privops.editMountUnit(alloc, e.old_unit, e.description, e.mount_point, e.fs_type, e.options) catch null),
        .remove => |r| fromPrivops(privops.deleteMountUnit(alloc, r.unit) catch null),
        .start => |s| fromPrivops(privops.startMountUnit(alloc, s.unit) catch null),
        .unmount => |u| fromPrivops(privops.stopMountUnit(alloc, u.unit) catch null),
        .format => |f| fromBlock(blockops.format(alloc, f.path, f.fs_type, f.label, f.erase, f.whole_disk)),
        .create_table => |t| fromBlock(blockops.createPartitionTable(alloc, t.path, t.table_type)),
        .create_partition => |p| fromBlock(blockops.createPartition(alloc, p.disk_path, p.offset, p.size, p.part_name, p.fs_type, p.label)),
        .delete_partition => |d| fromBlock(blockops.deletePartition(alloc, d.path)),
        .resize => |r| fromBlock(blockops.resizePartition(alloc, r.path, r.size)),
    };

    // finish() runs on the UI thread after this arena is gone, so the detail
    // string must outlive it; finish() frees it.
    op.result = .{
        .ok = res.ok,
        .cancelled = res.cancelled,
        .detail = std.heap.page_allocator.dupe(u8, res.detail) catch "",
    };
    op.post.func(op.post.ud, op);
}

fn fromPrivops(res: ?privops.OpResult) Result {
    const r = res orelse return .{ .ok = false, .cancelled = false, .detail = "failed to start operation" };
    return .{
        .ok = r.ok,
        .cancelled = r.cancelled,
        .detail = firstLine(r.err),
    };
}

fn fromBlock(res: blockops.Result) Result {
    if (res.reply) |r| r.unref();
    return .{
        .ok = res.ok,
        .cancelled = authCancelled(res.message),
        .detail = res.message,
    };
}

pub fn finish(op: *Op) void {
    const res = op.result.?;
    const outcome: Outcome = if (res.cancelled)
        .{ .ok = false, .cancelled = true, .message = "Authentication cancelled" }
    else if (!res.ok)
        .{ .ok = false, .cancelled = false, .message = zFmt("{s} failed: {s}", .{ verb(op.req), res.detail }) }
    else
        .{ .ok = true, .cancelled = false, .message = successText(op.req) };

    op.reporter.setBusy(op.reporter.ud, false);
    op.reporter.report(op.reporter.ud, outcome);

    freeOwned(res.detail);
    freeRequest(op.req);
    std.heap.page_allocator.destroy(op);
}

fn verb(req: Request) []const u8 {
    return switch (req) {
        .create, .start => "Mount",
        .edit => "Edit",
        .remove => "Remove",
        .unmount => "Unmount",
        .format => "Format",
        .create_table => "Create partition table",
        .create_partition => "Create partition",
        .delete_partition => "Delete partition",
        .resize => "Resize",
    };
}

fn successText(req: Request) []const u8 {
    return switch (req) {
        .create => |c| zFmt("Mounted {s} at {s}", .{ c.device_name, c.mount_point }),
        .edit => |e| zFmt("Saved {s}", .{e.mount_point}),
        .remove => |r| zFmt("Removed the mount setup for {s}", .{r.unit}),
        .start => |s| zFmt("Mounted at {s}", .{s.where}),
        .unmount => |u| zFmt("Unmounted {s}", .{u.where}),
        .format => |f| zFmt("Formatted {s} as {s}", .{ f.name, f.fs_type }),
        .create_table => |t| zFmt("Created a {s} table on {s}", .{ tableWord(t.table_type), t.name }),
        .create_partition => |p| zFmt("Created a partition on {s} as {s}", .{ p.disk_name, p.fs_type }),
        .delete_partition => |d| zFmt("Deleted partition {s}", .{d.name}),
        .resize => |r| blk: {
            var buf: [16]u8 = undefined;
            break :blk zFmt("Resized {s} to {s}", .{ r.name, format.humanSize(&buf, r.size) });
        },
    };
}

fn freeRequest(req: Request) void {
    switch (req) {
        .create => |c| {
            freeOwned(c.device_name);
            freeOwned(c.uuid);
            freeOwned(c.fs_type);
            freeOwned(c.description);
            freeOwned(c.mount_point);
            freeOwned(c.options);
        },
        .edit => |e| {
            freeOwned(e.old_unit);
            freeOwned(e.fs_type);
            freeOwned(e.description);
            freeOwned(e.mount_point);
            freeOwned(e.options);
        },
        .remove => |r| freeOwned(r.unit),
        .start, .unmount => |s| {
            freeOwned(s.unit);
            freeOwned(s.where);
        },
        .format => |f| {
            freeOwned(f.path);
            freeOwned(f.name);
            freeOwned(f.fs_type);
            freeOwned(f.label);
        },
        .create_table => |t| {
            freeOwned(t.path);
            freeOwned(t.name);
        },
        .create_partition => |p| {
            freeOwned(p.disk_path);
            freeOwned(p.disk_name);
            freeOwned(p.part_name);
            freeOwned(p.fs_type);
            freeOwned(p.label);
        },
        .delete_partition => |d| {
            freeOwned(d.path);
            freeOwned(d.name);
        },
        .resize => |r| {
            freeOwned(r.path);
            freeOwned(r.name);
        },
    }
}

pub fn freeOwned(s: []const u8) void {
    if (s.len == 0) return;
    std.heap.page_allocator.free(s);
}

fn zFmt(comptime fmt_str: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(std.heap.page_allocator, fmt_str, args) catch "";
}

pub fn firstLine(s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '\n')) |i| return s[0..i];
    return s;
}

pub fn authCancelled(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "Not authorized") != null or
        std.mem.indexOf(u8, message, "Authentication was canceled") != null or
        std.mem.indexOf(u8, message, "Authentication was cancelled") != null;
}

pub fn tableWord(table_type: []const u8) []const u8 {
    if (std.mem.eql(u8, table_type, "gpt")) return "GPT";
    if (std.mem.eql(u8, table_type, "dos")) return "MBR";
    return table_type;
}

var cached_filesystems: ?[]const []const u8 = null;

pub fn filesystems() []const []const u8 {
    if (cached_filesystems) |fs| return fs;
    const list = blockops.supportedFilesystems(std.heap.page_allocator);
    cached_filesystems = list;
    return list;
}

test "firstLine keeps only the first line of multi-line stderr" {
    try std.testing.expectEqualStrings("boom", firstLine("boom\nat line 2\n"));
    try std.testing.expectEqualStrings("boom", firstLine("boom"));
}

test "authCancelled reads a dismissed polkit dialog as a cancellation" {
    try std.testing.expect(authCancelled("Not authorized to perform operation"));
    try std.testing.expect(authCancelled("Authentication was cancelled"));
    try std.testing.expect(!authCancelled("Device is mounted"));
    try std.testing.expect(!authCancelled(""));
}

test "tableWord spells out the two table types and passes others through" {
    try std.testing.expectEqualStrings("GPT", tableWord("gpt"));
    try std.testing.expectEqualStrings("MBR", tableWord("dos"));
    try std.testing.expectEqualStrings("pmbr", tableWord("pmbr"));
}
