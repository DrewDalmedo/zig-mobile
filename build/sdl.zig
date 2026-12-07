//! Builds SDL as a static library for iOS and Android from the official
//! source tree.
//!
//! SDL maintains a ready-made build configuration for each of these platforms
//! (include/build_config/SDL_build_config_{ios,android}.h, picked by the
//! preprocessor), so there is nothing to configure: compiling the right
//! directories is enough. The lists below follow SDL's own Xcode project and
//! Android.mk. Files for drivers that the platform's configuration leaves
//! disabled compile to nothing.

const std = @import("std");
const Build = std.Build;

pub const Options = struct {
    /// The `sdl_source` package from build.zig.zon.
    source: *Build.Dependency,
    target: Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
};

pub fn addLibrary(b: *Build, options: Options) *Build.Step.Compile {
    const source = options.source;
    const target = options.target.result;

    const mod = b.createModule(.{
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = true,
        // SDL is not written to run under Zig's default C sanitizer.
        .sanitize_c = .off,
    });
    mod.addIncludePath(source.path("include"));
    mod.addIncludePath(source.path("include/build_config"));
    mod.addIncludePath(source.path("src"));
    // OpenGL ES, EGL and Vulkan headers, for platforms whose SDK lacks them.
    mod.addAfterIncludePath(source.path("src/video/khronos"));

    if (target.abi.isAndroid()) {
        // Same flags as SDL's Android.mk.
        const c_flags: []const []const u8 = &.{"-DGL_GLEXT_PROTOTYPES"};
        for (common_dirs ++ android_dirs) |dir| addSources(b, mod, source, dir, ".c", c_flags);
        // The one C++ file in SDL: the bridge to Java for USB and Bluetooth
        // game controllers. It uses nothing of the C++ library but `new` and
        // `delete`, and is meant to be built without exceptions and RTTI
        // (the NDK's default).
        addSources(b, mod, source, "src/hidapi/android", ".cpp", c_flags ++ .{ "-std=gnu++11", "-fno-exceptions", "-fno-rtti" });
        mod.link_libcpp = true;
        for (android_libs) |name| mod.linkSystemLibrary(name, .{});
    } else if (target.os.tag == .ios) {
        for (common_dirs ++ ios_dirs) |dir| {
            addSources(b, mod, source, dir, ".c", &.{});
            // Objective-C, with automatic reference counting like SDL's
            // Xcode project.
            addSources(b, mod, source, dir, ".m", &.{"-fobjc-arc"});
        }
        mod.linkSystemLibrary("objc", .{});
        for (ios_frameworks) |name| mod.linkFramework(name, .{});
        // Only present on iOS 13 and later, so don't require it at launch.
        mod.linkFramework("CoreHaptics", .{ .weak = true });
    } else {
        std.debug.panic("build/sdl.zig does not support {s}; desktop targets use the 'sdl' package", .{@tagName(target.os.tag)});
    }

    return b.addLibrary(.{ .name = "SDL3", .linkage = .static, .root_module = mod });
}

/// Where the Java half of SDL's Android port lives in the source tree. An
/// Android app starts in Java: SDL's `SDLActivity` creates the window, loads
/// the native code and forwards input to it. These classes and the native
/// library call into each other, so both must come from the same SDL version.
pub const android_java_root = "android-project/app/src/main/java";

/// The Java source files, relative to `android_java_root`.
pub fn androidJavaFiles(b: *Build, source: *Build.Dependency) []const []const u8 {
    const package_dir = "org/libsdl/app";
    const names = listFiles(b, source, android_java_root ++ "/" ++ package_dir, ".java");
    const files = b.graph.arena.alloc([]const u8, names.len) catch @panic("OOM");
    for (files, names) |*file, name| file.* = b.fmt("{s}/{s}", .{ package_dir, name });
    return files;
}

/// Compiled for both platforms.
const common_dirs = [_][]const u8{
    "src",
    "src/atomic",
    "src/audio",
    "src/audio/dummy",
    "src/camera",
    "src/camera/dummy",
    "src/core",
    "src/cpuinfo",
    "src/dialog",
    "src/dynapi",
    "src/events",
    "src/filesystem",
    "src/filesystem/posix",
    "src/gpu",
    "src/gpu/vulkan",
    "src/haptic",
    "src/haptic/dummy",
    "src/haptic/hidapi",
    "src/hidapi",
    "src/io",
    "src/io/generic",
    "src/joystick",
    "src/joystick/dummy",
    "src/joystick/hidapi",
    "src/joystick/virtual",
    "src/loadso/dlopen",
    "src/locale",
    "src/main",
    "src/main/generic",
    "src/misc",
    "src/power",
    "src/process",
    "src/process/dummy",
    "src/render",
    "src/render/gpu",
    "src/render/opengles2",
    "src/render/software",
    "src/sensor",
    "src/sensor/dummy",
    "src/stdlib",
    "src/storage",
    "src/storage/generic",
    "src/thread",
    "src/thread/pthread",
    "src/time",
    "src/time/unix",
    "src/timer",
    "src/timer/unix",
    "src/tray",
    "src/tray/dummy",
    "src/video",
    "src/video/yuv2rgb",
};

const android_dirs = [_][]const u8{
    "src/audio/aaudio",
    "src/audio/openslES",
    "src/camera/android",
    "src/core/android",
    "src/dialog/android",
    "src/filesystem/android",
    "src/haptic/android",
    "src/joystick/android",
    "src/locale/android",
    "src/misc/android",
    "src/power/android",
    "src/render/vulkan",
    "src/sensor/android",
    "src/video/android",
};

const android_libs = [_][]const u8{ "dl", "GLESv1_CM", "GLESv2", "OpenSLES", "log", "android" };

const ios_dirs = [_][]const u8{
    "src/audio/coreaudio",
    "src/audio/disk",
    "src/camera/coremedia",
    "src/dialog/dummy",
    "src/filesystem/cocoa",
    "src/gpu/metal",
    "src/hidapi/ios",
    "src/joystick/apple",
    "src/locale/macos",
    "src/main/ios",
    "src/misc/ios",
    "src/power/uikit",
    "src/render/metal",
    "src/sensor/coremotion",
    "src/video/dummy",
    "src/video/offscreen",
    "src/video/uikit",
};

const ios_frameworks = [_][]const u8{
    "AudioToolbox",
    "AVFoundation",
    "CoreAudio",
    "CoreBluetooth",
    "CoreFoundation",
    "CoreGraphics",
    "CoreMedia",
    "CoreMotion",
    "CoreVideo",
    "Foundation",
    "GameController",
    "Metal",
    "OpenGLES",
    "QuartzCore",
    "UIKit",
};

/// Adds every file in `dir_path` (not recursive) that ends in `extension`.
fn addSources(
    b: *Build,
    mod: *Build.Module,
    source: *Build.Dependency,
    dir_path: []const u8,
    extension: []const u8,
    flags: []const []const u8,
) void {
    const files = listFiles(b, source, dir_path, extension);
    if (files.len == 0) return;
    mod.addCSourceFiles(.{ .root = source.path(dir_path), .files = files, .flags = flags });
}

/// Returns the names of the files in `dir_path` that end in `extension`.
///
/// Looking at the file system while configuring normally needs care, because
/// the build system has to know when to configure again. Not so here: the
/// contents of a fetched package are pinned by its hash in build.zig.zon.
fn listFiles(b: *Build, source: *Build.Dependency, dir_path: []const u8, extension: []const u8) []const []const u8 {
    const io = b.graph.io;
    const arena = b.graph.arena;

    var dir = source.builder.root.openDir(io, dir_path, .{ .iterate = true }) catch |err|
        std.debug.panic("cannot open '{s}' in the SDL source tree: {t}", .{ dir_path, err });
    defer dir.close(io);

    var files: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |err| std.debug.panic("cannot list '{s}': {t}", .{ dir_path, err })) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, extension)) {
            files.append(arena, arena.dupe(u8, entry.name) catch @panic("OOM")) catch @panic("OOM");
        }
    }
    // Directories are listed in no particular order; keep builds reproducible.
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    return files.items;
}
