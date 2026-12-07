//! iOS support: compiling against the iOS SDK and assembling an app bundle.
//!
//! Zig compiles and links for iOS by itself. What it needs from Xcode is the
//! iOS SDK: Apple's headers, and descriptions of the system libraries and
//! frameworks to link against. An iOS app is then just a directory that holds
//! the executable and an Info.plist that describes it.

const std = @import("std");
const Build = std.Build;
const LazyPath = Build.LazyPath;
const Step = Build.Step;

/// The oldest iOS version the app runs on, unless the target says otherwise
/// (as in -Dtarget=aarch64-ios.17.0).
pub const default_min_os_version: std.SemanticVersion = .{ .major = 15, .minor = 0, .patch = 0 };

/// Fills in the minimum iOS version of a target that does not name one.
pub fn resolveTarget(b: *Build, target: Build.ResolvedTarget) Build.ResolvedTarget {
    var query = target.query;
    if (query.os_version_min == null) query.os_version_min = .{ .semver = default_min_os_version };
    return b.resolveTargetQuery(query);
}

pub const Sdk = struct {
    b: *Build,
    /// For example /Applications/Xcode.app/Contents/Developer/Platforms/
    /// iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk
    path: []const u8,

    pub const FindResult = union(enum) {
        found: Sdk,
        /// Explains what is missing.
        not_found: []const u8,
    };

    /// Locates the SDK for devices or for the simulator. They are separate
    /// SDKs: the simulator runs iOS apps that are compiled for the Mac's CPU
    /// against a Mac build of the iOS system libraries.
    ///
    /// `path_override` skips the search; by default `xcrun` is asked.
    pub fn find(b: *Build, target: std.Target, path_override: ?[]const u8) FindResult {
        // The answer depends on what is installed on this machine, which the
        // build system cannot watch for changes, so tell it not to reuse the
        // result of this function.
        b.graph.poisonCache();

        const path = path_override orelse path: {
            const name = if (target.abi == .simulator) "iphonesimulator" else "iphoneos";
            switch (b.runFallible(&.{ "xcrun", "--sdk", name, "--show-sdk-path" }, .{})) {
                .success => |stdout| break :path std.mem.trim(u8, stdout, " \r\n"),
                else => return .{ .not_found = b.fmt(
                    \\iOS SDK not found ('xcrun --sdk {s} --show-sdk-path' failed).
                    \\Building for iOS needs a Mac with Xcode, including its iOS platform
                    \\(Xcode > Settings > Components). If Xcode is installed but xcrun cannot
                    \\find it, run: sudo xcode-select -s /Applications/Xcode.app
                    \\A copy of the SDK elsewhere can be used with -Dios-sdk=<path>.
                , .{name}) },
            }
        };
        return .{ .found = .{ .b = b, .path = path } };
    }

    /// Points an executable or library at the SDK.
    pub fn configureCompile(sdk: *const Sdk, compile: *Step.Compile) void {
        const b = sdk.b;
        // Zig does not ship Apple's libc, so describe where the SDK keeps
        // it. This is what `zig libc` prints on a Mac, for the macOS SDK.
        const libc_file = b.addWriteFiles().add("ios.libc", b.fmt(
            \\include_dir={0s}/usr/include
            \\sys_include_dir={0s}/usr/include
            \\crt_dir={0s}/usr/lib
            \\cc_dir=
            \\msvc_lib_dir=
            \\kernel32_lib_dir=
            \\darwin_sdk_dir={0s}
            \\
        , .{sdk.path}));
        compile.setLibCFile(libc_file);

        // Where to find the system libraries and frameworks.
        compile.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk.path, "usr", "lib" }) });
        for (framework_dirs) |dir| {
            const path = b.pathJoin(&.{ sdk.path, dir });
            if (exists(b, path)) compile.root_module.addSystemFrameworkPath(.{ .cwd_relative = path });
        }
    }

    /// Where an SDK keeps its frameworks. Since iOS 26, parts of the public
    /// frameworks are frameworks of their own in a second directory (UIKit's
    /// headers include some from UIUtilities, for one), which Apple's own
    /// compiler searches without being told.
    const framework_dirs = [_][]const u8{
        "System/Library/Frameworks",
        "System/Library/SubFrameworks",
    };

    /// Lets a translate-c step find the SDK's C headers.
    pub fn configureTranslateC(sdk: *const Sdk, translate: *Step.TranslateC) void {
        translate.addSystemIncludePath(.{ .cwd_relative = sdk.b.pathJoin(&.{ sdk.path, "usr", "include" }) });
    }

    pub const AppBundleOptions = struct {
        /// The name shown under the icon on the home screen.
        display_name: []const u8,
        /// Identifies the app on the device, e.g. "com.example.app".
        bundle_id: []const u8,
        /// The version users see, e.g. "1.2.0".
        version: []const u8,
    };

    /// Returns the app bundle: a directory named <executable name>.app.
    pub fn addAppBundle(sdk: *const Sdk, exe: *Step.Compile, options: AppBundleOptions) LazyPath {
        const b = sdk.b;
        const target = exe.rootModuleTarget();
        const min_os_version = target.os.version_range.semver.min;
        const bundle_name = b.fmt("{s}.app", .{exe.name});

        const info_plist = b.fmt(
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \\<plist version="1.0">
            \\<dict>
            \\    <key>CFBundleDevelopmentRegion</key>
            \\    <string>en</string>
            \\    <key>CFBundleDisplayName</key>
            \\    <string>{[display_name]s}</string>
            \\    <key>CFBundleExecutable</key>
            \\    <string>{[executable]s}</string>
            \\    <key>CFBundleIdentifier</key>
            \\    <string>{[bundle_id]s}</string>
            \\    <key>CFBundleInfoDictionaryVersion</key>
            \\    <string>6.0</string>
            \\    <key>CFBundleName</key>
            \\    <string>{[display_name]s}</string>
            \\    <key>CFBundlePackageType</key>
            \\    <string>APPL</string>
            \\    <key>CFBundleShortVersionString</key>
            \\    <string>{[version]s}</string>
            \\    <key>CFBundleSupportedPlatforms</key>
            \\    <array>
            \\        <string>{[platform]s}</string>
            \\    </array>
            \\    <key>CFBundleVersion</key>
            \\    <string>{[version]s}</string>
            \\    <key>LSRequiresIPhoneOS</key>
            \\    <true/>
            \\    <key>MinimumOSVersion</key>
            \\    <string>{[min_os_major]d}.{[min_os_minor]d}</string>
            \\    <!-- 1 is iPhone, 2 is iPad. -->
            \\    <key>UIDeviceFamily</key>
            \\    <array>
            \\        <integer>1</integer>
            \\        <integer>2</integer>
            \\    </array>
            \\    <!-- Without a launch screen, iOS runs the app letterboxed at the
            \\         resolution of the first iPhones. An empty one is enough. -->
            \\    <key>UILaunchScreen</key>
            \\    <dict/>
            \\    <!-- Deliver events from a mouse or trackpad as such, not as touches. -->
            \\    <key>UIApplicationSupportsIndirectInputEvents</key>
            \\    <true/>
            \\    <!-- Allow more than 60 frames per second on ProMotion displays. -->
            \\    <key>CADisableMinimumFrameDurationOnPhone</key>
            \\    <true/>
            \\    <key>UISupportedInterfaceOrientations</key>
            \\    <array>
            \\        <string>UIInterfaceOrientationPortrait</string>
            \\        <string>UIInterfaceOrientationLandscapeLeft</string>
            \\        <string>UIInterfaceOrientationLandscapeRight</string>
            \\    </array>
            \\    <key>UISupportedInterfaceOrientations~ipad</key>
            \\    <array>
            \\        <string>UIInterfaceOrientationPortrait</string>
            \\        <string>UIInterfaceOrientationPortraitUpsideDown</string>
            \\        <string>UIInterfaceOrientationLandscapeLeft</string>
            \\        <string>UIInterfaceOrientationLandscapeRight</string>
            \\    </array>
            \\</dict>
            \\</plist>
            \\
        , .{
            .display_name = options.display_name,
            .executable = exe.name,
            .bundle_id = options.bundle_id,
            .version = options.version,
            .platform = if (target.abi == .simulator) "iPhoneSimulator" else "iPhoneOS",
            .min_os_major = min_os_version.major,
            .min_os_minor = min_os_version.minor,
        });

        const files = b.addWriteFiles();
        _ = files.addCopyFile(exe.getEmittedBin(), b.pathJoin(&.{ bundle_name, exe.name }));
        _ = files.add(b.pathJoin(&.{ bundle_name, "Info.plist" }), info_plist);
        return files.getDirectory().path(b, bundle_name);
    }

    /// Installs the app in the running simulator and starts it, with its
    /// output connected to the terminal.
    pub fn addInstallAndLaunch(sdk: *const Sdk, app_bundle: LazyPath, bundle_id: []const u8) *Step {
        const b = sdk.b;
        const install = b.addSystemCommand(&.{ "xcrun", "simctl", "install", "booted" });
        install.setName("simctl install");
        install.addDirectoryArg(app_bundle);

        const launch = b.addSystemCommand(&.{ "xcrun", "simctl", "launch", "--console-pty", "--terminate-running-process", "booted", bundle_id });
        launch.setName("simctl launch");
        launch.step.dependOn(&install.step);
        return &launch.step;
    }
};

fn exists(b: *Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}
