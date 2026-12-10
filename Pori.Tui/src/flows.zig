const std = @import("std");
const core = @import("pori-core");
const form = @import("form.zig");
const app = @import("app.zig");

const devices = core.devices;
const units = core.units;
const blockops = core.blockops;
const ops = core.ops;
const options = core.options;
const format = core.format;

const page = std.heap.page_allocator;

fn dup(s: []const u8) []const u8 {
    return page.dupe(u8, s) catch "";
}

fn zFmt(comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(page, f, args) catch "";
}

fn copyDevice(alloc: std.mem.Allocator, d: devices.Device) devices.Device {
    var out = d;
    inline for (.{ "name", "path", "dev", "fs_type", "fs_version", "label", "uuid", "parent", "table_type" }) |fld| {
        @field(out, fld) = alloc.dupe(u8, @field(d, fld)) catch "";
    }
    const mps = alloc.alloc([]const u8, d.mount_points.len) catch return out;
    for (d.mount_points, 0..) |mp, i| mps[i] = alloc.dupe(u8, mp) catch "";
    out.mount_points = mps;
    return out;
}

fn sizeText(bytes: u64) []const u8 {
    var buf: [16]u8 = undefined;
    return dup(format.humanSize(&buf, bytes));
}

// --- generic confirm --------------------------------------------------------

const ConfirmCtx = struct {
    on_yes: *const fn (?*anyopaque) void,
    ud: ?*anyopaque,
};

fn confirmSubmit(f: *form.Form) bool {
    const ctx: *ConfirmCtx = @ptrCast(@alignCast(f.ud.?));
    ctx.on_yes(ctx.ud);
    return true;
}

fn openConfirm(title: []const u8, body: []const u8, label: []const u8, danger: bool, on_yes: *const fn (?*anyopaque) void, ud: ?*anyopaque) void {
    const alloc = app.app.overlayKeep();
    const ctx = alloc.create(ConfirmCtx) catch return;
    ctx.* = .{ .on_yes = on_yes, .ud = ud };
    const fields = alloc.alloc(form.Field, 1) catch return;
    fields[0] = .{ .label = body, .kind = .note };
    const f = alloc.create(form.Form) catch return;
    f.* = .{
        .title = title,
        .fields = fields,
        .focus = 1,
        .submit_label = label,
        .danger = danger,
        .on_submit = &confirmSubmit,
        .ud = ctx,
    };
    app.app.mode = .{ .form = f };
}

// --- mount / edit -----------------------------------------------------------

const MountCtx = struct {
    dev: devices.Device,
    unit_name: []const u8 = "",
    is_edit: bool = false,
    desc: *form.Field,
    loc: *form.Field,
    extra: *form.Field,
    resolved: []const []const u8,
    check_start: usize,
};

fn mountSubmit(f: *form.Form) bool {
    const ctx: *MountCtx = @ptrCast(@alignCast(f.ud.?));
    const loc = std.mem.trim(u8, ctx.loc.text(), " ");
    if (loc.len == 0) {
        f.error_msg = "Enter a location for the drive.";
        return false;
    }

    var opts: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    for (f.fields[ctx.check_start..], 0..) |*fld, i| {
        _ = i;
        if (fld.kind != .check) continue;
        if (fld.checked and k < ctx.resolved.len) {
            if (opts.items.len > 0) opts.append(page, ',') catch {};
            opts.appendSlice(page, ctx.resolved[k]) catch {};
        }
        k += 1;
    }
    const extra = std.mem.trim(u8, ctx.extra.text(), " ");
    if (extra.len > 0) {
        if (opts.items.len > 0) opts.append(page, ',') catch {};
        opts.appendSlice(page, extra) catch {};
    }

    const req: ops.Request = if (ctx.is_edit)
        .{ .edit = .{
            .old_unit = dup(ctx.unit_name),
            .fs_type = dup(ctx.dev.fs_type),
            .description = dup(ctx.desc.text()),
            .mount_point = dup(loc),
            .options = opts.items,
        } }
    else
        .{ .create = .{
            .device_name = dup(ctx.dev.name),
            .uuid = dup(ctx.dev.uuid),
            .fs_type = dup(ctx.dev.fs_type),
            .description = dup(ctx.desc.text()),
            .mount_point = dup(loc),
            .options = opts.items,
        } };
    app.submit(req);
    app.app.closeOverlay();
    return true;
}

fn openMountForm(d: devices.Device, edit_unit: ?*const units.MountUnit) void {
    const alloc = app.app.overlayAlloc();
    const ctx = alloc.create(MountCtx) catch return;
    const recommended = options.optionsForFs(d.fs_type);

    var fields: std.ArrayList(form.Field) = .empty;
    fields.append(alloc, .{ .label = "Name (optional)", .kind = .text, .placeholder = "e.g. Games, Backups" }) catch return;
    var loc: form.Field = .{ .label = "Location", .kind = .text, .help = "Folder where this drive's files will appear." };
    if (edit_unit) |u| {
        loc.setText(u.where);
    } else {
        const home = core.env.get("HOME") orelse "/root";
        loc.setText(zFmt("{s}/mnt/{s}", .{ home, d.name }));
    }
    fields.append(alloc, loc) catch return;

    var resolved: std.ArrayList([]const u8) = .empty;
    const check_start = fields.items.len;
    for (recommended) |opt| {
        const res = options.resolveOption(page, opt.option) catch opt.option;
        resolved.append(alloc, res) catch {};
        var chk: form.Field = .{ .label = opt.option, .kind = .check, .help = opt.description, .checked = true };
        if (edit_unit) |u| chk.checked = optionsContain(u.options, res);
        fields.append(alloc, chk) catch return;
    }
    var extra: form.Field = .{ .label = "Other options (optional)", .kind = .text, .placeholder = "e.g. nofail" };
    if (edit_unit) |u| extra.setText(otherOptions(u.options, recommended));
    fields.append(alloc, extra) catch return;

    ctx.* = .{
        .dev = copyDevice(alloc, d),
        .unit_name = if (edit_unit) |u| alloc.dupe(u8, u.name) catch "" else "",
        .is_edit = edit_unit != null,
        .desc = &fields.items[0],
        .loc = &fields.items[1],
        .extra = &fields.items[fields.items.len - 1],
        .resolved = resolved.items,
        .check_start = check_start,
    };
    if (edit_unit) |u| ctx.desc.setText(u.description);

    const f = alloc.create(form.Form) catch return;
    f.* = .{
        .title = if (edit_unit != null) "Edit mount setup" else zFmt("Mount {s}", .{d.name}),
        .warning = if (edit_unit != null)
            "Changes are saved for future startups too."
        else
            "Pori will remember this drive and mount it automatically at startup.",
        .fields = fields.items,
        .submit_label = if (edit_unit != null) "Save" else "Mount",
        .on_submit = &mountSubmit,
        .ud = ctx,
    };
    app.app.mode = .{ .form = f };
}

fn optionsContain(list: []const u8, needle: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " "), needle)) return true;
    }
    return false;
}

fn otherOptions(list: []const u8, recommended: []const options.MountOption) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| {
        const o = std.mem.trim(u8, raw, " ");
        if (o.len == 0) continue;
        var known = false;
        for (recommended) |opt| {
            if (std.mem.eql(u8, opt.option, o)) known = true;
        }
        if (known) continue;
        if (out.items.len > 0) out.append(page, ',') catch {};
        out.appendSlice(page, o) catch {};
    }
    return out.items;
}

// --- start / unmount / remove ----------------------------------------------

const UnitCtx = struct { unit: []const u8, where: []const u8 };

fn startDirect(ud: ?*anyopaque) void {
    const ctx: *UnitCtx = @ptrCast(@alignCast(ud.?));
    app.submit(.{ .start = .{ .unit = dup(ctx.unit), .where = dup(ctx.where) } });
    app.app.closeOverlay();
}

fn unmountYes(ud: ?*anyopaque) void {
    const ctx: *UnitCtx = @ptrCast(@alignCast(ud.?));
    app.submit(.{ .unmount = .{ .unit = dup(ctx.unit), .where = dup(ctx.where) } });
    app.app.closeOverlay();
}

fn removeYes(ud: ?*anyopaque) void {
    const ctx: *UnitCtx = @ptrCast(@alignCast(ud.?));
    app.submit(.{ .remove = .{ .unit = dup(ctx.unit) } });
    app.app.closeOverlay();
}

fn unitCtx(alloc: std.mem.Allocator, u: *const units.MountUnit) *UnitCtx {
    const ctx = alloc.create(UnitCtx) catch unreachable;
    ctx.* = .{ .unit = alloc.dupe(u8, u.name) catch "", .where = alloc.dupe(u8, u.where) catch "" };
    return ctx;
}

fn confirmUnmount(u: *const units.MountUnit) void {
    const alloc = app.app.overlayAlloc();
    const ctx = unitCtx(alloc, u);
    const what = if (u.where.len > 0) u.where else u.name;
    openConfirm(
        "Unmount drive",
        zFmt("The drive at {s} will be safely disconnected.\n\nYour setup is kept, so you can mount it again at any time.", .{what}),
        "Unmount",
        false,
        &unmountYes,
        ctx,
    );
}

fn confirmRemove(u: *const units.MountUnit) void {
    const alloc = app.app.overlayAlloc();
    const ctx = unitCtx(alloc, u);
    const what = if (u.where.len > 0) u.where else u.name;
    openConfirm(
        "Remove mount setup",
        zFmt("The saved setup for {s} will be deleted, and the drive unmounted if in use.\n\nThe drive's files are not touched.", .{what}),
        "Remove",
        true,
        &removeYes,
        ctx,
    );
}

// --- format -----------------------------------------------------------------

const FormatCtx = struct {
    path: []const u8,
    name: []const u8,
    whole_disk: bool,
    has_data: bool,
    fs: *form.Field,
    label: *form.Field,
    erase: ?*form.Field,
    confirm: ?*form.Field,
};

fn formatSubmit(f: *form.Form) bool {
    const ctx: *FormatCtx = @ptrCast(@alignCast(f.ud.?));
    if (ctx.confirm) |c| {
        if (!blockops.confirmMatches(c.text(), ctx.name)) {
            f.error_msg = zFmt("Type {s} exactly to confirm.", .{ctx.name});
            return false;
        }
    }
    app.submit(.{ .format = .{
        .path = dup(ctx.path),
        .name = dup(ctx.name),
        .fs_type = dup(ctx.fs.chosen()),
        .label = dup(ctx.label.text()),
        .erase = if (ctx.erase) |e| e.checked else false,
        .whole_disk = ctx.whole_disk,
    } });
    app.app.closeOverlay();
    return true;
}

fn openFormatForm(path: []const u8, name: []const u8, dev: []const u8, size: u64, contents: []const u8, whole_disk: bool, has_data: bool) void {
    const alloc = app.app.overlayAlloc();
    const ctx = alloc.create(FormatCtx) catch return;
    const fs_list = ops.filesystems();

    var fields: std.ArrayList(form.Field) = .empty;
    fields.append(alloc, .{ .label = zFmt("Device: {s}  ({s})", .{ dev, sizeText(size) }), .kind = .note }) catch return;
    var fs: form.Field = .{ .label = "Filesystem", .kind = .choice, .choices = fs_list, .help = "ext4 for Linux-only; NTFS/exFAT to share with Windows." };
    fs.choice = defaultFsIndex(fs_list, contents);
    fields.append(alloc, fs) catch return;
    fields.append(alloc, .{ .label = "Name (optional)", .kind = .text, .placeholder = "e.g. Games, Backup" }) catch return;

    var erase_idx: ?usize = null;
    if (whole_disk and has_data) {
        erase_idx = fields.items.len;
        fields.append(alloc, .{ .label = "Overwrite the whole disk first (slow, unrecoverable)", .kind = .check }) catch return;
    }
    var confirm_idx: ?usize = null;
    if (has_data) {
        confirm_idx = fields.items.len;
        fields.append(alloc, .{ .label = zFmt("Type {s} to confirm", .{name}), .kind = .text }) catch return;
    }

    ctx.* = .{
        .path = alloc.dupe(u8, path) catch "",
        .name = alloc.dupe(u8, name) catch "",
        .whole_disk = whole_disk,
        .has_data = has_data,
        .fs = &fields.items[1],
        .label = &fields.items[2],
        .erase = if (erase_idx) |i| &fields.items[i] else null,
        .confirm = if (confirm_idx) |i| &fields.items[i] else null,
    };

    const f = alloc.create(form.Form) catch return;
    f.* = .{
        .title = zFmt("Format {s}", .{name}),
        .warning = if (has_data)
            zFmt("Everything on {s} will be permanently destroyed. This cannot be undone.", .{dev})
        else
            "This space is empty. Formatting prepares it to store files — nothing will be lost.",
        .danger = has_data,
        .fields = fields.items,
        .submit_label = "Format",
        .on_submit = &formatSubmit,
        .ud = ctx,
    };
    app.app.mode = .{ .form = f };
}

fn defaultFsIndex(list: []const []const u8, current: []const u8) usize {
    for (list, 0..) |fs, i| {
        if (std.ascii.eqlIgnoreCase(fs, current)) return i;
    }
    for (list, 0..) |fs, i| {
        if (std.ascii.eqlIgnoreCase(fs, "ext4")) return i;
    }
    return 0;
}

// --- partition table / setup ------------------------------------------------

const TableCtx = struct {
    path: []const u8,
    name: []const u8,
    setup: bool,
    kind: *form.Field,
    confirm: ?*form.Field,
};

fn tableSubmit(f: *form.Form) bool {
    const ctx: *TableCtx = @ptrCast(@alignCast(f.ud.?));
    if (ctx.confirm) |c| {
        if (!blockops.confirmMatches(c.text(), ctx.name)) {
            f.error_msg = zFmt("Type {s} exactly to confirm.", .{ctx.name});
            return false;
        }
    }
    const table_type: []const u8 = if (ctx.kind.choice == 0) "gpt" else "dos";
    if (ctx.setup) {
        const intercept = page.create(SetupIntercept) catch return false;
        intercept.* = .{ .disk_name = dup(ctx.name) };
        const wrapped = ops.Reporter{ .setBusy = &setupBusy, .report = &setupReport, .ud = intercept };
        ops.submit(wrapped, .{ .create_table = .{
            .path = dup(ctx.path),
            .name = dup(ctx.name),
            .table_type = table_type,
        } }, .{ .func = &app.postToTui });
    } else {
        app.submit(.{ .create_table = .{
            .path = dup(ctx.path),
            .name = dup(ctx.name),
            .table_type = table_type,
        } });
    }
    app.app.closeOverlay();
    return true;
}

const SetupIntercept = struct { disk_name: []const u8 };

fn setupBusy(_: ?*anyopaque, busy: bool) void {
    app.app.busy = busy;
}

fn setupReport(ud: ?*anyopaque, outcome: ops.Outcome) void {
    const ctx: *SetupIntercept = @ptrCast(@alignCast(ud.?));
    const disk_name = ctx.disk_name;
    page.destroy(ctx);
    if (!outcome.ok) {
        app.app.status = outcome.message;
        app.app.status_class = if (outcome.cancelled) .dim else .err;
        app.app.refresh();
        ops.freeOwned(disk_name);
        return;
    }
    continueSetup(disk_name);
}

fn continueSetup(disk_name: []const u8) void {
    defer ops.freeOwned(disk_name);
    var arena = std.heap.ArenaAllocator.init(page);
    defer arena.deinit();
    const alloc = arena.allocator();
    const snap = devices.snapshot(alloc) catch {
        app.app.status = "Partition table created. Press r to refresh.";
        app.app.status_class = .ok;
        app.app.refresh();
        return;
    };
    for (snap.disks) |disk| {
        if (!std.mem.eql(u8, disk.name, disk_name)) continue;
        const regions = blockops.freeRegions(alloc, disk) catch &.{};
        if (regions.len == 0) break;
        openPartitionForm(disk, regions);
        return;
    }
    app.app.status = "Partition table created. Press r to refresh.";
    app.app.status_class = .ok;
    app.app.refresh();
}

fn openTableForm(disk: devices.Disk, setup: bool) void {
    const alloc = app.app.overlayAlloc();
    const ctx = alloc.create(TableCtx) catch return;
    const empty = disk.fs_type.len == 0 and disk.partitions.len == 0;

    var fields: std.ArrayList(form.Field) = .empty;
    const kinds = [_][]const u8{ "GPT (recommended)", "MBR (very old hardware)" };
    fields.append(alloc, .{ .label = "Table type", .kind = .choice, .choices = &kinds }) catch return;
    var confirm_idx: ?usize = null;
    if (!empty) {
        confirm_idx = fields.items.len;
        fields.append(alloc, .{ .label = zFmt("Type {s} to confirm", .{disk.name}), .kind = .text }) catch return;
    }
    ctx.* = .{
        .path = alloc.dupe(u8, disk.path) catch "",
        .name = alloc.dupe(u8, disk.name) catch "",
        .setup = setup,
        .kind = &fields.items[0],
        .confirm = if (confirm_idx) |i| &fields.items[i] else null,
    };
    const f = alloc.create(form.Form) catch return;
    f.* = .{
        .title = if (setup) zFmt("Set up {s}", .{disk.title()}) else zFmt("Partition table on {s}", .{disk.name}),
        .warning = if (empty)
            "This disk is empty. A partition table organizes it so you can add partitions."
        else
            "The disk's current layout will be discarded and everything on it becomes unreachable. This cannot be undone.",
        .danger = !empty,
        .fields = fields.items,
        .submit_label = if (setup) "Set up" else "Create table",
        .on_submit = &tableSubmit,
        .ud = ctx,
    };
    app.app.mode = .{ .form = f };
}

// --- new partition ----------------------------------------------------------

const PartitionCtx = struct {
    disk_path: []const u8,
    disk_name: []const u8,
    regions: []const blockops.Region,
    where: *form.Field,
    size: *form.Field,
    fs: *form.Field,
    label: *form.Field,
    part_name: *form.Field,
};

fn partitionSubmit(f: *form.Form) bool {
    const ctx: *PartitionCtx = @ptrCast(@alignCast(f.ud.?));
    if (ctx.where.choice >= ctx.regions.len) {
        f.error_msg = "Pick a location.";
        return false;
    }
    const region = ctx.regions[ctx.where.choice];
    const size = blockops.parseSize(ctx.size.text(), region.size) orelse {
        f.error_msg = zFmt("Enter a size like 500M, 20G or 50%, up to {s}.", .{sizeText(region.size)});
        return false;
    };
    const aligned = blockops.alignDown(size, blockops.mib);
    if (aligned < blockops.mib) {
        f.error_msg = "A partition has to be at least 1M.";
        return false;
    }
    app.submit(.{ .create_partition = .{
        .disk_path = dup(ctx.disk_path),
        .disk_name = dup(ctx.disk_name),
        .offset = region.offset,
        .size = aligned,
        .part_name = dup(ctx.part_name.text()),
        .fs_type = dup(ctx.fs.chosen()),
        .label = dup(ctx.label.text()),
    } });
    app.app.closeOverlay();
    return true;
}

fn openPartitionForm(disk: devices.Disk, regions: []const blockops.Region) void {
    const alloc = app.app.overlayAlloc();
    const ctx = alloc.create(PartitionCtx) catch return;

    const labels = alloc.alloc([]const u8, regions.len) catch return;
    var biggest: usize = 0;
    for (regions, 0..) |r, i| {
        labels[i] = regionLabel(r, sizeText(r.size));
        if (r.size > regions[biggest].size) biggest = i;
    }
    const owned_regions = alloc.dupe(blockops.Region, regions) catch regions;

    var fields: std.ArrayList(form.Field) = .empty;
    fields.append(alloc, .{ .label = "Location", .kind = .choice, .choices = labels, .choice = biggest }) catch return;
    var size: form.Field = .{ .label = "Size", .kind = .text, .help = "e.g. 500M, 20G, 50% (of the chosen gap)" };
    size.setText(sizeText(regions[biggest].size));
    fields.append(alloc, size) catch return;
    const fs_list = ops.filesystems();
    var fs: form.Field = .{ .label = "Filesystem", .kind = .choice, .choices = fs_list, .help = "ext4 for Linux-only; NTFS/exFAT to share with Windows." };
    fs.choice = defaultFsIndex(fs_list, "");
    fields.append(alloc, fs) catch return;
    fields.append(alloc, .{ .label = "Name (optional)", .kind = .text, .placeholder = "Shown in the file manager" }) catch return;
    fields.append(alloc, .{ .label = "Partition name (optional)", .kind = .text }) catch return;

    ctx.* = .{
        .disk_path = alloc.dupe(u8, disk.path) catch "",
        .disk_name = alloc.dupe(u8, disk.name) catch "",
        .regions = owned_regions,
        .where = &fields.items[0],
        .size = &fields.items[1],
        .fs = &fields.items[2],
        .label = &fields.items[3],
        .part_name = &fields.items[4],
    };
    const f = alloc.create(form.Form) catch return;
    f.* = .{
        .title = zFmt("New partition on {s}", .{disk.title()}),
        .warning = "The new partition goes into the free space you pick. Existing partitions are left alone.",
        .fields = fields.items,
        .submit_label = "Create partition",
        .on_submit = &partitionSubmit,
        .ud = ctx,
    };
    app.app.mode = .{ .form = f };
}

fn regionLabel(r: blockops.Region, st: []const u8) []const u8 {
    if (r.before.len == 0 and r.after.len == 0) return zFmt("{s} of free space", .{st});
    if (r.before.len == 0) return zFmt("{s} before {s}", .{ st, r.after });
    if (r.after.len == 0) return zFmt("{s} after {s}", .{ st, r.before });
    return zFmt("{s} between {s} and {s}", .{ st, r.before, r.after });
}

// --- resize -----------------------------------------------------------------

const ResizeCtx = struct {
    path: []const u8,
    name: []const u8,
    window: blockops.ResizeWindow,
    size: *form.Field,
    confirm: *form.Field,
};

fn resizeSubmit(f: *form.Form) bool {
    const ctx: *ResizeCtx = @ptrCast(@alignCast(f.ud.?));
    if (!blockops.confirmMatches(ctx.confirm.text(), ctx.name)) {
        f.error_msg = zFmt("Type {s} exactly to confirm.", .{ctx.name});
        return false;
    }
    const size = blockops.parseSize(ctx.size.text(), ctx.window.max_size) orelse {
        f.error_msg = zFmt("Enter a size like 500M or 20G, up to {s}.", .{sizeText(ctx.window.max_size)});
        return false;
    };
    const aligned = blockops.alignDown(size, blockops.mib);
    if (aligned < blockops.mib) {
        f.error_msg = "A partition has to be at least 1M.";
        return false;
    }
    if (aligned == ctx.window.size) {
        f.error_msg = "That is already its size.";
        return false;
    }
    app.submit(.{ .resize = .{ .path = dup(ctx.path), .name = dup(ctx.name), .size = aligned } });
    app.app.closeOverlay();
    return true;
}

fn openResizeForm(d: devices.Device, window: blockops.ResizeWindow) void {
    const alloc = app.app.overlayAlloc();
    const ctx = alloc.create(ResizeCtx) catch return;
    var fields: std.ArrayList(form.Field) = .empty;
    var size: form.Field = .{
        .label = "New size",
        .kind = .text,
        .help = zFmt("Current {s}; can grow to {s}. Changes at the end only.", .{ sizeText(window.size), sizeText(window.max_size) }),
    };
    size.setText(sizeText(window.size));
    fields.append(alloc, size) catch return;
    fields.append(alloc, .{ .label = zFmt("Type {s} to confirm", .{d.name}), .kind = .text }) catch return;
    ctx.* = .{
        .path = alloc.dupe(u8, d.path) catch "",
        .name = alloc.dupe(u8, d.name) catch "",
        .window = window,
        .size = &fields.items[0],
        .confirm = &fields.items[1],
    };
    const f = alloc.create(form.Form) catch return;
    f.* = .{
        .title = zFmt("Resize {s}", .{d.name}),
        .warning = "Resizing rewrites the partition table and filesystem. An interrupted resize can leave the partition unusable.",
        .danger = true,
        .fields = fields.items,
        .submit_label = "Resize",
        .on_submit = &resizeSubmit,
        .ud = ctx,
    };
    app.app.mode = .{ .form = f };
}

// --- delete partition -------------------------------------------------------

const DeleteCtx = struct { path: []const u8, name: []const u8 };

fn deleteYes(ud: ?*anyopaque) void {
    const ctx: *DeleteCtx = @ptrCast(@alignCast(ud.?));
    app.submit(.{ .delete_partition = .{ .path = dup(ctx.path), .name = dup(ctx.name) } });
    app.app.closeOverlay();
}

fn confirmDelete(d: devices.Device) void {
    const alloc = app.app.overlayAlloc();
    const ctx = alloc.create(DeleteCtx) catch return;
    ctx.* = .{ .path = alloc.dupe(u8, d.path) catch "", .name = alloc.dupe(u8, d.name) catch "" };
    openConfirm(
        "Delete partition",
        zFmt("The {s} partition will be removed from the table.\n\nIts contents become unreachable; the space is left unallocated.", .{d.name}),
        "Delete",
        true,
        &deleteYes,
        ctx,
    );
}

// --- action menus -----------------------------------------------------------

const MenuCtx = struct { kind: app.RowKind, index: usize };

const DevAction = enum { mount, start, unmount, edit, remove, format, resize, delete_part };
const DiskAction = enum { setup, new_part, table, format_disk };

fn menuCtx(alloc: std.mem.Allocator, kind: app.RowKind, index: usize) *MenuCtx {
    const ctx = alloc.create(MenuCtx) catch unreachable;
    ctx.* = .{ .kind = kind, .index = index };
    return ctx;
}

pub fn openRowMenu(row: app.Row) void {
    const kind = row.kind orelse return;
    switch (kind) {
        .device => openDeviceMenu(row.index),
        .disk => openDiskMenu(row.index),
        .unit => openUnitMenu(row.index),
    }
}

fn openDeviceMenu(di: usize) void {
    if (di >= app.app.devices.len) return;
    const d = app.app.devices[di];
    const u = app.app.unitFor(d);
    const alloc = app.app.overlayAlloc();
    var items: std.ArrayList(form.MenuItem) = .empty;

    if (d.mounted()) {
        if (u != null) items.append(alloc, .{ .label = "Unmount", .id = @backingInt(DevAction.unmount) }) catch {};
    } else if (d.fs_type.len == 0) {
        items.append(alloc, .{ .label = "Format (empty)", .id = @backingInt(DevAction.format), .enabled = !d.read_only, .why = "read-only" }) catch {};
    } else if (u != null) {
        items.append(alloc, .{ .label = "Mount (saved setup)", .id = @backingInt(DevAction.start) }) catch {};
    } else {
        items.append(alloc, .{ .label = "Mount…", .id = @backingInt(DevAction.mount) }) catch {};
    }

    if (u != null) {
        items.append(alloc, .{ .label = "Edit mount setup…", .id = @backingInt(DevAction.edit) }) catch {};
        items.append(alloc, .{ .label = "Remove mount setup", .id = @backingInt(DevAction.remove) }) catch {};
    }
    if (d.fs_type.len > 0) {
        items.append(alloc, .{
            .label = "Format…",
            .id = @backingInt(DevAction.format),
            .enabled = !d.mounted() and !d.read_only,
            .why = if (d.mounted()) "unmount first" else "read-only",
        }) catch {};
    }
    if (d.isPartition()) {
        const window = if (app.app.diskForDevice(d)) |disk| blockops.resizeWindow(disk.*, d.path) else null;
        const can_resize = !d.mounted() and !d.read_only and window != null and window.?.max_size >= blockops.mib;
        items.append(alloc, .{ .label = "Resize…", .id = @backingInt(DevAction.resize), .enabled = can_resize, .why = "unmount first / no room" }) catch {};
        items.append(alloc, .{ .label = "Delete partition", .id = @backingInt(DevAction.delete_part), .enabled = !d.mounted() and !d.read_only, .why = "unmount first" }) catch {};
    }

    const menu = alloc.create(form.Menu) catch return;
    menu.* = .{ .title = zFmt("{s} — actions", .{d.name}), .items = items.items, .on_pick = &devicePick, .ud = menuCtx(alloc, .device, di) };
    app.app.mode = .{ .menu = menu };
}

fn openDiskMenu(i: usize) void {
    if (i >= app.app.disks.len) return;
    const disk = app.app.disks[i];
    const alloc = app.app.overlayAlloc();
    var items: std.ArrayList(form.MenuItem) = .empty;
    const regions = if (disk.hasTable()) blockops.freeRegions(alloc, disk) catch &.{} else &.{};
    const empty = !disk.hasTable() and disk.fs_type.len == 0;

    if (empty) items.append(alloc, .{ .label = "Set up this disk…", .id = @backingInt(DiskAction.setup), .enabled = !disk.read_only, .why = "read-only" }) catch {};
    if (disk.hasTable() and regions.len > 0) items.append(alloc, .{ .label = "New partition…", .id = @backingInt(DiskAction.new_part), .enabled = !disk.read_only, .why = "read-only" }) catch {};
    if (!disk.hasTable()) {
        items.append(alloc, .{ .label = "Create partition table…", .id = @backingInt(DiskAction.table), .enabled = !disk.read_only, .why = "read-only" }) catch {};
        items.append(alloc, .{ .label = "Format whole disk…", .id = @backingInt(DiskAction.format_disk), .enabled = !disk.read_only, .why = "read-only" }) catch {};
    }
    if (items.items.len == 0) items.append(alloc, .{ .label = "No actions available", .enabled = false }) catch {};

    const menu = alloc.create(form.Menu) catch return;
    menu.* = .{ .title = zFmt("{s} — actions", .{disk.title()}), .items = items.items, .on_pick = &diskPick, .ud = menuCtx(alloc, .disk, i) };
    app.app.mode = .{ .menu = menu };
}

fn openUnitMenu(j: usize) void {
    if (j >= app.app.unit_list.len) return;
    const u = app.app.unit_list[j];
    const alloc = app.app.overlayAlloc();
    var items: std.ArrayList(form.MenuItem) = .empty;
    items.append(alloc, .{ .label = "Remove mount setup", .id = 0 }) catch {};
    const menu = alloc.create(form.Menu) catch return;
    menu.* = .{ .title = zFmt("{s} — actions", .{u.name}), .items = items.items, .on_pick = &unitPick, .ud = menuCtx(alloc, .unit, j) };
    app.app.mode = .{ .menu = menu };
}

fn devicePick(menu: *form.Menu, id: usize) void {
    const ctx: *MenuCtx = @ptrCast(@alignCast(menu.ud.?));
    if (ctx.index >= app.app.devices.len) return app.app.closeOverlay();
    const d = app.app.devices[ctx.index];
    const u = app.app.unitFor(d);
    switch (@as(DevAction, @fromBackingInt(@intCast(id)))) {
        .start => if (u) |unit| {
            const alloc = app.app.overlayAlloc();
            startDirect(unitCtx(alloc, unit));
        },
        .mount => {
            if (std.ascii.eqlIgnoreCase(d.fs_type, "ntfs")) {
                const alloc = app.app.overlayAlloc();
                const dd = alloc.create(devices.Device) catch return;
                dd.* = copyDevice(alloc, d);
                openConfirm(
                    "Windows-formatted drive",
                    "This drive uses NTFS. Linux can read/write it but it is less reliable here, especially for Steam libraries.\n\nConsider ext4 if it will only be used with this computer.",
                    "Mount anyway",
                    true,
                    &ntfsYes,
                    dd,
                );
            } else openMountForm(d, null);
        },
        .unmount => if (u) |unit| confirmUnmount(unit),
        .edit => if (u) |unit| openMountForm(d, unit),
        .remove => if (u) |unit| confirmRemove(unit),
        .format => openFormatForm(d.path, d.name, d.dev, d.size, d.fs_type, !d.isPartition(), d.fs_type.len > 0),
        .resize => {
            const disk = app.app.diskForDevice(d) orelse return;
            const window = blockops.resizeWindow(disk.*, d.path) orelse return;
            openResizeForm(d, window);
        },
        .delete_part => confirmDelete(d),
    }
}

fn ntfsYes(ud: ?*anyopaque) void {
    const dd: *devices.Device = @ptrCast(@alignCast(ud.?));
    openMountForm(dd.*, null);
}

fn diskPick(menu: *form.Menu, id: usize) void {
    const ctx: *MenuCtx = @ptrCast(@alignCast(menu.ud.?));
    if (ctx.index >= app.app.disks.len) return app.app.closeOverlay();
    const disk = app.app.disks[ctx.index];
    switch (@as(DiskAction, @fromBackingInt(@intCast(id)))) {
        .setup => openTableForm(disk, true),
        .table => openTableForm(disk, false),
        .new_part => {
            const alloc = app.app.overlayAlloc();
            const regions = blockops.freeRegions(alloc, disk) catch &.{};
            if (regions.len == 0) return app.app.closeOverlay();
            openPartitionForm(disk, regions);
        },
        .format_disk => openFormatForm(disk.path, disk.name, disk.dev, disk.size, disk.fs_type, true, disk.fs_type.len > 0),
    }
}

fn unitPick(menu: *form.Menu, id: usize) void {
    _ = id;
    const ctx: *MenuCtx = @ptrCast(@alignCast(menu.ud.?));
    if (ctx.index >= app.app.unit_list.len) return app.app.closeOverlay();
    confirmRemove(&app.app.unit_list[ctx.index]);
}
