const std = @import("std");
const core = @import("pori-core");
const form = @import("form.zig");

const devices = core.devices;
const units = core.units;
const ops = core.ops;
const format = core.format;
const env = core.env;

pub const RowKind = enum { disk, device, unit };

pub const Row = struct {
    title: []const u8,
    meta: []const u8 = "",
    mounted: bool = false,
    indent: bool = false,
    header: bool = false,
    kind: ?RowKind = null,
    index: usize = 0,
};

pub const Mode = union(enum) {
    list,
    menu: *form.Menu,
    form: *form.Form,
};

pub const StatusClass = enum { none, ok, err, dim };

pub const App = struct {
    data_arena: std.heap.ArenaAllocator,
    disks: []const devices.Disk = &.{},
    devices: []const devices.Device = &.{},
    unit_list: []const units.MountUnit = &.{},
    rows: []const Row = &.{},
    sel: usize = 0,
    view_start: usize = 0,
    mode: Mode = .list,
    ui_arena: std.heap.ArenaAllocator,
    busy: bool = false,
    status: []const u8 = "",
    status_class: StatusClass = .none,
    pending_refresh: bool = false,

    pub fn init() App {
        return .{
            .data_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
            .ui_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        };
    }

    pub fn refresh(self: *App) void {
        self.data_arena.deinit();
        self.data_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        self.loadRows();
        if (self.rows.len == 0) {
            self.sel = 0;
        } else if (self.sel >= self.rows.len) {
            self.sel = self.rows.len - 1;
        }
    }

    fn loadRows(self: *App) void {
        const alloc = self.data_arena.allocator();
        var rows: std.ArrayList(Row) = .empty;

        const empty: devices.Snapshot = .{ .disks = &.{}, .devices = &.{} };
        const snap = devices.snapshot(alloc) catch empty;
        self.disks = snap.disks;
        self.devices = snap.devices;
        self.unit_list = units.listManaged(alloc) catch &.{};

        const covered = alloc.alloc(bool, self.devices.len) catch unreachable;
        @memset(covered, false);

        for (self.disks, 0..) |disk, i| {
            var size_buf: [16]u8 = undefined;
            rows.append(alloc, .{
                .title = disk.title(),
                .meta = std.fmt.allocPrint(alloc, "{s} disk", .{format.humanSize(&size_buf, disk.size)}) catch "",
                .header = true,
                .kind = .disk,
                .index = i,
            }) catch {};

            for (self.devices, 0..) |d, di| {
                const belongs = std.mem.eql(u8, d.name, disk.name) or std.mem.eql(u8, d.parent, disk.name);
                if (!belongs) continue;
                covered[di] = true;
                var row = deviceRow(alloc, d);
                row.kind = .device;
                row.index = di;
                rows.append(alloc, row) catch {};
            }
        }

        var others = false;
        for (covered, 0..) |done, di| {
            if (done) continue;
            if (!others) {
                rows.append(alloc, .{ .title = "Other volumes", .header = true }) catch {};
                others = true;
            }
            var row = deviceRow(alloc, self.devices[di]);
            row.kind = .device;
            row.index = di;
            rows.append(alloc, row) catch {};
        }

        var offline = false;
        for (self.unit_list, 0..) |u, j| {
            if (self.deviceFor(u) != null) continue;
            if (!offline) {
                rows.append(alloc, .{ .title = "Not connected", .header = true }) catch {};
                offline = true;
            }
            const title = if (u.description.len > 0) u.description else if (u.where.len > 0) u.where else u.name;
            const meta = if (u.where.len > 0)
                std.fmt.allocPrint(alloc, "saved setup · will mount at {s}", .{shortPath(u.where)}) catch ""
            else
                "saved setup";
            rows.append(alloc, .{ .title = title, .meta = meta, .indent = true, .kind = .unit, .index = j }) catch {};
        }

        self.rows = rows.items;
    }

    pub fn unitFor(self: *App, d: devices.Device) ?*const units.MountUnit {
        for (self.unit_list) |*u| {
            if (u.matchesDevice(d)) return u;
        }
        return null;
    }

    pub fn deviceFor(self: *App, u: units.MountUnit) ?*const devices.Device {
        for (self.devices) |*d| {
            if (u.matchesDevice(d.*)) return d;
        }
        return null;
    }

    pub fn diskForDevice(self: *App, d: devices.Device) ?*const devices.Disk {
        if (!d.isPartition()) return null;
        for (self.disks) |*disk| {
            if (std.mem.eql(u8, disk.name, d.parent)) return disk;
        }
        return null;
    }

    pub fn overlayAlloc(self: *App) std.mem.Allocator {
        self.ui_arena.deinit();
        self.ui_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        return self.ui_arena.allocator();
    }

    // Allocate in the current overlay without resetting it (for nested builders
    // whose caller already owns data in this arena).
    pub fn overlayKeep(self: *App) std.mem.Allocator {
        return self.ui_arena.allocator();
    }

    pub fn closeOverlay(self: *App) void {
        self.ui_arena.deinit();
        self.ui_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        self.mode = .list;
        if (self.pending_refresh) {
            self.pending_refresh = false;
            self.refresh();
        }
    }
};

pub var app: App = undefined;

fn deviceRow(alloc: std.mem.Allocator, d: devices.Device) Row {
    var size_buf: [16]u8 = undefined;
    const size = format.humanSize(&size_buf, d.size);
    const title = if (d.label.len > 0)
        d.label
    else if (d.isPartition())
        std.fmt.allocPrint(alloc, "Partition {d}", .{d.partition_number}) catch d.name
    else
        d.name;

    const meta = if (d.fs_type.len == 0)
        std.fmt.allocPrint(alloc, "{s} · empty", .{size}) catch ""
    else if (d.mounted())
        std.fmt.allocPrint(alloc, "{s} · {s} · at {s}", .{ size, d.fs_type, shortPath(d.mount_points[0]) }) catch ""
    else
        std.fmt.allocPrint(alloc, "{s} · {s} · not mounted", .{ size, d.fs_type }) catch "";

    return .{ .title = title, .meta = meta, .mounted = d.mounted(), .indent = true };
}

pub fn shortPath(path: []const u8) []const u8 {
    const home = env.get("HOME") orelse return path;
    if (home.len == 0 or !std.mem.startsWith(u8, path, home)) return path;
    if (path.len == home.len) return "~";
    if (path[home.len] != '/') return path;
    return std.fmt.allocPrint(std.heap.page_allocator, "~{s}", .{path[home.len..]}) catch path;
}

// --- cross-thread event plumbing -------------------------------------------

pub const Event = union(enum) {
    finish: *ops.Op,
    refresh,
};

var queue: std.ArrayList(Event) = .empty;
var queue_mutex: std.atomic.Mutex = .unlocked;
pub var wake_read: std.posix.fd_t = -1;
var wake_write: std.posix.fd_t = -1;

fn lockQueue() void {
    while (!queue_mutex.tryLock()) std.Thread.yield() catch {};
}

pub fn initWake() void {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.pipe2(&fds, .{});
    if (@as(isize, @bitCast(rc)) != 0) return;
    wake_read = fds[0];
    wake_write = fds[1];
}

pub fn pushEvent(ev: Event) void {
    lockQueue();
    queue.append(std.heap.page_allocator, ev) catch {};
    queue_mutex.unlock();
    if (wake_write >= 0) {
        var b = [_]u8{1};
        _ = std.os.linux.write(wake_write, &b, 1);
    }
}

pub fn popEvent() ?Event {
    lockQueue();
    defer queue_mutex.unlock();
    if (queue.items.len == 0) return null;
    return queue.orderedRemove(0);
}

pub fn postToTui(_: ?*anyopaque, op: *ops.Op) void {
    pushEvent(.{ .finish = op });
}

pub fn submit(req: ops.Request) void {
    ops.submit(reporter(), req, .{ .func = &postToTui });
}

fn setBusy(_: ?*anyopaque, busy: bool) void {
    app.busy = busy;
}

fn report(_: ?*anyopaque, outcome: ops.Outcome) void {
    app.status = outcome.message;
    app.status_class = if (outcome.ok) .ok else if (outcome.cancelled) .dim else .err;
    app.refresh();
}

pub fn reporter() ops.Reporter {
    return .{ .setBusy = &setBusy, .report = &report, .ud = null };
}

// --- live updates -----------------------------------------------------------

fn onWatch() void {
    pushEvent(.refresh);
}

fn watchThreadMain() void {
    core.watch.start(&onWatch);
    const loop = core.glib.MainLoop.new(null, 0);
    loop.run();
}

pub fn startWatch() void {
    _ = std.Thread.spawn(.{}, watchThreadMain, .{}) catch {};
}

// --- polkit -----------------------------------------------------------------

// In a graphical session the desktop's polkit agent answers pkexec. On a bare
// TTY/SSH there is none, so register a text agent for this process.
extern "c" fn fork() c_int;
extern "c" fn setsid() c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub fn ensurePolkitAgent() void {
    if (env.get("DISPLAY") != null or env.get("WAYLAND_DISPLAY") != null) return;
    var buf: [32:0]u8 = undefined;
    const pid = std.fmt.bufPrint(&buf, "{d}", .{std.os.linux.getpid()}) catch return;
    buf[pid.len] = 0;
    const pid_z: [*:0]const u8 = @ptrCast(&buf);
    const argv = [_:null]?[*:0]const u8{ "pkttyagent", "--process", pid_z, null };
    const child = fork();
    if (child == 0) {
        _ = setsid();
        _ = execvp("pkttyagent", &argv);
        std.os.linux.exit(1);
    }
}
