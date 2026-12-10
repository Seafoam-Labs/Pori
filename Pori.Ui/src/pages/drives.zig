const std = @import("std");
const Pori = @import("Pori");
const gtk = Pori.gtk;
const ui = @import("../helpers/ui.zig");
const format = @import("../helpers/format.zig");
const env = @import("../helpers/env.zig");
const actions = @import("../actions.zig");
const dialogs = @import("../dialogs.zig");
const devices = @import("../services/devices.zig");
const units = @import("../services/units.zig");
const blockops = @import("../services/blockops.zig");
const watch = @import("../services/watch.zig");

// One card per physical disk. Each card lists its volumes with a plain-language
// status and the one or two actions that make sense right now; everything
// technical or destructive lives in a collapsed "Advanced" section.
pub const DrivesPage = struct {
    root: *gtk.Box,
    parent: *gtk.Window,
    scroll: *gtk.ScrolledWindow,
    content: *gtk.Box,
    refresh_btn: *gtk.Button,
    spinner: *gtk.Spinner,
    banner: *gtk.Label,

    arena: std.heap.ArenaAllocator,
    disks: []const devices.Disk,
    list: []const devices.Device,
    unit_list: []const units.MountUnit,
    busy: bool,

    action_buttons: std.ArrayList(*gtk.Button),

    pub fn build(alloc: std.mem.Allocator, parent: *gtk.Window) !*DrivesPage {
        const self = try alloc.create(DrivesPage);

        const root = gtk.Box.new(.vertical, 0);

        const header = gtk.Box.new(.horizontal, 8);
        const h_w = ui.widget(header);
        h_w.setMarginStart(16);
        h_w.setMarginEnd(16);
        h_w.setMarginTop(12);
        h_w.setMarginBottom(2);

        const title = ui.headingLabel("Drives", "title-2");
        ui.widget(title).setHexpand(1);
        gtk.Box.append(header, ui.widget(title));

        const spinner = gtk.Spinner.new();
        ui.widget(spinner).setVisible(0);
        gtk.Box.append(header, ui.widget(spinner));

        const refresh_btn = ui.refreshButton();
        gtk.Box.append(header, ui.widget(refresh_btn));
        gtk.Box.append(root, ui.widget(header));

        const banner = gtk.Label.new(ui.z(""));
        ui.widget(banner).addCssClass(ui.z("pori-banner"));
        banner.setXalign(0);
        banner.setWrap(1);
        const ban_w = ui.widget(banner);
        ban_w.setMarginStart(16);
        ban_w.setMarginEnd(16);
        ban_w.setMarginTop(4);
        ban_w.setMarginBottom(4);
        ban_w.setVisible(0);
        gtk.Box.append(root, ban_w);

        const content = gtk.Box.new(.vertical, 12);
        const c_w = ui.widget(content);
        c_w.setMarginTop(12);
        c_w.setMarginBottom(16);
        c_w.setMarginStart(16);
        c_w.setMarginEnd(16);

        const scroll = ui.scrolled(ui.widget(content));
        gtk.Box.append(root, ui.widget(scroll));

        self.* = .{
            .root = root,
            .parent = parent,
            .scroll = scroll,
            .content = content,
            .refresh_btn = refresh_btn,
            .spinner = spinner,
            .banner = banner,
            .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
            .disks = &.{},
            .list = &.{},
            .unit_list = &.{},
            .busy = false,
            .action_buttons = .empty,
        };

        _ = gtk.Button.signals.clicked.connect(refresh_btn, *DrivesPage, &onRefresh, self, .{});

        self.refresh();

        watch_page = self;
        watch.start(&onWatchChange);
        return self;
    }

    pub fn widget(self: *DrivesPage) *gtk.Widget {
        return ui.widget(self.root);
    }

    pub fn refresh(self: *DrivesPage) void {
        const scroll_pos = self.scroll.getVadjustment().getValue();

        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const alloc = self.arena.allocator();

        const empty: devices.Snapshot = .{ .disks = &.{}, .devices = &.{} };
        const snap = devices.snapshot(alloc) catch empty;
        self.disks = snap.disks;
        self.list = snap.devices;
        self.unit_list = units.listManaged(alloc) catch &.{};

        self.action_buttons.clearRetainingCapacity();
        ui.clearBox(self.content);

        if (self.disks.len == 0 and self.list.len == 0 and self.unit_list.len == 0) {
            self.buildEmptyState();
        } else {
            const covered = alloc.alloc(bool, self.list.len) catch unreachable;
            @memset(covered, false);

            for (0..self.disks.len) |i| {
                self.buildDiskCard(i, covered);
            }

            var others: std.ArrayList(usize) = .empty;
            for (covered, 0..) |done, di| {
                if (!done) others.append(alloc, di) catch {};
            }
            if (others.items.len > 0) self.buildOthersCard(others.items);

            var orphans: std.ArrayList(usize) = .empty;
            for (self.unit_list, 0..) |u, j| {
                if (self.deviceFor(u) == null) orphans.append(alloc, j) catch {};
            }
            if (orphans.items.len > 0) self.buildOfflineCard(orphans.items);
        }

        const restore = alloc.create(ScrollPos) catch return;
        restore.* = .{ .scroll = self.scroll, .value = scroll_pos };
        ui.idle(ScrollPos, restoreScroll, restore);
    }

    fn buildEmptyState(self: *DrivesPage) void {
        const box = gtk.Box.new(.vertical, 8);
        const b_w = ui.widget(box);
        b_w.setHalign(.center);
        b_w.setValign(.center);
        b_w.setVexpand(1);

        const icon = gtk.Image.newFromIconName(ui.z("drive-harddisk-symbolic"));
        icon.setPixelSize(48);
        ui.widget(icon).addCssClass(ui.z("dim-label"));
        gtk.Box.append(box, ui.widget(icon));

        const heading = ui.headingLabel("No drives found", "title-3");
        ui.widget(heading).setHalign(.center);
        gtk.Box.append(box, ui.widget(heading));

        gtk.Box.append(box, ui.widget(ui.dimLabel("Connect a drive, then press Refresh.")));
        gtk.Box.append(self.content, ui.widget(box));
    }

    fn buildDiskCard(self: *DrivesPage, disk_index: usize, covered: []bool) void {
        const disk = self.disks[disk_index];

        const card = ui.card();
        const inner = gtk.Box.new(.vertical, 0);
        const i_w = ui.widget(inner);
        i_w.setMarginTop(14);
        i_w.setMarginBottom(14);
        i_w.setMarginStart(14);
        i_w.setMarginEnd(14);

        const header = gtk.Box.new(.horizontal, 10);
        const icon = gtk.Image.newFromIconName(ui.z("drive-harddisk-symbolic"));
        ui.widget(icon).setValign(.center);
        ui.widget(icon).addCssClass(ui.z("dim-label"));
        gtk.Box.append(header, ui.widget(icon));

        const titles = gtk.Box.new(.vertical, 2);
        ui.widget(titles).setHexpand(1);
        gtk.Box.append(titles, ui.widget(ui.headingLabel(disk.title(), "heading")));
        var size_buf: [16]u8 = undefined;
        const sub = if (disk.read_only)
            ui.zFmt("{s} disk · read-only", .{format.humanSize(&size_buf, disk.size)})
        else
            ui.zFmt("{s} disk", .{format.humanSize(&size_buf, disk.size)});
        gtk.Box.append(titles, ui.widget(ui.dimLabel(sub)));
        gtk.Box.append(header, ui.widget(titles));
        gtk.Box.append(inner, ui.widget(header));

        var has_volume = false;

        if (self.wholeDiskDevice(disk)) |di| {
            covered[di] = true;
            has_volume = true;
            self.appendSeparator(inner);
            self.buildVolumeRow(inner, di);
        }

        for (self.list, 0..) |d, di| {
            if (!std.mem.eql(u8, d.parent, disk.name)) continue;
            covered[di] = true;
            has_volume = true;
            self.appendSeparator(inner);
            self.buildVolumeRow(inner, di);
        }

        const regions = self.diskRegions(disk);

        if (!disk.hasTable() and !has_volume and disk.fs_type.len == 0) {
            self.appendSeparator(inner);
            gtk.Box.append(inner, self.buildSetupRow(disk_index));
        }

        if (disk.hasTable() and regions.len > 0 and !disk.read_only) {
            self.appendSeparator(inner);
            gtk.Box.append(inner, self.buildFreeSpaceRow(disk_index, regions));
        }

        const advanced = self.buildDiskAdvanced(disk_index);
        if (advanced) |adv| {
            self.appendSeparator(inner);
            const exp = ui.expander("Formatting & tools");
            ui.widget(exp).setTooltipText(ui.z("Device details, saved mount setup, and format, resize, and delete tools"));
            ui.widget(exp).setMarginTop(6);
            exp.setChild(adv);
            gtk.Box.append(inner, ui.widget(exp));
        }

        gtk.Box.append(card, ui.widget(inner));
        gtk.Box.append(self.content, ui.widget(card));
    }

    fn appendSeparator(self: *DrivesPage, inner: *gtk.Box) void {
        _ = self;
        const sep = gtk.Separator.new(.horizontal);
        ui.widget(sep).setMarginTop(10);
        ui.widget(sep).setMarginBottom(2);
        gtk.Box.append(inner, ui.widget(sep));
    }

    fn buildVolumeRow(self: *DrivesPage, inner: *gtk.Box, di: usize) void {
        const d = self.list[di];
        const unit = self.unitFor(d);

        const row = gtk.Box.new(.horizontal, 10);
        const r_w = ui.widget(row);
        r_w.setMarginTop(8);
        r_w.setMarginBottom(8);

        gtk.Box.append(row, ui.statusDot(d.mounted()));

        const info = gtk.Box.new(.vertical, 3);
        ui.widget(info).setHexpand(1);
        gtk.Box.append(info, ui.widget(ui.headingLabel(volumeTitle(d), "heading")));
        gtk.Box.append(info, ui.widget(ui.dimLabel(volumeMeta(d, unit != null))));

        if (d.mounted()) {
            if (devices.usage(d)) |usage| {
                var avail_buf: [16]u8 = undefined;
                const bar = gtk.LevelBar.new();
                bar.setMinValue(0);
                bar.setMaxValue(100);
                bar.setValue(@floatFromInt(usage.used_percent));
                bar.addOffsetValue(ui.z("low"), 33);
                bar.addOffsetValue(ui.z("high"), 66);
                bar.addOffsetValue(ui.z("full"), 100);
                ui.widget(bar).setTooltipText(ui.zFmt(
                    "{d}% used · {s} free",
                    .{ usage.used_percent, format.humanSize(&avail_buf, usage.avail_bytes) },
                ));
                ui.widget(bar).setMarginTop(2);
                gtk.Box.append(info, ui.widget(bar));
            }
        }
        gtk.Box.append(row, ui.widget(info));

        const buttons = gtk.Box.new(.horizontal, 6);
        ui.widget(buttons).setValign(.center);

        if (d.mounted()) {
            const open_btn = ui.button("Open", "suggested-action");
            ui.widget(open_btn).setTooltipText(ui.z("Open this drive in the file manager"));
            self.connectDevice(open_btn, di, &onOpenClicked);
            gtk.Box.append(buttons, ui.widget(open_btn));

            if (unit != null) {
                const unmount_btn = ui.button("Unmount", null);
                ui.widget(unmount_btn).setTooltipText(ui.z("Safely disconnect the drive; your setup is kept"));
                self.connectDevice(unmount_btn, di, &onUnmountClicked);
                gtk.Box.append(buttons, ui.widget(unmount_btn));
            }
        } else if (d.fs_type.len == 0) {
            if (!d.read_only) {
                const format_btn = ui.button("Format", "suggested-action");
                ui.widget(format_btn).setTooltipText(ui.z("This space is empty; formatting prepares it to store files"));
                self.connectDevice(format_btn, di, &onFormatClicked);
                gtk.Box.append(buttons, ui.widget(format_btn));
            }
        } else {
            const mount_btn = ui.button("Mount", "suggested-action");
            if (unit != null) {
                ui.widget(mount_btn).setTooltipText(ui.z("Mount this drive using your saved setup"));
                self.connectDevice(mount_btn, di, &onStartClicked);
            } else {
                ui.widget(mount_btn).setTooltipText(ui.z("Set up this drive so it mounts automatically"));
                self.connectDevice(mount_btn, di, &onMountClicked);
            }
            gtk.Box.append(buttons, ui.widget(mount_btn));
        }

        gtk.Box.append(row, ui.widget(buttons));
        gtk.Box.append(inner, ui.widget(row));
    }

    fn buildSetupRow(self: *DrivesPage, disk_index: usize) *gtk.Widget {
        const row = gtk.Box.new(.horizontal, 10);
        const r_w = ui.widget(row);
        r_w.setMarginTop(8);
        r_w.setMarginBottom(8);

        const info = gtk.Box.new(.vertical, 3);
        ui.widget(info).setHexpand(1);
        gtk.Box.append(info, ui.widget(ui.headingLabel("This disk is empty", "heading")));
        gtk.Box.append(info, ui.widget(ui.dimLabel("Set it up to start storing files on it.")));
        gtk.Box.append(row, ui.widget(info));

        const disk = self.disks[disk_index];
        if (!disk.read_only) {
            const setup_btn = ui.button("Set up this disk", "suggested-action");
            ui.widget(setup_btn).setValign(.center);
            self.connectDisk(setup_btn, disk_index, &onSetupClicked);
            gtk.Box.append(row, ui.widget(setup_btn));
        }
        return ui.widget(row);
    }

    fn buildFreeSpaceRow(self: *DrivesPage, disk_index: usize, regions: []const blockops.Region) *gtk.Widget {
        const row = gtk.Box.new(.horizontal, 10);
        const r_w = ui.widget(row);
        r_w.setMarginTop(8);
        r_w.setMarginBottom(8);

        const info = gtk.Box.new(.vertical, 3);
        ui.widget(info).setHexpand(1);
        gtk.Box.append(info, ui.widget(ui.headingLabel("Free space", "heading")));
        var free_buf: [16]u8 = undefined;
        const total = blockops.totalFree(regions);
        gtk.Box.append(info, ui.widget(ui.dimLabel(ui.zFmt(
            "{s} available for a new partition",
            .{format.humanSize(&free_buf, total)},
        ))));
        gtk.Box.append(row, ui.widget(info));

        const new_btn = ui.button("New partition", "suggested-action");
        ui.widget(new_btn).setValign(.center);
        self.connectDisk(new_btn, disk_index, &onNewPartitionClicked);
        gtk.Box.append(row, ui.widget(new_btn));
        return ui.widget(row);
    }

    fn buildOthersCard(self: *DrivesPage, indices: []const usize) void {
        const card = ui.card();
        const inner = gtk.Box.new(.vertical, 0);
        const i_w = ui.widget(inner);
        i_w.setMarginTop(14);
        i_w.setMarginBottom(14);
        i_w.setMarginStart(14);
        i_w.setMarginEnd(14);

        gtk.Box.append(inner, ui.widget(ui.headingLabel("Other volumes", "heading")));
        for (indices) |di| {
            self.appendSeparator(inner);
            self.buildVolumeRow(inner, di);
        }

        const advanced = gtk.Box.new(.vertical, 10);
        ui.widget(advanced).setMarginTop(8);
        for (indices, 0..) |di, n| {
            if (n > 0) gtk.Box.append(advanced, ui.widget(gtk.Separator.new(.horizontal)));
            self.buildDeviceAdvanced(advanced, di);
        }
        const exp = ui.expander("Formatting & tools");
        ui.widget(exp).setTooltipText(ui.z("Device details, saved mount setup, and format, resize, and delete tools"));
        ui.widget(exp).setMarginTop(6);
        exp.setChild(ui.widget(advanced));
        gtk.Box.append(inner, ui.widget(exp));

        gtk.Box.append(card, ui.widget(inner));
        gtk.Box.append(self.content, ui.widget(card));
    }

    fn buildOfflineCard(self: *DrivesPage, indices: []const usize) void {
        const card = ui.card();
        const inner = gtk.Box.new(.vertical, 0);
        const i_w = ui.widget(inner);
        i_w.setMarginTop(14);
        i_w.setMarginBottom(14);
        i_w.setMarginStart(14);
        i_w.setMarginEnd(14);

        gtk.Box.append(inner, ui.widget(ui.headingLabel("Not connected", "heading")));
        const intro = ui.dimLabel(
            "These drives were set up in Pori but aren't plugged in right now. " ++
                "They mount automatically when reconnected.",
        );
        ui.widget(intro).setMarginTop(2);
        gtk.Box.append(inner, ui.widget(intro));

        for (indices) |j| {
            const u = self.unit_list[j];
            self.appendSeparator(inner);

            const row = gtk.Box.new(.horizontal, 10);
            const r_w = ui.widget(row);
            r_w.setMarginTop(8);
            r_w.setMarginBottom(8);
            gtk.Box.append(row, ui.statusDot(u.isActive()));

            const info = gtk.Box.new(.vertical, 3);
            ui.widget(info).setHexpand(1);
            const title = if (u.description.len > 0) u.description else if (u.where.len > 0) u.where else u.name;
            gtk.Box.append(info, ui.widget(ui.headingLabel(title, "heading")));
            const meta = if (u.where.len > 0)
                ui.zFmt("Will mount at {s}", .{shortPath(u.where)})
            else
                ui.z("Saved mount setup");
            gtk.Box.append(info, ui.widget(ui.dimLabel(meta)));
            gtk.Box.append(row, ui.widget(info));

            const remove_btn = ui.button("Remove", "destructive-action");
            ui.widget(remove_btn).setValign(.center);
            ui.widget(remove_btn).setTooltipText(ui.z("Delete this saved setup; the drive's files are not touched"));
            self.connectUnit(remove_btn, j, &onRemoveUnitClicked);
            gtk.Box.append(row, ui.widget(remove_btn));
            gtk.Box.append(inner, ui.widget(row));
        }

        const details = gtk.Box.new(.vertical, 8);
        for (indices) |j| {
            const u = self.unit_list[j];
            gtk.Box.append(details, ui.widget(ui.sectionLabel(u.name)));
            gtk.Box.append(details, unitFields(&u));
        }
        const exp = ui.expander("Technical details");
        ui.widget(exp).setTooltipText(ui.z("Systemd unit names, device paths, and mount options"));
        ui.widget(exp).setMarginTop(6);
        exp.setChild(ui.widget(details));
        gtk.Box.append(inner, ui.widget(exp));

        gtk.Box.append(card, ui.widget(inner));
        gtk.Box.append(self.content, ui.widget(card));
    }

    fn buildDiskAdvanced(self: *DrivesPage, disk_index: usize) ?*gtk.Widget {
        const disk = self.disks[disk_index];
        const box = gtk.Box.new(.vertical, 10);
        const b_w = ui.widget(box);
        b_w.setMarginTop(8);

        const disk_fields = gtk.Box.new(.vertical, 4);
        ui.cardField(disk_fields, "Device", disk.dev, true);
        if (disk.model.len > 0) ui.cardField(disk_fields, "Model", disk.model, false);
        if (disk.serial.len > 0) ui.cardField(disk_fields, "Serial", disk.serial, false);
        ui.cardField(disk_fields, "Partition table", if (disk.hasTable()) tableWord(disk.table_type) else "none", false);
        gtk.Box.append(box, ui.widget(disk_fields));

        if (disk.read_only) {
            gtk.Box.append(box, ui.widget(ui.dimLabel("This disk is read-only; Pori cannot change it.")));
        }

        if (self.wholeDiskDevice(disk)) |di| {
            gtk.Box.append(box, ui.widget(gtk.Separator.new(.horizontal)));
            self.buildDeviceAdvanced(box, di);
        }
        for (self.list, 0..) |d, di| {
            if (!std.mem.eql(u8, d.parent, disk.name)) continue;
            gtk.Box.append(box, ui.widget(gtk.Separator.new(.horizontal)));
            self.buildDeviceAdvanced(box, di);
        }

        if (!disk.hasTable() and !disk.read_only) {
            gtk.Box.append(box, ui.widget(gtk.Separator.new(.horizontal)));
            gtk.Box.append(box, ui.widget(ui.sectionLabel("Disk tools")));
            const tools = gtk.Box.new(.horizontal, 6);
            const table_btn = ui.button("Create partition table", null);
            self.connectDisk(table_btn, disk_index, &onTableClicked);
            gtk.Box.append(tools, ui.widget(table_btn));
            const format_btn = ui.button("Format whole disk", "destructive-action");
            self.connectDisk(format_btn, disk_index, &onFormatDiskClicked);
            gtk.Box.append(tools, ui.widget(format_btn));
            gtk.Box.append(box, ui.widget(tools));
        }

        return ui.widget(box);
    }

    fn buildDeviceAdvanced(self: *DrivesPage, box: *gtk.Box, di: usize) void {
        const d = self.list[di];
        const unit = self.unitFor(d);

        gtk.Box.append(box, ui.widget(ui.sectionLabel(d.name)));

        const fields = gtk.Box.new(.vertical, 4);
        if (d.label.len > 0) ui.cardField(fields, "Label", d.label, false);
        if (d.uuid.len > 0) ui.cardField(fields, "UUID", d.uuid, false);
        ui.cardField(fields, "Type", fsLabel(d), false);
        if (d.isPartition()) {
            ui.cardField(fields, "Partition", ui.zFmt("{d} on {s} ({s})", .{ d.partition_number, d.parent, tableWord(d.table_type) }), false);
        }
        gtk.Box.append(box, ui.widget(fields));

        if (unit) |u| {
            const unit_fields = gtk.Box.new(.vertical, 4);
            ui.cardField(unit_fields, "Mount unit", u.name, false);
            if (u.where.len > 0) ui.cardField(unit_fields, "Mount point", u.where, false);
            if (u.options.len > 0) ui.cardField(unit_fields, "Options", u.options, false);
            ui.cardField(unit_fields, "State", ui.zFmt("{s} ({s})", .{ u.active_state, u.sub_state }), false);
            gtk.Box.append(box, ui.widget(unit_fields));

            const manage = gtk.Box.new(.horizontal, 6);
            const edit_btn = ui.button("Edit mount setup", null);
            self.connectDevice(edit_btn, di, &onEditClicked);
            gtk.Box.append(manage, ui.widget(edit_btn));
            const remove_btn = ui.button("Remove mount setup", "destructive-action");
            self.connectDevice(remove_btn, di, &onRemoveClicked);
            gtk.Box.append(manage, ui.widget(remove_btn));
            gtk.Box.append(box, ui.widget(manage));
        }

        const blocked_reason: ?[]const u8 = if (d.mounted())
            "Unmount the drive first"
        else if (d.read_only)
            "The drive is read-only"
        else
            null;

        const tools = gtk.Box.new(.horizontal, 6);

        const format_btn = ui.button("Format", "destructive-action");
        if (blocked_reason) |why| {
            ui.widget(format_btn).setSensitive(0);
            ui.widget(format_btn).setTooltipText(ui.z(why));
        } else {
            ui.widget(format_btn).setTooltipText(ui.z("Replace the filesystem on this drive. This destroys its contents."));
            self.connectDevice(format_btn, di, &onFormatClicked);
        }
        gtk.Box.append(tools, ui.widget(format_btn));

        if (d.isPartition()) {
            const resize_btn = ui.button("Resize", null);
            const window = if (blocked_reason == null)
                if (self.diskForDevice(&d)) |disk| blockops.resizeWindow(disk.*, d.path) else null
            else
                null;

            if (blocked_reason) |why| {
                ui.widget(resize_btn).setSensitive(0);
                ui.widget(resize_btn).setTooltipText(ui.z(why));
            } else if (window == null) {
                ui.widget(resize_btn).setSensitive(0);
                ui.widget(resize_btn).setTooltipText(ui.z("Pori cannot see this partition's disk layout"));
            } else if (window.?.max_size < blockops.mib) {
                ui.widget(resize_btn).setSensitive(0);
                ui.widget(resize_btn).setTooltipText(ui.z("No room to grow or shrink into"));
            } else {
                ui.widget(resize_btn).setTooltipText(ui.z("Grow or shrink this partition at its end, filesystem included"));
                self.connectDevice(resize_btn, di, &onResizeClicked);
            }
            gtk.Box.append(tools, ui.widget(resize_btn));

            const delete_btn = ui.button("Delete partition", "destructive-action");
            if (blocked_reason) |why| {
                ui.widget(delete_btn).setSensitive(0);
                ui.widget(delete_btn).setTooltipText(ui.z(why));
            } else {
                ui.widget(delete_btn).setTooltipText(ui.z("Remove this partition and leave its space unallocated"));
                self.connectDevice(delete_btn, di, &onDeletePartitionClicked);
            }
            gtk.Box.append(tools, ui.widget(delete_btn));
        }

        gtk.Box.append(box, ui.widget(tools));
    }

    fn connectDevice(self: *DrivesPage, btn: *gtk.Button, di: usize, handler: *const fn (*gtk.Button, *Action) callconv(.c) void) void {
        const act = self.arena.allocator().create(Action) catch return;
        act.* = .{ .page = self, .index = di };
        _ = gtk.Button.signals.clicked.connect(btn, *Action, handler, act, .{});
        self.trackAction(btn);
    }

    fn connectDisk(self: *DrivesPage, btn: *gtk.Button, disk_index: usize, handler: *const fn (*gtk.Button, *Action) callconv(.c) void) void {
        const act = self.arena.allocator().create(Action) catch return;
        act.* = .{ .page = self, .index = disk_index };
        _ = gtk.Button.signals.clicked.connect(btn, *Action, handler, act, .{});
        self.trackAction(btn);
    }

    fn connectUnit(self: *DrivesPage, btn: *gtk.Button, unit_index: usize, handler: *const fn (*gtk.Button, *Action) callconv(.c) void) void {
        const act = self.arena.allocator().create(Action) catch return;
        act.* = .{ .page = self, .index = unit_index };
        _ = gtk.Button.signals.clicked.connect(btn, *Action, handler, act, .{});
        self.trackAction(btn);
    }

    fn trackAction(self: *DrivesPage, btn: *gtk.Button) void {
        ui.widget(btn).setSensitive(@intFromBool(!self.busy));
        self.action_buttons.append(std.heap.page_allocator, btn) catch {};
    }

    fn updateActions(self: *DrivesPage) void {
        const sensitive = @intFromBool(!self.busy);
        for (self.action_buttons.items) |b| ui.widget(b).setSensitive(sensitive);
    }

    fn reporter(self: *DrivesPage) actions.Reporter {
        return .{ .setBusy = &onBusy, .report = &onOutcome, .ud = @ptrCast(self) };
    }

    fn wholeDiskDevice(self: *DrivesPage, disk: devices.Disk) ?usize {
        for (self.list, 0..) |d, i| {
            if (d.isPartition()) continue;
            if (std.mem.eql(u8, d.name, disk.name)) return i;
        }
        return null;
    }

    fn unitFor(self: *DrivesPage, d: devices.Device) ?*const units.MountUnit {
        for (self.unit_list) |*u| {
            if (u.matchesDevice(d)) return u;
        }
        return null;
    }

    fn deviceFor(self: *DrivesPage, u: units.MountUnit) ?*const devices.Device {
        for (self.list) |*d| {
            if (u.matchesDevice(d.*)) return d;
        }
        return null;
    }

    fn diskForDevice(self: *DrivesPage, d: *const devices.Device) ?*const devices.Disk {
        if (!d.isPartition()) return null;
        for (self.disks) |*disk| {
            if (std.mem.eql(u8, disk.name, d.parent)) return disk;
        }
        return null;
    }

    fn diskRegions(self: *DrivesPage, disk: devices.Disk) []const blockops.Region {
        if (!disk.hasTable()) return &.{};
        return blockops.freeRegions(self.arena.allocator(), disk) catch &.{};
    }

    fn regionChoices(self: *DrivesPage, regions: []const blockops.Region) []const dialogs.RegionChoice {
        const alloc = self.arena.allocator();
        const out = alloc.alloc(dialogs.RegionChoice, regions.len) catch return &.{};
        for (regions, 0..) |r, i| {
            var size_buf: [16]u8 = undefined;
            const size_text = ui.z(format.humanSize(&size_buf, r.size));
            out[i] = .{
                .label = regionLabel(r, size_text),
                .size_text = size_text,
                .offset = r.offset,
                .size = r.size,
            };
        }
        return out;
    }

    fn deviceAt(self: *DrivesPage, index: usize) ?*const devices.Device {
        if (index >= self.list.len) return null;
        return &self.list[index];
    }

    fn diskAt(self: *DrivesPage, index: usize) ?*const devices.Disk {
        if (index >= self.disks.len) return null;
        return &self.disks[index];
    }

    fn onRefresh(btn: *gtk.Button, self: *DrivesPage) callconv(.c) void {
        _ = btn;
        if (self.busy) return;
        self.refresh();
    }

    fn onBusy(ud: ?*anyopaque, busy: bool) void {
        const self: *DrivesPage = @ptrCast(@alignCast(ud.?));
        self.busy = busy;
        self.updateActions();
        ui.widget(self.refresh_btn).setSensitive(@intFromBool(!busy));
        if (busy) self.spinner.start() else self.spinner.stop();
        ui.widget(self.spinner).setVisible(@intFromBool(busy));
    }

    fn onOutcome(ud: ?*anyopaque, outcome: actions.Outcome) void {
        const self: *DrivesPage = @ptrCast(@alignCast(ud.?));
        self.refresh();
        const class: [:0]const u8 = if (outcome.ok)
            ui.z("success-label")
        else if (outcome.cancelled)
            ui.z("dim-label")
        else
            ui.z("error-label");
        ui.setStatus(self.banner, class, outcome.message);
        ui.widget(self.banner).setVisible(1);
    }

    fn onOpenClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        const d = self.deviceAt(act.index) orelse return;
        if (!d.mounted()) return;
        actions.openFolder(self.parent, d.mount_points[0]);
    }

    fn onMountClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        if (d.mounted() or self.unitFor(d.*) != null) return;
        actions.mount(self.parent, d, self.reporter());
    }

    fn onStartClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        if (d.mounted()) return;
        const u = self.unitFor(d.*) orelse return;
        actions.startMount(u, self.reporter());
    }

    fn onUnmountClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        if (!d.mounted()) return;
        const u = self.unitFor(d.*) orelse return;
        actions.unmount(self.parent, u, self.reporter());
    }

    fn onEditClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        const u = self.unitFor(d.*) orelse return;
        actions.edit(self.parent, u, self.reporter());
    }

    fn onRemoveClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        const u = self.unitFor(d.*) orelse return;
        actions.remove(self.parent, u, self.reporter());
    }

    fn onRemoveUnitClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        if (act.index >= self.unit_list.len) return;
        actions.remove(self.parent, &self.unit_list[act.index], self.reporter());
    }

    fn onFormatClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        if (d.mounted() or d.read_only) return;

        var size_buf: [16]u8 = undefined;
        actions.formatDevice(self.parent, .{
            .path = d.path,
            .name = d.name,
            .dev = d.dev,
            .size_text = format.humanSize(&size_buf, d.size),
            .contents = fsText(d.fs_type, d.label),
            .whole_disk = !d.isPartition(),
            .has_data = d.fs_type.len > 0,
            .extra_warning = if (self.unitFor(d.*) != null)
                "A Pori mount setup points at this drive's UUID, which the new filesystem replaces. " ++
                    "Remove the mount setup afterwards so it does not fail at boot."
            else
                "",
        }, self.reporter());
    }

    fn onFormatDiskClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const disk = self.diskAt(act.index) orelse return;
        if (disk.read_only or diskMounted(disk.*)) return;

        var size_buf: [16]u8 = undefined;
        actions.formatDevice(self.parent, .{
            .path = disk.path,
            .name = disk.name,
            .dev = disk.dev,
            .size_text = format.humanSize(&size_buf, disk.size),
            .contents = diskContents(disk.*),
            .whole_disk = true,
            .has_data = disk.fs_type.len > 0,
        }, self.reporter());
    }

    fn onSetupClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const disk = self.diskAt(act.index) orelse return;
        if (disk.read_only or diskMounted(disk.*) or disk.hasTable()) return;

        var size_buf: [16]u8 = undefined;
        actions.setupDisk(self.parent, .{
            .path = disk.path,
            .name = disk.name,
            .title = disk.title(),
            .size_text = format.humanSize(&size_buf, disk.size),
            .contents = diskContents(disk.*),
            .partition_count = disk.partitions.len,
            .empty = true,
        }, self.reporter());
    }

    fn onTableClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const disk = self.diskAt(act.index) orelse return;
        if (disk.read_only or diskMounted(disk.*) or disk.hasTable()) return;

        var size_buf: [16]u8 = undefined;
        actions.createPartitionTable(self.parent, .{
            .path = disk.path,
            .name = disk.name,
            .title = disk.title(),
            .size_text = format.humanSize(&size_buf, disk.size),
            .contents = diskContents(disk.*),
            .partition_count = disk.partitions.len,
            .empty = disk.fs_type.len == 0 and disk.partitions.len == 0,
        }, self.reporter());
    }

    fn onNewPartitionClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const disk = self.diskAt(act.index) orelse return;
        if (disk.read_only or !disk.hasTable()) return;

        const regions = self.diskRegions(disk.*);
        if (regions.len == 0) return;

        actions.createPartition(self.parent, .{
            .disk_path = disk.path,
            .disk_name = disk.name,
            .disk_title = disk.title(),
            .regions = self.regionChoices(regions),
        }, self.reporter());
    }

    fn onResizeClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        if (!d.isPartition() or d.mounted() or d.read_only) return;

        const disk = self.diskForDevice(d) orelse return;
        const window = blockops.resizeWindow(disk.*, d.path) orelse return;
        if (window.max_size < blockops.mib) return;

        actions.resizePartition(self.parent, .{
            .path = d.path,
            .name = d.name,
            .dev = d.dev,
            .window = window,
        }, self.reporter());
    }

    fn onDeletePartitionClicked(btn: *gtk.Button, act: *Action) callconv(.c) void {
        _ = btn;
        const self = act.page;
        if (self.busy) return;
        const d = self.deviceAt(act.index) orelse return;
        if (!d.isPartition() or d.mounted() or d.read_only) return;
        actions.deletePartition(self.parent, d.path, d.name, self.reporter());
    }
};

const Action = struct {
    page: *DrivesPage,
    index: usize,
};

const ScrollPos = struct {
    scroll: *gtk.ScrolledWindow,
    value: f64,
};

fn restoreScroll(pos: *ScrollPos) void {
    pos.scroll.getVadjustment().setValue(pos.value);
}

var watch_page: ?*DrivesPage = null;

fn onWatchChange() void {
    const self = watch_page orelse return;
    if (self.busy) return;
    self.refresh();
}

fn unitFields(u: *const units.MountUnit) *gtk.Widget {
    const fields = gtk.Box.new(.vertical, 4);
    if (u.what.len > 0) ui.cardField(fields, "Device", u.what, false);
    if (u.where.len > 0) ui.cardField(fields, "Mount point", u.where, false);
    if (u.fs_type.len > 0) ui.cardField(fields, "Type", u.fs_type, false);
    if (u.options.len > 0) ui.cardField(fields, "Options", u.options, false);
    ui.cardField(fields, "State", ui.zFmt("{s} ({s})", .{ u.active_state, u.sub_state }), false);
    return ui.widget(fields);
}

fn volumeTitle(d: devices.Device) []const u8 {
    if (d.label.len > 0) return d.label;
    if (d.isPartition()) return ui.zFmt("Partition {d}", .{d.partition_number});
    return d.name;
}

fn volumeMeta(d: devices.Device, managed: bool) []const u8 {
    var size_buf: [16]u8 = undefined;
    const size = format.humanSize(&size_buf, d.size);
    const ro: []const u8 = if (d.read_only) " · read-only" else "";

    if (d.fs_type.len == 0) return ui.zFmt("{s} · empty{s}", .{ size, ro });
    if (d.mounted()) {
        const where = shortPath(d.mount_points[0]);
        if (managed) return ui.zFmt("{s} · {s} · at {s}{s}", .{ size, d.fs_type, where, ro });
        return ui.zFmt("{s} · {s} · at {s} · mounted by the system{s}", .{ size, d.fs_type, where, ro });
    }
    if (managed) return ui.zFmt("{s} · {s} · ready to mount{s}", .{ size, d.fs_type, ro });
    return ui.zFmt("{s} · {s} · not mounted{s}", .{ size, d.fs_type, ro });
}

fn shortPath(path: []const u8) []const u8 {
    return shortenPath(path, env.get("HOME"));
}

fn shortenPath(path: []const u8, home: ?[]const u8) []const u8 {
    const h = home orelse return path;
    if (h.len == 0 or !std.mem.startsWith(u8, path, h)) return path;
    if (path.len == h.len) return "~";
    if (path[h.len] != '/') return path;
    return ui.zFmt("~{s}", .{path[h.len..]});
}

fn tableWord(table_type: []const u8) []const u8 {
    if (std.mem.eql(u8, table_type, "gpt")) return "GPT";
    if (std.mem.eql(u8, table_type, "dos")) return "MBR";
    if (table_type.len == 0) return "none";
    return table_type;
}

fn diskMounted(disk: devices.Disk) bool {
    if (disk.mounted()) return true;
    for (disk.partitions) |p| {
        if (p.mounted()) return true;
    }
    return false;
}

fn diskContents(disk: devices.Disk) []const u8 {
    if (disk.fs_type.len > 0) return fsText(disk.fs_type, disk.label);
    if (!disk.hasTable()) return "no filesystem";
    return ui.zFmt("{s} · {d} partition(s)", .{ tableWord(disk.table_type), disk.partitions.len });
}

fn regionLabel(r: blockops.Region, size_text: []const u8) []const u8 {
    if (r.before.len == 0 and r.after.len == 0) return ui.zFmt("{s} of free space", .{size_text});
    if (r.before.len == 0) return ui.zFmt("{s} before {s}", .{ size_text, r.after });
    if (r.after.len == 0) return ui.zFmt("{s} after {s}", .{ size_text, r.before });
    return ui.zFmt("{s} between {s} and {s}", .{ size_text, r.before, r.after });
}

fn fsText(fs_type: []const u8, label: []const u8) []const u8 {
    if (fs_type.len == 0) return "unformatted";
    if (label.len == 0) return fs_type;
    return ui.zFmt("{s} · {s}", .{ fs_type, label });
}

fn fsLabel(d: devices.Device) []const u8 {
    if (d.fs_type.len == 0) return "none";
    if (d.fs_version.len == 0) return d.fs_type;
    return ui.zFmt("{s} {s}", .{ d.fs_type, d.fs_version });
}

fn testDisk(
    table_type: []const u8,
    fs_type: []const u8,
    partitions: []const devices.DiskPartition,
) devices.Disk {
    return .{
        .path = "/p",
        .name = "sdb",
        .dev = "/dev/sdb",
        .model = "Test disk",
        .vendor = "",
        .serial = "",
        .size = 1000,
        .read_only = false,
        .table_type = table_type,
        .fs_type = fs_type,
        .label = "",
        .mount_points = &.{},
        .partitions = partitions,
    };
}

test "diskMounted follows any mounted partition" {
    const mounted_part = [_]devices.DiskPartition{
        .{ .path = "/p1", .name = "sdb1", .number = 1, .offset = 0, .size = 1, .fs_type = "", .label = "", .mount_points = &.{"/mnt/x"} },
    };
    try std.testing.expect(diskMounted(testDisk("gpt", "", &mounted_part)));
    try std.testing.expect(!diskMounted(testDisk("gpt", "", &.{})));
}

test "shortenPath abbreviates the home directory" {
    try std.testing.expectEqualStrings("~/mnt/games", shortenPath("/home/caro/mnt/games", "/home/caro"));
    try std.testing.expectEqualStrings("~", shortenPath("/home/caro", "/home/caro"));
    try std.testing.expectEqualStrings("/home/carol/mnt", shortenPath("/home/carol/mnt", "/home/caro"));
    try std.testing.expectEqualStrings("/mnt/games", shortenPath("/mnt/games", "/home/caro"));
    try std.testing.expectEqualStrings("/mnt/games", shortenPath("/mnt/games", null));
    try std.testing.expectEqualStrings("/mnt/games", shortenPath("/mnt/games", ""));
}

test "tableWord spells out the two table types and passes others through" {
    try std.testing.expectEqualStrings("GPT", tableWord("gpt"));
    try std.testing.expectEqualStrings("MBR", tableWord("dos"));
    try std.testing.expectEqualStrings("none", tableWord(""));
    try std.testing.expectEqualStrings("pmbr", tableWord("pmbr"));
}
