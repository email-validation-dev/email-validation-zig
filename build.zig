const std = @import("std");
const builtin = @import("builtin");

comptime {
    // Zig changes between minor versions: this SDK is written and tested for Zig 0.17 (0.17.1).
    if (builtin.zig_version.major != 0 or builtin.zig_version.minor != 17) {
        @compileError("the email-validation.org Zig SDK needs Zig 0.17.x (tested with 0.17.1); this is Zig " ++ builtin.zig_version_string);
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    _ = b.addModule("email_validation", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
