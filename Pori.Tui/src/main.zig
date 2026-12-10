const std = @import("std");
const core = @import("pori-core");
const form = @import("form.zig");
const app = @import("app.zig");
const flows = @import("flows.zig");

extern "c" fn isatty(fd: c_int) c_int;

fn out(bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n: isize = @bitCast(std.os.linux.write(std.posix.STDOUT_FILENO, bytes[off..].ptr, bytes.len - off));
        if (n <= 0) return;
        off += @intCast(n);
    }
}

pub fn main() !void {
    if (isatty(std.posix.STDIN_FILENO) == 0) {
        std.debug.print("pori-tui needs an interactive terminal\n", .{});
        return;
    }

    const orig = try std.posix.tcgetattr(std.posix.STDIN_FILENO);
    var raw = orig;
    raw.lflag.ISIG = false;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.IXON = false;
    raw.iflag.ICRNL = false;
    raw.iflag.BRKINT = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.cc[@backingInt(std.os.linux.V.MIN)] = 1;
    raw.cc[@backingInt(std.os.linux.V.TIME)] = 0;
    try std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, raw);
    defer std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, orig) catch {};

    out("\x1b[?1049h\x1b[?25l");
    defer out("\x1b[?25h\x1b[?1049l");

    app.app = app.App.init();
    app.initWake();
    app.ensurePolkitAgent();
    app.app.refresh();
    app.startWatch();
    defer app.app.data_arena.deinit();

    while (true) {
        const size = termSize();
        render(size.col, size.row);

        var fds = [_]std.posix.pollfd{
            .{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = app.wake_read, .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = std.posix.poll(&fds, -1) catch continue;

        if (fds[1].revents & std.posix.POLL.IN != 0) {
            var drain: [64]u8 = undefined;
            _ = std.os.linux.read(app.wake_read, &drain, drain.len);
            while (app.popEvent()) |ev| {
                switch (ev) {
                    .finish => |op| core.ops.finish(op),
                    .refresh => {
                        if (app.app.mode == .list) {
                            app.app.refresh();
                        } else {
                            app.app.pending_refresh = true;
                        }
                    },
                }
            }
        }

        if (fds[0].revents & std.posix.POLL.IN != 0) {
            while (true) {
                const inp = readInput() orelse return;
                if (!handleInput(inp)) return;
                render(size.col, size.row);
                if (pendingAvailable() == 0) break;
            }
        }
    }
}

fn handleInput(inp: form.Input) bool {
    switch (app.app.mode) {
        .list => switch (inp) {
            .up => app.app.sel -|= 1,
            .down => {
                if (app.app.sel + 1 < app.app.rows.len) app.app.sel += 1;
            },
            .enter => {
                if (!app.app.busy and app.app.sel < app.app.rows.len) {
                    flows.openRowMenu(app.app.rows[app.app.sel]);
                }
            },
            .char => |c| {
                if (c == 'q') return false;
                if (c == 'j' and app.app.sel + 1 < app.app.rows.len) app.app.sel += 1;
                if (c == 'k') app.app.sel -|= 1;
                if (c == 'r' and !app.app.busy) app.app.refresh();
            },
            else => {},
        },
        .menu => |m| switch (m.handleKey(inp)) {
            .none => {},
            .cancel => app.app.closeOverlay(),
            .pick => |id| m.on_pick(m, id),
        },
        .form => |f| switch (f.handleKey(inp)) {
            .none => {},
            .cancel => app.app.closeOverlay(),
            .submit => {
                _ = f.on_submit(f);
            },
        },
    }
    return true;
}

var pend: [32]u8 = undefined;
var pend_len: usize = 0;
var pend_pos: usize = 0;

fn pendingAvailable() usize {
    return pend_len - pend_pos;
}

fn readInput() ?form.Input {
    if (pend_pos >= pend_len) {
        const n: isize = @bitCast(std.os.linux.read(std.posix.STDIN_FILENO, &pend, pend.len));
        if (n <= 0) return null;
        pend_len = @intCast(n);
        pend_pos = 0;
    }
    const c = pend[pend_pos];
    if (c == 0x1b) {
        // An arrow key arrives as ESC [ A (or ESC O A). If the read split the
        // sequence, wait briefly for the rest instead of treating it as Esc.
        if (pend_len - pend_pos < 3 and pend_len < pend.len) {
            var pfd = [_]std.posix.pollfd{
                .{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 },
            };
            const ready = std.posix.poll(&pfd, 50) catch 0;
            if (ready > 0 and pfd[0].revents & std.posix.POLL.IN != 0) {
                const n: isize = @bitCast(std.os.linux.read(std.posix.STDIN_FILENO, pend[pend_len..].ptr, pend.len - pend_len));
                if (n > 0) pend_len += @intCast(n);
            }
        }
        if (pend_len - pend_pos >= 3 and (pend[pend_pos + 1] == '[' or pend[pend_pos + 1] == 'O')) {
            const d = pend[pend_pos + 2];
            pend_pos += 3;
            return switch (d) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                else => .{ .char = 0 },
            };
        }
        pend_pos += 1;
        return .esc;
    }
    pend_pos += 1;
    return switch (c) {
        '\r', '\n' => .enter,
        '\t' => .tab,
        0x7f, 0x08 => .backspace,
        3 => null,
        else => .{ .char = c },
    };
}

const TermSize = struct { row: u16, col: u16 };

fn termSize() TermSize {
    const Winsize = extern struct { row: u16, col: u16, xpixel: u16, ypixel: u16 };
    var ws: Winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    _ = std.os.linux.ioctl(std.posix.STDOUT_FILENO, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws));
    return .{ .row = @max(ws.row, 8), .col = @max(ws.col, 40) };
}

fn render(width: u16, height: u16) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var buf: std.ArrayList(u8) = .empty;

    switch (app.app.mode) {
        .list => renderList(alloc, &buf, width, height),
        .menu => |m| m.render(alloc, &buf, width, height),
        .form => |f| f.render(alloc, &buf, width, height),
    }
    out(buf.items);
}

fn renderList(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), width: u16, height: u16) void {
    const rows = app.app.rows;
    const sel = app.app.sel;
    buf.appendSlice(alloc, "\x1b[2J\x1b[H\x1b[1mPori — drives\x1b[0m\n\n") catch return;

    if (rows.len == 0) {
        buf.appendSlice(alloc, "\x1b[2mNo drives found. Press r to refresh.\x1b[0m\n") catch return;
    }

    // Keep the selection visible, but only scroll when it leaves the window;
    // recomputing the window from sel every frame pins the cursor to the
    // bottom row and makes upward movement look inverted.
    const max_lines: usize = @as(usize, height) -| 6;
    var start = app.app.view_start;
    if (rows.len <= max_lines) {
        start = 0;
    } else {
        if (sel < start) start = sel;
        if (sel >= start + max_lines) start = sel - max_lines + 1;
        if (start > rows.len - max_lines) start = rows.len - max_lines;
    }
    app.app.view_start = start;
    const end = @min(rows.len, start + max_lines);

    const text_width: usize = @as(usize, width) -| 14;
    for (rows[start..end], start..) |row, i| {
        const selected = i == sel;
        const title = trunc(row.title, text_width / 2);
        const meta = trunc(row.meta, text_width -| text_width / 2);
        const dot = if (row.header)
            ""
        else if (row.mounted)
            "\x1b[32m●\x1b[0m "
        else
            "\x1b[2m○\x1b[0m ";
        const line = std.fmt.allocPrint(alloc, "{s}{s}{s}{s}{s}  \x1b[2m{s}\x1b[0m{s}\n", .{
            if (selected) "\x1b[7m" else "",
            if (row.indent) "  " else "",
            dot,
            if (row.header) "\x1b[1m" else "",
            title,
            meta,
            if (selected) "\x1b[0m" else if (row.header) "\x1b[0m" else "",
        }) catch continue;
        buf.appendSlice(alloc, line) catch return;
    }

    const status_line: []const u8 = if (app.app.busy)
        "\x1b[33mWorking…\x1b[0m"
    else switch (app.app.status_class) {
        .none => "",
        .ok => std.fmt.allocPrint(alloc, "\x1b[32m{s}\x1b[0m", .{app.app.status}) catch "",
        .err => std.fmt.allocPrint(alloc, "\x1b[31m{s}\x1b[0m", .{app.app.status}) catch "",
        .dim => std.fmt.allocPrint(alloc, "\x1b[2m{s}\x1b[0m", .{app.app.status}) catch "",
    };
    const footer = std.fmt.allocPrint(alloc, "\x1b[{d};1H\x1b[2K{s}\n\x1b[2menter: actions · r: refresh · q: quit\x1b[0m", .{
        @max(height -| 1, 1), status_line,
    }) catch return;
    buf.appendSlice(alloc, footer) catch return;
}

fn trunc(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    if (max <= 1) return s[0..max];
    return s[0 .. max - 1];
}
