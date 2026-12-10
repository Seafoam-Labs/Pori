const std = @import("std");

pub const Input = union(enum) {
    up,
    down,
    left,
    right,
    enter,
    esc,
    tab,
    backspace,
    char: u8,
};

pub const FieldKind = enum { text, choice, check, note };

pub const Field = struct {
    label: []const u8,
    kind: FieldKind,
    help: []const u8 = "",
    placeholder: []const u8 = "",
    buf: [512]u8 = undefined,
    len: usize = 0,
    choices: []const []const u8 = &.{},
    choice: usize = 0,
    checked: bool = false,

    pub fn text(self: *const Field) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn setText(self: *Field, s: []const u8) void {
        const n = @min(s.len, self.buf.len);
        @memcpy(self.buf[0..n], s[0..n]);
        self.len = n;
    }

    pub fn chosen(self: *const Field) []const u8 {
        if (self.choice < self.choices.len) return self.choices[self.choice];
        return "";
    }
};

pub const Form = struct {
    title: []const u8,
    warning: []const u8 = "",
    danger: bool = false,
    fields: []Field,
    focus: usize = 0,
    submit_label: []const u8 = "OK",
    error_msg: []const u8 = "",
    on_submit: *const fn (*Form) bool,
    ud: ?*anyopaque = null,

    pub fn cancelIndex(self: *const Form) usize {
        return self.fields.len;
    }
    pub fn submitIndex(self: *const Form) usize {
        return self.fields.len + 1;
    }

    fn focusable(self: *const Form, i: usize) bool {
        if (i >= self.fields.len) return true;
        return self.fields[i].kind != .note;
    }

    fn moveFocus(self: *Form, dir: i32) void {
        const count = self.fields.len + 2;
        var i = self.focus;
        var steps: usize = 0;
        while (steps < count) : (steps += 1) {
            if (dir > 0) {
                i = (i + 1) % count;
            } else {
                i = if (i == 0) count - 1 else i - 1;
            }
            if (self.focusable(i)) {
                self.focus = i;
                return;
            }
        }
    }

    pub const Result = enum { none, cancel, submit };

    pub fn handleKey(self: *Form, inp: Input) Result {
        self.error_msg = "";
        switch (inp) {
            .esc => return .cancel,
            .up => self.moveFocus(-1),
            .down, .tab => self.moveFocus(1),
            .left => {
                if (self.focus < self.fields.len and self.fields[self.focus].kind == .choice) {
                    const f = &self.fields[self.focus];
                    if (f.choices.len > 0) f.choice = if (f.choice == 0) f.choices.len - 1 else f.choice - 1;
                }
            },
            .right => {
                if (self.focus < self.fields.len and self.fields[self.focus].kind == .choice) {
                    const f = &self.fields[self.focus];
                    if (f.choices.len > 0) f.choice = (f.choice + 1) % f.choices.len;
                }
            },
            .enter => {
                if (self.focus == self.cancelIndex()) return .cancel;
                if (self.focus == self.submitIndex()) return .submit;
                if (self.focus < self.fields.len) {
                    const f = &self.fields[self.focus];
                    switch (f.kind) {
                        .check => f.checked = !f.checked,
                        .choice => if (f.choices.len > 0) {
                            f.choice = (f.choice + 1) % f.choices.len;
                        },
                        else => {},
                    }
                }
            },
            .backspace => {
                if (self.focus < self.fields.len and self.fields[self.focus].kind == .text) {
                    const f = &self.fields[self.focus];
                    if (f.len > 0) f.len -= 1;
                }
            },
            .char => |c| {
                const editing_text = self.focus < self.fields.len and self.fields[self.focus].kind == .text;
                if (!editing_text) {
                    if (c == 'j') {
                        self.moveFocus(1);
                        return .none;
                    }
                    if (c == 'k') {
                        self.moveFocus(-1);
                        return .none;
                    }
                }
                if (self.focus < self.fields.len) {
                    const f = &self.fields[self.focus];
                    switch (f.kind) {
                        .text => {
                            if (c >= 0x20 and c < 0x7f and f.len < f.buf.len) {
                                f.buf[f.len] = c;
                                f.len += 1;
                            }
                        },
                        .check => {
                            if (c == ' ') f.checked = !f.checked;
                        },
                        .choice => {
                            if (c == ' ' and f.choices.len > 0) f.choice = (f.choice + 1) % f.choices.len;
                        },
                        else => {},
                    }
                }
            },
        }
        return .none;
    }

    pub fn render(self: *const Form, alloc: std.mem.Allocator, buf: *std.ArrayList(u8), width: u16, height: u16) void {
        const w: usize = width;
        buf.appendSlice(alloc, "\x1b[2J\x1b[H") catch return;
        appendLine(alloc, buf, std.fmt.allocPrint(alloc, "\x1b[1m{s}\x1b[0m", .{self.title}) catch "", w);
        if (self.warning.len > 0) {
            const color = if (self.danger) "\x1b[33m" else "\x1b[2m";
            appendWrapped(alloc, buf, self.warning, color, "\x1b[0m", w);
        }
        buf.appendSlice(alloc, "\n") catch return;

        for (self.fields, 0..) |*f, i| {
            const focused = i == self.focus;
            const marker = if (focused) "\x1b[36m>\x1b[0m " else "  ";
            switch (f.kind) {
                .note => appendWrapped(alloc, buf, f.label, "\x1b[2m", "\x1b[0m", w),
                .text => {
                    const shown = if (f.len > 0) f.text() else f.placeholder;
                    const dim = f.len == 0;
                    const line = std.fmt.allocPrint(alloc, "{s}{s}: {s}{s}{s}{s}", .{
                        marker,
                        f.label,
                        if (dim) "\x1b[2m" else "",
                        shown,
                        if (focused) "\x1b[7m \x1b[0m" else "",
                        if (dim) "\x1b[0m" else "",
                    }) catch continue;
                    appendLine(alloc, buf, line, w);
                },
                .choice => {
                    const line = std.fmt.allocPrint(alloc, "{s}{s}: \x1b[36m<\x1b[0m {s} \x1b[36m>\x1b[0m", .{
                        marker, f.label, f.chosen(),
                    }) catch continue;
                    appendLine(alloc, buf, line, w);
                },
                .check => {
                    const line = std.fmt.allocPrint(alloc, "{s}[{s}] {s}", .{
                        marker, if (f.checked) "x" else " ", f.label,
                    }) catch continue;
                    appendLine(alloc, buf, line, w);
                },
            }
            if (f.help.len > 0 and f.kind != .note) {
                appendWrapped(alloc, buf, f.help, "    \x1b[2m", "\x1b[0m", w);
            }
        }

        const cancel_sel = self.focus == self.cancelIndex();
        const submit_sel = self.focus == self.submitIndex();
        const buttons = std.fmt.allocPrint(alloc, "\n  {s}[ Cancel ]{s}   {s}[ {s} ]{s}", .{
            if (cancel_sel) "\x1b[7m" else "",
            if (cancel_sel) "\x1b[0m" else "",
            if (submit_sel) (if (self.danger) "\x1b[7;31m" else "\x1b[7;32m") else "",
            self.submit_label,
            if (submit_sel) "\x1b[0m" else "",
        }) catch return;
        appendLine(alloc, buf, buttons, w);

        if (self.error_msg.len > 0) {
            appendWrapped(alloc, buf, self.error_msg, "\x1b[31m", "\x1b[0m", w);
        }

        const footer = std.fmt.allocPrint(
            alloc,
            "\x1b[{d};1H\x1b[2K\x1b[2mup/down: move · space/enter: change · enter on button: confirm · esc: cancel\x1b[0m",
            .{height},
        ) catch return;
        buf.appendSlice(alloc, footer) catch return;
    }
};

pub const MenuItem = struct {
    label: []const u8,
    id: usize = 0,
    enabled: bool = true,
    why: []const u8 = "",
};

pub const Menu = struct {
    title: []const u8,
    items: []MenuItem,
    sel: usize = 0,
    on_pick: *const fn (*Menu, usize) void,
    ud: ?*anyopaque = null,

    pub const Result = union(enum) { none, cancel, pick: usize };

    pub fn handleKey(self: *Menu, inp: Input) Result {
        switch (inp) {
            .esc => return .cancel,
            .up => self.sel -|= 1,
            .down, .tab => if (self.sel + 1 < self.items.len) {
                self.sel += 1;
            },
            .enter => {
                if (self.sel < self.items.len and self.items[self.sel].enabled) {
                    return .{ .pick = self.items[self.sel].id };
                }
            },
            .char => |c| {
                if (c == 'j' and self.sel + 1 < self.items.len) self.sel += 1;
                if (c == 'k') self.sel -|= 1;
            },
            else => {},
        }
        return .none;
    }

    pub fn render(self: *const Menu, alloc: std.mem.Allocator, buf: *std.ArrayList(u8), width: u16, height: u16) void {
        const w: usize = width;
        buf.appendSlice(alloc, "\x1b[2J\x1b[H") catch return;
        appendLine(alloc, buf, std.fmt.allocPrint(alloc, "\x1b[1m{s}\x1b[0m\n", .{self.title}) catch "", w);
        for (self.items, 0..) |item, i| {
            const selected = i == self.sel;
            const line = std.fmt.allocPrint(alloc, "{s}{s}{s}{s}{s}", .{
                if (selected) "\x1b[7m" else "",
                if (selected) "> " else "  ",
                item.label,
                if (!item.enabled and item.why.len > 0) std.fmt.allocPrint(alloc, "  ({s})", .{item.why}) catch "" else "",
                if (selected) "\x1b[0m" else "",
            }) catch continue;
            appendLine(alloc, buf, line, w);
        }
        const footer = std.fmt.allocPrint(
            alloc,
            "\x1b[{d};1H\x1b[2K\x1b[2mup/down: move · enter: select · esc: back\x1b[0m",
            .{height},
        ) catch return;
        buf.appendSlice(alloc, footer) catch return;
    }
};

fn appendLine(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), line: []const u8, width: usize) void {
    _ = width;
    buf.appendSlice(alloc, line) catch return;
    buf.append(alloc, '\n') catch return;
}

fn appendWrapped(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8, prefix: []const u8, suffix: []const u8, width: usize) void {
    const usable = width -| 4;
    if (usable == 0) return;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |para| {
        var rest = para;
        while (rest.len > usable) {
            var cut = usable;
            while (cut > 0 and rest[cut] != ' ') cut -= 1;
            if (cut == 0) cut = usable;
            const line = std.fmt.allocPrint(alloc, "{s}{s}{s}\n", .{ prefix, rest[0..cut], suffix }) catch return;
            buf.appendSlice(alloc, line) catch return;
            rest = std.mem.trimStart(u8, rest[cut..], " ");
        }
        const line = std.fmt.allocPrint(alloc, "{s}{s}{s}\n", .{ prefix, rest, suffix }) catch return;
        buf.appendSlice(alloc, line) catch return;
    }
}
