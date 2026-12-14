const std = @import("std");
const sysutil = @import("sysutil.zig");
const Pori = @import("Pori");
const gtk = Pori.gtk;
const gdk = Pori.gdk;
const glib = Pori.glib;
const gobject = Pori.gobject;
pub const pearl = @import("pearl");

var pearl_style: ?pearl.Style = null;

pub fn pearlInit(display: *gdk.Display) void {
    pearl.init();
    gtk.IconTheme.getForDisplay(display).addResourcePath("/org/libpearl/icons");
    pearl_style = pearl.Style.init(display);
}

pub fn pearlApply(w: *gtk.Widget) void {
    if (pearl_style) |*s| s.apply(w);
}

pub fn pearlSetLight(light: bool) void {
    if (pearl_style) |*s| {
        if (light) {
            s.setPalette("pearl-light", pearl.theme.light);
        } else {
            s.setPalette("pearl-dark", pearl.theme.dark);
        }
    }
}

pub fn as(comptime T: type, x: anytype) *T {
    return gobject.ext.as(T, x);
}

pub fn widget(x: anytype) *gtk.Widget {
    return as(gtk.Widget, x);
}

pub fn editable(x: anytype) *gtk.Editable {
    return as(gtk.Editable, x);
}

var scratch_arena: ?*std.heap.ArenaAllocator = null;

fn scratchAlloc() std.mem.Allocator {
    if (scratch_arena == null) {
        const a = std.heap.page_allocator.create(std.heap.ArenaAllocator) catch unreachable;
        a.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        scratch_arena = a;
    }
    return scratch_arena.?.allocator();
}

pub fn z(s: []const u8) [:0]const u8 {
    return sysutil.dupeZ(scratchAlloc(), s) catch "";
}

pub fn zFmt(comptime fmt_str: []const u8, args: anytype) [:0]const u8 {
    const alloc = scratchAlloc();
    const s = std.fmt.allocPrint(alloc, fmt_str, args) catch "";
    return sysutil.dupeZ(alloc, s) catch "";
}

pub fn idle(comptime T: type, comptime f: fn (*T) void, data: *T) void {
    const S = struct {
        fn callback(ud: ?*anyopaque) callconv(.c) c_int {
            f(@ptrCast(@alignCast(ud.?)));
            return 0;
        }
    };
    _ = glib.idleAdd(&S.callback, data);
}

pub fn spawnJob(comptime T: type, comptime f: fn (*T) void, data: *T) !void {
    const S = struct {
        fn entry(d: *T) void {
            f(d);
        }
    };
    _ = try std.Thread.spawn(.{}, S.entry, .{data});
}

pub fn cardField(box: *gtk.Box, name: []const u8, value: []const u8, bold: bool) void {
    const row = gtk.Box.new(.horizontal, 4);

    const name_label = gtk.Label.new(z(name));
    name_label.setXalign(0);
    widget(name_label).addCssClass(z("pearl-secondary"));
    name_label.as(gtk.Widget).setSizeRequest(84, -1);

    const value_label = gtk.Label.new(z(value));
    value_label.setXalign(0);
    value_label.as(gtk.Widget).setHexpand(1);
    value_label.setEllipsize(.end);
    value_label.as(gtk.Widget).setTooltipText(z(value));
    if (bold) widget(value_label).addCssClass(z("pearl-section-title"));

    gtk.Box.append(row, widget(name_label));
    gtk.Box.append(row, widget(value_label));
    gtk.Box.append(box, widget(row));
}

pub fn refreshButton() *gtk.Button {
    return pearl.widgets.iconButton(z("view-refresh-symbolic"), z("Refresh"));
}

pub fn statusLabel() *gtk.Label {
    const label = gtk.Label.new(z(""));
    widget(label).addCssClass(z("pearl-secondary"));
    return label;
}

pub fn scrolled(child: *gtk.Widget) *gtk.ScrolledWindow {
    const sw = gtk.ScrolledWindow.new();
    const w = widget(sw);
    w.setHexpand(1);
    w.setVexpand(1);
    sw.setPolicy(.automatic, .automatic);
    sw.setChild(child);
    return sw;
}

pub fn clearBox(box: *gtk.Box) void {
    const w = widget(box);
    while (w.getFirstChild()) |child| box.remove(child);
}

pub fn button(label: []const u8, css_class: ?[]const u8) *gtk.Button {
    const btn = gtk.Button.newWithLabel(z(label));
    if (css_class) |c| widget(btn).addCssClass(z(c));
    return btn;
}

pub fn sectionLabel(text: []const u8) *gtk.Label {
    const label = gtk.Label.new(z(text));
    widget(label).addCssClass(z("pearl-section-title"));
    label.setXalign(0);
    return label;
}

pub fn dimLabel(text: []const u8) *gtk.Label {
    return pearl.widgets.label(z(text), "pearl-secondary");
}

pub fn headingLabel(text: []const u8, css_class: []const u8) *gtk.Label {
    const label = gtk.Label.new(z(text));
    widget(label).addCssClass(z(css_class));
    label.setXalign(0);
    label.setEllipsize(.end);
    return label;
}

pub fn statusDot(mounted: bool) *gtk.Widget {
    const d = gtk.Label.new(z(""));
    widget(d).addCssClass(z("pearl-status-dot"));
    widget(d).addCssClass(z(if (mounted) "pearl-status-ok" else "pearl-status-pending"));
    widget(d).setValign(.center);
    return widget(d);
}

pub fn card() *gtk.Box {
    return pearl.widgets.card();
}

pub fn expander(label: []const u8) *gtk.Expander {
    return pearl.widgets.expander(z(label));
}
