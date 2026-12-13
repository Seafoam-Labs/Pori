const std = @import("std");

pub const MountOption = struct {
    option: []const u8,
    description: []const u8,
    default_on: DefaultOn = .always,

    pub const DefaultOn = enum { always, hdd, ssd };

    pub fn activeByDefault(self: MountOption, rotational: bool) bool {
        return switch (self.default_on) {
            .always => true,
            .hdd => rotational,
            .ssd => !rotational,
        };
    }
};

const fs_options: []const struct { fs: []const u8, options: []const MountOption } = &.{
    .{
        .fs = "btrfs",
        .options = &.{
            .{ .option = "defaults", .description = "Use default mount options" },
            .{ .option = "compress=zstd:3", .description = "Reduces file sizes and increases lifespan of flash-based media" },
            .{ .option = "noatime", .description = "Improves performance and reduces writes to the drive" },
            .{ .option = "autodefrag", .description = "Keeps data ordered closely on the platter (beneficial for HDDs; adds writes on SSDs)", .default_on = .hdd },
            .{ .option = "nofail", .description = "The computer still boots if this drive is missing or fails to mount" },
            .{ .option = "nosuid", .description = "Security" },
            .{ .option = "nodev", .description = "Security" },
            .{ .option = "x-gvfs-show", .description = "Shows the mount in the file manager and sidebar" },
        },
    },
    .{
        .fs = "ext4",
        .options = &.{
            .{ .option = "defaults", .description = "Use default mount options" },
            .{ .option = "noatime", .description = "Improves performance and reduces writes to the drive" },
            .{ .option = "errors=remount-ro", .description = "Remounts the filesystem as read-only in case of errors" },
            .{ .option = "discard", .description = "Frees unused blocks on SSDs for better write performance (HDDs do not support TRIM)", .default_on = .ssd },
            .{ .option = "nofail", .description = "The computer still boots if this drive is missing or fails to mount" },
            .{ .option = "nosuid", .description = "Security" },
            .{ .option = "nodev", .description = "Security" },
            .{ .option = "x-gvfs-show", .description = "Shows the mount in the file manager and sidebar" },
        },
    },
    .{
        .fs = "exfat",
        .options = &.{
            .{ .option = "defaults", .description = "Use default mount options" },
            .{ .option = "uid=$UID", .description = "Mount with your user permissions" },
            .{ .option = "gid=$GID", .description = "Mount with your user group permissions" },
            .{ .option = "sync", .description = "Forces all write operations to be flushed immediately" },
            .{ .option = "nofail", .description = "The computer still boots if this drive is missing or fails to mount" },
            .{ .option = "x-gvfs-show", .description = "Shows the mount in the file manager and sidebar" },
        },
    },
    .{
        .fs = "udf",
        .options = &.{
            .{ .option = "defaults", .description = "Use default mount options" },
            .{ .option = "unhide", .description = "Show otherwise hidden files" },
            .{ .option = "uid=$UID", .description = "Mount with your user permissions" },
            .{ .option = "gid=$GID", .description = "Mount with your user group permissions" },
            .{ .option = "noatime", .description = "Improves performance and reduces writes to the drive" },
            .{ .option = "nofail", .description = "The computer still boots if this drive is missing or fails to mount" },
            .{ .option = "nosuid", .description = "Security" },
            .{ .option = "nodev", .description = "Security" },
            .{ .option = "x-gvfs-show", .description = "Shows the mount in the file manager and sidebar" },
        },
    },
    .{
        .fs = "ntfs",
        .options = &.{
            .{ .option = "defaults", .description = "Use default mount options" },
            .{ .option = "windows_names", .description = "Only allow Windows-compliant file names" },
            .{ .option = "uid=$UID", .description = "Mount with your user permissions" },
            .{ .option = "gid=$GID", .description = "Mount with your user group permissions" },
            .{ .option = "nofail", .description = "The computer still boots if this drive is missing or fails to mount" },
            .{ .option = "nosuid", .description = "Prevents execution of set-user/group-ID programs (security)" },
            .{ .option = "nodev", .description = "Prevents interpretation of block/character devices (security)" },
            .{ .option = "umask=022", .description = "Sets standard file/directory permissions (rw-r--r-- / rwxr-xr-x)" },
            .{ .option = "x-gvfs-show", .description = "Shows the mount in the file manager and sidebar" },
        },
    },
    .{
        .fs = "zfs",
        .options = &.{
            .{ .option = "defaults", .description = "Use default mount options" },
            .{ .option = "nofail", .description = "The computer still boots if this drive is missing or fails to mount" },
            .{ .option = "x-gvfs-show", .description = "Shows the mount in the file manager and sidebar" },
        },
    },
};

pub fn optionsForFs(fs_type: []const u8) []const MountOption {
    for (fs_options) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.fs, fs_type)) return entry.options;
    }
    return &.{};
}

pub fn resolveOption(arena: std.mem.Allocator, option: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;

    var id_buf: [16]u8 = undefined;
    var rest = option;
    while (rest.len > 0) {
        if (std.mem.startsWith(u8, rest, "$UID")) {
            const id = std.fmt.bufPrint(&id_buf, "{d}", .{std.c.getuid()}) catch unreachable;
            try buf.appendSlice(arena, id);
            rest = rest[4..];
        } else if (std.mem.startsWith(u8, rest, "$GID")) {
            const id = std.fmt.bufPrint(&id_buf, "{d}", .{std.c.getgid()}) catch unreachable;
            try buf.appendSlice(arena, id);
            rest = rest[4..];
        } else {
            try buf.append(arena, rest[0]);
            rest = rest[1..];
        }
    }
    return buf.items;
}

test "btrfs has eight options" {
    try std.testing.expectEqual(@as(usize, 8), optionsForFs("btrfs").len);
}

test "lookup is case insensitive" {
    try std.testing.expectEqual(@as(usize, 8), optionsForFs("EXT4").len);
}

test "defaults follow the media: autodefrag for HDDs, discard for SSDs, nofail everywhere" {
    const btrfs = optionsForFs("btrfs");
    for (btrfs) |opt| {
        if (std.mem.eql(u8, opt.option, "autodefrag")) {
            try std.testing.expect(opt.activeByDefault(true));
            try std.testing.expect(!opt.activeByDefault(false));
        }
        try std.testing.expect(!std.mem.eql(u8, opt.option, "ssd_spread"));
        try std.testing.expect(!std.mem.eql(u8, opt.option, "noacl"));
        try std.testing.expect(!std.mem.eql(u8, opt.option, "discard"));
    }

    const ext4 = optionsForFs("ext4");
    var saw_discard = false;
    for (ext4) |opt| {
        if (std.mem.eql(u8, opt.option, "discard")) {
            saw_discard = true;
            try std.testing.expect(opt.activeByDefault(false));
            try std.testing.expect(!opt.activeByDefault(true));
        }
    }
    try std.testing.expect(saw_discard);

    for (fs_options) |entry| {
        var saw_nofail = false;
        for (entry.options) |opt| {
            if (std.mem.eql(u8, opt.option, "nofail")) {
                saw_nofail = true;
                try std.testing.expect(opt.activeByDefault(true));
                try std.testing.expect(opt.activeByDefault(false));
            }
        }
        try std.testing.expect(saw_nofail);
    }
}

test "unknown filesystem has no options" {
    try std.testing.expectEqual(@as(usize, 0), optionsForFs("reiserfs").len);
}

test "resolveOption substitutes uid and gid" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const uid = try resolveOption(arena_alloc, "uid=$UID");
    var expected_uid: [24]u8 = undefined;
    const expected_uid_str = std.fmt.bufPrint(&expected_uid, "uid={d}", .{std.c.getuid()}) catch unreachable;
    try std.testing.expectEqualStrings(expected_uid_str, uid);

    const plain = try resolveOption(arena_alloc, "noatime");
    try std.testing.expectEqualStrings("noatime", plain);
}
