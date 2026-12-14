const std = @import("std");
const Pori = @import("Pori");
const gtk = Pori.gtk;
const gio = Pori.gio;
const ui = @import("helpers/ui.zig");
const env = @import("helpers/env.zig");
const format = @import("helpers/format.zig");
const dialogs = @import("dialogs.zig");
const devices = @import("services/devices.zig");
const units = @import("services/units.zig");
const blockops = @import("services/blockops.zig");
const ops = @import("services/ops.zig");

pub const Outcome = ops.Outcome;
pub const Reporter = ops.Reporter;

// The op pipeline runs on worker threads; results are marshalled back to the
// GTK main thread through a GLib idle before finish() touches any widgets.
const IdleFinish = struct { op: *ops.Op };

fn postToGui(_: ?*anyopaque, op: *ops.Op) void {
    const holder = std.heap.page_allocator.create(IdleFinish) catch return;
    holder.* = .{ .op = op };
    ui.idle(IdleFinish, idleFinish, holder);
}

fn idleFinish(holder: *IdleFinish) void {
    ops.finish(holder.op);
    std.heap.page_allocator.destroy(holder);
}

fn submit(reporter: Reporter, req: ops.Request) void {
    ops.submit(reporter, req, .{ .func = &postToGui });
}

pub fn mount(parent: *gtk.Window, dev: *const devices.Device, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(MountFlow) catch return;
    // The page refreshes (and frees its arena) while dialogs are open, so the
    // flow needs its own copy of the device rather than a pointer into it.
    const owned = dupDevice(alloc, dev) catch {
        alloc.destroy(flow);
        return;
    };
    flow.* = .{ .parent = parent, .reporter = reporter, .dev = owned };

    if (std.ascii.eqlIgnoreCase(owned.fs_type, "ntfs")) {
        dialogs.showNtfsWarning(parent, &onNtfsAnswer, flow);
    } else {
        beginMount(flow);
    }
}

pub fn startMount(unit: *const units.MountUnit, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const unit_name = alloc.dupe(u8, unit.name) catch return;
    const where = alloc.dupe(u8, unit.where) catch {
        ops.freeOwned(unit_name);
        return;
    };
    submit(reporter, .{ .start = .{ .unit = unit_name, .where = where } });
}

pub fn unmount(parent: *gtk.Window, unit: *const units.MountUnit, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(UnmountFlow) catch return;
    flow.* = .{
        .reporter = reporter,
        .unit = alloc.dupe(u8, unit.name) catch unit.name,
        .where = alloc.dupe(u8, unit.where) catch unit.where,
    };

    const what = if (flow.where.len > 0) flow.where else flow.unit;
    dialogs.showConfirm(parent, .{
        .title = "Unmount drive",
        .body = ui.zFmt(
            "The drive at {s} will be safely disconnected.\n\n" ++
                "Your setup is kept, so you can mount it again at any time.",
            .{what},
        ),
        .confirm_label = "Unmount",
    }, &onUnmountAnswer, flow);
}

pub fn openFolder(parent: *gtk.Window, path: []const u8) void {
    const file = gio.File.newForPath(ui.z(path));
    defer file.unref();
    const launcher = gtk.FileLauncher.new(file);
    defer launcher.unref();
    launcher.launch(parent, null, null, null);
}

fn dupDevice(alloc: std.mem.Allocator, d: *const devices.Device) !devices.Device {
    var out = d.*;
    inline for (.{ "name", "path", "dev", "fs_type", "fs_version", "label", "uuid", "parent", "table_type" }) |field| {
        @field(out, field) = try alloc.dupe(u8, @field(d.*, field));
    }
    const mps = try alloc.alloc([]const u8, d.mount_points.len);
    for (d.mount_points, 0..) |mp, i| mps[i] = try alloc.dupe(u8, mp);
    out.mount_points = mps;
    return out;
}

fn freeDevice(d: devices.Device) void {
    inline for (.{ "name", "path", "dev", "fs_type", "fs_version", "label", "uuid", "parent", "table_type" }) |field| {
        ops.freeOwned(@field(d, field));
    }
    for (d.mount_points) |mp| ops.freeOwned(mp);
    if (d.mount_points.len > 0) std.heap.page_allocator.free(d.mount_points);
}

pub fn edit(parent: *gtk.Window, unit: *const units.MountUnit, reporter: Reporter) void {
    const flow = std.heap.page_allocator.create(EditFlow) catch return;
    const alloc = std.heap.page_allocator;
    flow.* = .{
        .reporter = reporter,
        .unit_name = alloc.dupe(u8, unit.name) catch unit.name,
        .fs_type = alloc.dupe(u8, unit.fs_type) catch unit.fs_type,
    };

    dialogs.showMountOptions(parent, .edit, null, .{
        .unit_name = unit.name,
        .where = unit.where,
        .description = unit.description,
        .fs_type = unit.fs_type,
        .current_options = unit.options,
    }, &onEditChosen, flow);
}

pub fn remove(parent: *gtk.Window, unit: *const units.MountUnit, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(RemoveFlow) catch return;
    flow.* = .{
        .reporter = reporter,
        .unit_name = alloc.dupe(u8, unit.name) catch unit.name,
    };

    const what = if (unit.where.len > 0) unit.where else unit.name;
    dialogs.showConfirm(parent, .{
        .title = "Remove mount setup",
        .body = ui.zFmt(
            "The saved setup for {s} will be deleted, and the drive unmounted if it is in use.\n\n" ++
                "The drive itself is not modified — its files stay exactly as they are, " ++
                "and you can set it up again at any time.",
            .{what},
        ),
        .confirm_label = "Remove",
        .danger = true,
    }, &onRemoveAnswer, flow);
}

const MountFlow = struct {
    parent: *gtk.Window,
    reporter: Reporter,
    dev: devices.Device,
};

const UnmountFlow = struct {
    reporter: Reporter,
    unit: []const u8,
    where: []const u8,
};

const EditFlow = struct {
    reporter: Reporter,
    unit_name: []const u8,
    fs_type: []const u8,
};

const RemoveFlow = struct {
    reporter: Reporter,
    unit_name: []const u8,
};

fn onNtfsAnswer(ud: ?*anyopaque, proceed: bool) void {
    const flow: *MountFlow = @ptrCast(@alignCast(ud.?));
    if (!proceed) {
        freeDevice(flow.dev);
        std.heap.page_allocator.destroy(flow);
        return;
    }
    beginMount(flow);
}

fn beginMount(flow: *MountFlow) void {
    const d = &flow.dev;
    const home = env.get("HOME") orelse "/root";

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const default_mp = std.fmt.allocPrint(arena.allocator(), "{s}/mnt/{s}", .{ home, d.name }) catch d.name;

    dialogs.showMountOptions(flow.parent, .create, .{
        .name = d.name,
        .fs_type = d.fs_type,
        .uuid = d.uuid,
        .default_mount_point = default_mp,
        .rotational = d.rotational,
    }, null, &onMountChosen, flow);
    arena.deinit();
}

fn onMountChosen(ud: ?*anyopaque, choice: ?dialogs.MountChoice) void {
    const flow: *MountFlow = @ptrCast(@alignCast(ud.?));
    const c = choice orelse {
        freeDevice(flow.dev);
        std.heap.page_allocator.destroy(flow);
        return;
    };

    const d = &flow.dev;
    const reporter = flow.reporter;
    const req = ops.Request{ .create = .{
        .device_name = d.name,
        .uuid = d.uuid,
        .fs_type = d.fs_type,
        .description = c.description,
        .mount_point = c.mount_point,
        .options = c.options,
    } };
    // The request takes ownership of these three strings; freeDevice skips
    // them once they are cleared and frees the rest of the copy.
    d.name = "";
    d.uuid = "";
    d.fs_type = "";
    freeDevice(flow.dev);
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

fn onEditChosen(ud: ?*anyopaque, choice: ?dialogs.MountChoice) void {
    const flow: *EditFlow = @ptrCast(@alignCast(ud.?));
    const c = choice orelse {
        ops.freeOwned(flow.unit_name);
        ops.freeOwned(flow.fs_type);
        std.heap.page_allocator.destroy(flow);
        return;
    };

    const reporter = flow.reporter;
    const req = ops.Request{ .edit = .{
        .old_unit = flow.unit_name,
        .fs_type = flow.fs_type,
        .description = c.description,
        .mount_point = c.mount_point,
        .options = c.options,
    } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

fn onRemoveAnswer(ud: ?*anyopaque, proceed: bool) void {
    const flow: *RemoveFlow = @ptrCast(@alignCast(ud.?));
    if (!proceed) {
        ops.freeOwned(flow.unit_name);
        std.heap.page_allocator.destroy(flow);
        return;
    }

    const reporter = flow.reporter;
    const req = ops.Request{ .remove = .{ .unit = flow.unit_name } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

fn onUnmountAnswer(ud: ?*anyopaque, proceed: bool) void {
    const flow: *UnmountFlow = @ptrCast(@alignCast(ud.?));
    if (!proceed) {
        ops.freeOwned(flow.unit);
        ops.freeOwned(flow.where);
        std.heap.page_allocator.destroy(flow);
        return;
    }

    const reporter = flow.reporter;
    const req = ops.Request{ .unmount = .{ .unit = flow.unit, .where = flow.where } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

pub const FormatTarget = struct {
    path: []const u8,
    name: []const u8,
    dev: []const u8,
    size_text: []const u8,
    contents: []const u8,
    whole_disk: bool,
    extra_warning: []const u8 = "",
    has_data: bool = true,
};

pub fn formatDevice(parent: *gtk.Window, target: FormatTarget, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(FormatFlow) catch return;
    flow.* = .{
        .reporter = reporter,
        .path = alloc.dupe(u8, target.path) catch target.path,
        .name = alloc.dupe(u8, target.name) catch target.name,
        .whole_disk = target.whole_disk,
    };

    dialogs.showFormat(parent, .{
        .name = target.name,
        .dev = target.dev,
        .size_text = target.size_text,
        .contents = target.contents,
        .whole_disk = target.whole_disk,
        .extra_warning = target.extra_warning,
        .has_data = target.has_data,
    }, ops.filesystems(), &onFormatChosen, flow);
}

pub const TableTarget = struct {
    path: []const u8,
    name: []const u8,
    title: []const u8,
    size_text: []const u8,
    contents: []const u8,
    partition_count: usize,
    empty: bool = false,
};

pub fn createPartitionTable(parent: *gtk.Window, target: TableTarget, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(TableFlow) catch return;
    flow.* = .{
        .reporter = reporter,
        .path = alloc.dupe(u8, target.path) catch target.path,
        .name = alloc.dupe(u8, target.name) catch target.name,
    };

    dialogs.showPartitionTable(parent, .{
        .disk_title = target.title,
        .disk_name = target.name,
        .size_text = target.size_text,
        .partition_count = target.partition_count,
        .contents = target.contents,
        .empty = target.empty,
    }, &onTableChosen, flow);
}

// Guided setup for an empty disk: create a partition table, then immediately
// offer to create the first partition, so a new user goes from "blank disk"
// to "ready to mount" without hunting for the next button.
pub fn setupDisk(parent: *gtk.Window, target: TableTarget, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(SetupFlow) catch return;
    flow.* = .{
        .parent = parent,
        .reporter = reporter,
        .disk_path = alloc.dupe(u8, target.path) catch target.path,
        .disk_name = alloc.dupe(u8, target.name) catch target.name,
    };

    dialogs.showPartitionTable(parent, .{
        .disk_title = target.title,
        .disk_name = target.name,
        .size_text = target.size_text,
        .partition_count = target.partition_count,
        .contents = target.contents,
        .empty = target.empty,
    }, &onSetupTableChosen, flow);
}

const SetupFlow = struct {
    parent: *gtk.Window,
    reporter: Reporter,
    disk_path: []const u8,
    disk_name: []const u8,
};

const SetupIntercept = struct {
    orig: Reporter,
    parent: *gtk.Window,
    disk_name: []const u8,
};

fn onSetupTableChosen(ud: ?*anyopaque, table_type: ?[]const u8) void {
    const flow: *SetupFlow = @ptrCast(@alignCast(ud.?));
    const chosen = table_type orelse {
        ops.freeOwned(flow.disk_path);
        ops.freeOwned(flow.disk_name);
        std.heap.page_allocator.destroy(flow);
        return;
    };

    const alloc = std.heap.page_allocator;
    const intercept = alloc.create(SetupIntercept) catch {
        ops.freeOwned(flow.disk_path);
        ops.freeOwned(flow.disk_name);
        alloc.destroy(flow);
        return;
    };
    intercept.* = .{
        .orig = flow.reporter,
        .parent = flow.parent,
        .disk_name = flow.disk_name,
    };
    const req_name = alloc.dupe(u8, flow.disk_name) catch {
        alloc.destroy(intercept);
        ops.freeOwned(flow.disk_path);
        ops.freeOwned(flow.disk_name);
        alloc.destroy(flow);
        return;
    };
    const path = flow.disk_path;
    alloc.destroy(flow);

    const wrapped = Reporter{ .setBusy = &setupSetBusy, .report = &setupReport, .ud = intercept };
    submit(wrapped, .{ .create_table = .{
        .path = path,
        .name = req_name,
        .table_type = chosen,
    } });
}

fn setupSetBusy(ud: ?*anyopaque, busy: bool) void {
    const ctx: *SetupIntercept = @ptrCast(@alignCast(ud.?));
    ctx.orig.setBusy(ctx.orig.ud, busy);
}

fn setupReport(ud: ?*anyopaque, outcome: Outcome) void {
    const ctx: *SetupIntercept = @ptrCast(@alignCast(ud.?));
    const orig = ctx.orig;
    const parent = ctx.parent;
    const disk_name = ctx.disk_name;
    std.heap.page_allocator.destroy(ctx);

    if (!outcome.ok) {
        orig.report(orig.ud, outcome);
        ops.freeOwned(disk_name);
        return;
    }
    continueSetup(parent, disk_name, orig);
}

fn continueSetup(parent: *gtk.Window, disk_name: []const u8, reporter: Reporter) void {
    defer ops.freeOwned(disk_name);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const snap = devices.snapshot(alloc) catch {
        reporter.report(reporter.ud, .{
            .ok = true,
            .cancelled = false,
            .message = "Partition table created. Press Refresh to see the new layout.",
        });
        return;
    };
    var disk: ?*const devices.Disk = null;
    for (snap.disks) |*d| {
        if (std.mem.eql(u8, d.name, disk_name)) disk = d;
    }
    const regions = if (disk) |d| blockops.freeRegions(alloc, d.*) catch &.{} else &.{};
    if (disk == null or regions.len == 0) {
        reporter.report(reporter.ud, .{
            .ok = true,
            .cancelled = false,
            .message = "Partition table created. Press Refresh to see the new layout.",
        });
        return;
    }

    const choices = alloc.alloc(dialogs.RegionChoice, regions.len) catch return;
    for (regions, 0..) |r, i| {
        var size_buf: [16]u8 = undefined;
        const size_text = ui.z(format.humanSize(&size_buf, r.size));
        choices[i] = .{
            .label = regionLabel(r, size_text),
            .size_text = size_text,
            .offset = r.offset,
            .size = r.size,
        };
    }
    createPartition(parent, .{
        .disk_path = disk.?.path,
        .disk_name = disk.?.name,
        .disk_title = disk.?.title(),
        .regions = choices,
    }, reporter);
}

fn regionLabel(r: blockops.Region, size_text: []const u8) []const u8 {
    if (r.before.len == 0 and r.after.len == 0) return ui.zFmt("{s} of free space", .{size_text});
    if (r.before.len == 0) return ui.zFmt("{s} before {s}", .{ size_text, r.after });
    if (r.after.len == 0) return ui.zFmt("{s} after {s}", .{ size_text, r.before });
    return ui.zFmt("{s} between {s} and {s}", .{ size_text, r.before, r.after });
}

pub const PartitionTarget = struct {
    disk_path: []const u8,
    disk_name: []const u8,
    disk_title: []const u8,
    regions: []const dialogs.RegionChoice,
};

pub fn createPartition(parent: *gtk.Window, target: PartitionTarget, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(PartitionFlow) catch return;
    flow.* = .{
        .reporter = reporter,
        .disk_path = alloc.dupe(u8, target.disk_path) catch target.disk_path,
        .disk_name = alloc.dupe(u8, target.disk_name) catch target.disk_name,
    };

    dialogs.showNewPartition(parent, .{
        .disk_title = target.disk_title,
        .disk_name = target.disk_name,
    }, target.regions, ops.filesystems(), &onPartitionChosen, flow);
}

pub const ResizeTarget = struct {
    path: []const u8,
    name: []const u8,
    dev: []const u8,
    window: blockops.ResizeWindow,
};

pub fn resizePartition(parent: *gtk.Window, target: ResizeTarget, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(ResizeFlow) catch return;
    flow.* = .{
        .reporter = reporter,
        .path = alloc.dupe(u8, target.path) catch target.path,
        .name = alloc.dupe(u8, target.name) catch target.name,
    };

    var current_buf: [16]u8 = undefined;
    var max_buf: [16]u8 = undefined;
    dialogs.showResize(parent, .{
        .name = target.name,
        .dev = target.dev,
        .current_text = ui.z(format.humanSize(&current_buf, target.window.size)),
        .max_text = ui.z(format.humanSize(&max_buf, target.window.max_size)),
        .window = target.window,
    }, &onResizeChosen, flow);
}

pub fn deletePartition(parent: *gtk.Window, path: []const u8, name: []const u8, reporter: Reporter) void {
    const alloc = std.heap.page_allocator;
    const flow = alloc.create(DeleteFlow) catch return;
    flow.* = .{
        .reporter = reporter,
        .path = alloc.dupe(u8, path) catch path,
        .name = alloc.dupe(u8, name) catch name,
    };

    dialogs.showConfirm(parent, .{
        .title = "Delete partition",
        .body = ui.zFmt(
            "The {s} partition will be removed from the partition table.\n\n" ++
                "Its contents become unreachable, and the space is left unallocated " ++
                "until you create a new partition there.",
            .{name},
        ),
        .confirm_label = "Delete",
        .danger = true,
    }, &onDeleteAnswer, flow);
}

const FormatFlow = struct {
    reporter: Reporter,
    path: []const u8,
    name: []const u8,
    whole_disk: bool,
};

const TableFlow = struct {
    reporter: Reporter,
    path: []const u8,
    name: []const u8,
};

const PartitionFlow = struct {
    reporter: Reporter,
    disk_path: []const u8,
    disk_name: []const u8,
};

const DeleteFlow = struct {
    reporter: Reporter,
    path: []const u8,
    name: []const u8,
};

const ResizeFlow = struct {
    reporter: Reporter,
    path: []const u8,
    name: []const u8,
};

fn onResizeChosen(ud: ?*anyopaque, choice: ?dialogs.ResizeChoice) void {
    const flow: *ResizeFlow = @ptrCast(@alignCast(ud.?));
    const c = choice orelse {
        ops.freeOwned(flow.path);
        ops.freeOwned(flow.name);
        std.heap.page_allocator.destroy(flow);
        return;
    };

    const reporter = flow.reporter;
    const req = ops.Request{ .resize = .{ .path = flow.path, .name = flow.name, .size = c.size } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

fn onFormatChosen(ud: ?*anyopaque, choice: ?dialogs.FormatChoice) void {
    const flow: *FormatFlow = @ptrCast(@alignCast(ud.?));
    const c = choice orelse {
        ops.freeOwned(flow.path);
        ops.freeOwned(flow.name);
        std.heap.page_allocator.destroy(flow);
        return;
    };

    const reporter = flow.reporter;
    const req = ops.Request{ .format = .{
        .path = flow.path,
        .name = flow.name,
        .fs_type = c.fs_type,
        .label = c.label,
        .erase = c.erase,
        .whole_disk = flow.whole_disk,
    } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

fn onTableChosen(ud: ?*anyopaque, table_type: ?[]const u8) void {
    const flow: *TableFlow = @ptrCast(@alignCast(ud.?));
    const chosen = table_type orelse {
        ops.freeOwned(flow.path);
        ops.freeOwned(flow.name);
        std.heap.page_allocator.destroy(flow);
        return;
    };

    const reporter = flow.reporter;
    const req = ops.Request{ .create_table = .{
        .path = flow.path,
        .name = flow.name,
        .table_type = chosen,
    } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

fn onPartitionChosen(ud: ?*anyopaque, choice: ?dialogs.PartitionChoice) void {
    const flow: *PartitionFlow = @ptrCast(@alignCast(ud.?));
    const c = choice orelse {
        ops.freeOwned(flow.disk_path);
        ops.freeOwned(flow.disk_name);
        std.heap.page_allocator.destroy(flow);
        return;
    };

    const reporter = flow.reporter;
    const req = ops.Request{ .create_partition = .{
        .disk_path = flow.disk_path,
        .disk_name = flow.disk_name,
        .offset = c.offset,
        .size = c.size,
        .part_name = c.name,
        .fs_type = c.fs_type,
        .label = c.label,
    } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}

fn onDeleteAnswer(ud: ?*anyopaque, proceed: bool) void {
    const flow: *DeleteFlow = @ptrCast(@alignCast(ud.?));
    if (!proceed) {
        ops.freeOwned(flow.path);
        ops.freeOwned(flow.name);
        std.heap.page_allocator.destroy(flow);
        return;
    }

    const reporter = flow.reporter;
    const req = ops.Request{ .delete_partition = .{ .path = flow.path, .name = flow.name } };
    std.heap.page_allocator.destroy(flow);
    submit(reporter, req);
}
