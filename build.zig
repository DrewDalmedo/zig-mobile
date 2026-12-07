//! One build script for every platform. The target decides what gets built:
//!
//!   zig build                                  this computer   zig-out/bin/zig-mobile
//!   zig build -Dtarget=x86_64-windows          Windows         zig-out/bin/zig-mobile.exe
//!   zig build -Dtarget=aarch64-ios             iPhone, iPad    zig-out/zig-mobile.app
//!   zig build -Dtarget=aarch64-ios-simulator   iOS simulator   zig-out/zig-mobile.app
//!   zig build -Dandroid                        Android         zig-out/zig-mobile.apk
//!
//! Put `run` after `zig build` to also start the app: directly on a desktop,
//! in the booted iOS simulator, or on the connected Android device.

const std = @import("std");
const android = @import("build/android.zig");
const ios = @import("build/ios.zig");
const sdl = @import("build/sdl.zig");

const app = struct {
    /// The file name of the executable, app bundle and APK.
    const name = "zig-mobile";
    /// The name people see.
    const display_name = "Zig Mobile";
    /// The iOS bundle identifier and Android application ID. On Android this
    /// is also written in android/AndroidManifest.xml and is the Java package
    /// of android/java/.../MainActivity.java.
    const id = "com.example.zigmobile";
    const version = "0.1.0";
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const android_all_abis = b.option(bool, "android", "Build an Android APK that contains every supported ABI") orelse false;
    const android_sdk: android.Sdk.FindOptions = .{
        .sdk_path = b.option([]const u8, "android-sdk", "Path to the Android SDK (default: $ANDROID_HOME)"),
        .ndk_path = b.option([]const u8, "android-ndk", "Path to the Android NDK (default: the newest in <sdk>/ndk)"),
    };
    const ios_sdk = b.option([]const u8, "ios-sdk", "Path to the iOS SDK (default: ask xcrun)");

    const run_step = b.step("run", "Build and start the app");

    if (android_all_abis) {
        buildAndroid(b, run_step, android_sdk, android.Abi.all, optimize);
    } else if (target.result.abi.isAndroid()) {
        // -Dtarget=aarch64-linux-android builds an APK for just that ABI,
        // which is quicker while developing.
        const abi = android.Abi.fromArch(target.result.cpu.arch) orelse
            return fail(b, run_step, "unsupported Android architecture; use aarch64-linux-android or x86_64-linux-android");
        buildAndroid(b, run_step, android_sdk, &.{abi}, optimize);
    } else if (target.result.os.tag == .ios) {
        buildIos(b, run_step, ios_sdk, ios.resolveTarget(b, target), optimize);
    } else {
        buildDesktop(b, run_step, target, optimize);
    }
}

/// Windows, Linux and macOS: an ordinary executable.
fn buildDesktop(b: *std.Build, run_step: *std.Build.Step, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    // SDL packaged for the Zig build system. It compiles SDL from source for
    // the target, which is what makes cross-compiling to Windows work without
    // installing anything.
    const sdl_package = b.lazyDependency("sdl", .{ .target = target, .optimize = optimize }) orelse return;

    const app_module = createAppModule(b, target, optimize, sdl_package.path("include"));
    app_module.module.linkLibrary(sdl_package.artifact("SDL3"));

    const exe = b.addExecutable(.{ .name = app.name, .root_module = app_module.module });
    // Release builds for Windows are GUI programs, which don't open a console
    // window. Debug builds keep the console to show log output.
    if (target.result.os.tag == .windows and optimize != .debug) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    run_step.dependOn(&run.step);
}

/// iOS: an executable in an app bundle.
fn buildIos(
    b: *std.Build,
    run_step: *std.Build.Step,
    sdk_path: ?[]const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const sdk = switch (ios.Sdk.find(b, target.result, sdk_path)) {
        .found => |sdk| sdk,
        .not_found => |message| return fail(b, run_step, message),
    };
    const sdl_source = b.lazyDependency("sdl_source", .{}) orelse return;

    const sdl_library = sdl.addLibrary(b, .{ .source = sdl_source, .target = target, .optimize = optimize });
    sdk.configureCompile(sdl_library);

    const app_module = createAppModule(b, target, optimize, sdl_source.path("include"));
    sdk.configureTranslateC(app_module.sdl_api);
    app_module.module.linkLibrary(sdl_library);

    const exe = b.addExecutable(.{ .name = app.name, .root_module = app_module.module });
    sdk.configureCompile(exe);
    // Keep all of SDL's Objective-C classes, including those that are only
    // looked up by name at run time. (This is the linker's -ObjC flag.)
    exe.force_load_objc = true;

    const app_bundle = sdk.addAppBundle(exe, .{
        .display_name = app.display_name,
        .bundle_id = app.id,
        .version = app.version,
    });
    b.installDirectory(.{
        .source_dir = app_bundle,
        .install_dir = .prefix,
        .install_subdir = app.name ++ ".app",
    });

    if (target.result.abi == .simulator) {
        run_step.dependOn(sdk.addInstallAndLaunch(app_bundle, app.id));
    } else {
        run_step.dependOn(&b.addFail(
            \\`zig build run` only knows how to start the app in the simulator
            \\(-Dtarget=aarch64-ios-simulator). To run on a device, the app bundle
            \\has to be signed with your Apple developer identity first; see README.md.
        ).step);
    }
}

/// Android: a shared library per ABI, loaded by a Java activity, in an APK.
fn buildAndroid(
    b: *std.Build,
    run_step: *std.Build.Step,
    sdk_options: android.Sdk.FindOptions,
    abis: []const android.Abi,
    optimize: std.builtin.Optimize,
) void {
    const sdk = switch (android.Sdk.find(b, sdk_options)) {
        .found => |sdk| sdk,
        .not_found => |message| return fail(b, run_step, message),
    };
    const sdl_source = b.lazyDependency("sdl_source", .{}) orelse return;

    var native_libraries: std.ArrayList(*std.Build.Step.Compile) = .empty;
    for (abis) |abi| {
        const target = sdk.resolveTarget(abi);

        const sdl_library = sdl.addLibrary(b, .{ .source = sdl_source, .target = target, .optimize = optimize });
        sdk.configureCompile(sdl_library);

        const app_module = createAppModule(b, target, optimize, sdl_source.path("include"));
        sdk.configureTranslateC(app_module.sdl_api, abi);
        app_module.module.linkLibrary(sdl_library);

        // The activity loads this as libmain.so; see MainActivity.java.
        const library = b.addLibrary(.{ .name = "main", .linkage = .dynamic, .root_module = app_module.module });
        sdk.configureCompile(library);
        native_libraries.append(b.graph.arena, library) catch @panic("OOM");
    }

    const apk = sdk.addApk(.{
        .optimize = optimize,
        .manifest = b.path("android/AndroidManifest.xml"),
        .resource_dir = b.path("android/res"),
        .resource_files = &.{"values/strings.xml"},
        .java = &.{
            .{ .root = b.path("android/java"), .files = &.{"com/example/zigmobile/MainActivity.java"} },
            .{ .root = sdl_source.path(sdl.android_java_root), .files = sdl.androidJavaFiles(b, sdl_source) },
        },
        .native_libraries = native_libraries.items,
    });
    b.getInstallStep().dependOn(&b.addInstallFile(apk, app.name ++ ".apk").step);

    run_step.dependOn(sdk.addInstallAndLaunch(apk, app.id ++ "/.MainActivity"));
}

const AppModule = struct {
    module: *std.Build.Module,
    /// The step that translates SDL's C headers to Zig. Platforms whose C
    /// headers Zig does not ship have to tell it where they are.
    sdl_api: *std.Build.Step.TranslateC,
};

/// The app itself is the same everywhere: src/main.zig on top of SDL's C API.
fn createAppModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    sdl_include_dir: std.Build.LazyPath,
) AppModule {
    // main.zig does `@import("sdl")` to get everything src/sdl.h includes.
    const sdl_api = b.addTranslateC(.{
        .root_source_file = b.path("src/sdl.h"),
        .target = target,
        .optimize = optimize,
    });
    sdl_api.addIncludePath(sdl_include_dir);

    // main.zig does `@import("config")` to get the constants at the top of
    // this file.
    const config = b.addOptions();
    config.addOption([:0]const u8, "display_name", app.display_name);
    config.addOption([:0]const u8, "id", app.id);
    config.addOption([:0]const u8, "version", app.version);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("sdl", sdl_api.createModule());
    module.addImport("config", config.createModule());
    return .{ .module = module, .sdl_api = sdl_api };
}

/// Makes `zig build` and `zig build run` fail with `message`. Used when
/// something that the target needs is not installed; other commands, such as
/// `zig build --help`, still work.
fn fail(b: *std.Build, run_step: *std.Build.Step, message: []const u8) void {
    const step = &b.addFail(message).step;
    b.getInstallStep().dependOn(step);
    run_step.dependOn(step);
}
