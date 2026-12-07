//! Android support: compiling against the NDK and packaging an APK.
//!
//! Zig cross-compiles the native code by itself; the NDK is only needed for
//! Android's C headers and the stub libraries to link against (libc, liblog,
//! libandroid, ...). Everything else an APK needs comes from the SDK's command
//! line tools and a JDK, which this file runs in the same order Gradle would:
//!
//!   resources:  aapt2 compile -> aapt2 link
//!   Java:       javac -> jar -> d8          (classes.dex)
//!   package:    jar -> zipalign -> apksigner

const std = @import("std");
const Build = std.Build;
const LazyPath = Build.LazyPath;
const Step = Build.Step;

/// The oldest Android version the app runs on. 24 is Android 7.0.
pub const min_api_level = 24;

/// The Android version the app is written and tested for; newer versions run
/// it with the behaviour of this one. Same as SDL's own Android project.
pub const target_api_level = 35;

/// The CPU architectures an APK can contain. These two cover every phone and
/// tablet sold in the last several years (arm64-v8a) and the emulator
/// (x86_64 on PCs, arm64-v8a on Apple silicon Macs).
pub const Abi = enum {
    @"arm64-v8a",
    x86_64,

    pub const all = std.enums.values(Abi);

    pub fn fromArch(arch: std.Target.Cpu.Arch) ?Abi {
        return switch (arch) {
            .aarch64 => .@"arm64-v8a",
            .x86_64 => .x86_64,
            else => null,
        };
    }

    fn cpuArch(abi: Abi) std.Target.Cpu.Arch {
        return switch (abi) {
            .@"arm64-v8a" => .aarch64,
            .x86_64 => .x86_64,
        };
    }

    /// The name of this ABI's directories in the NDK.
    fn ndkTriple(abi: Abi) []const u8 {
        return switch (abi) {
            .@"arm64-v8a" => "aarch64-linux-android",
            .x86_64 => "x86_64-linux-android",
        };
    }
};

pub const Sdk = struct {
    b: *Build,

    // From <sdk>/build-tools/<version> and <sdk>/platform-tools.
    aapt2: []const u8,
    zipalign: []const u8,
    d8_jar: []const u8,
    apksigner_jar: []const u8,
    adb: []const u8,

    /// <sdk>/platforms/android-<N>/android.jar: the Android API that Java
    /// code is compiled against.
    android_jar: LazyPath,

    /// <ndk>/toolchains/llvm/prebuilt/<host>/sysroot: Android's C headers and
    /// the libraries to link against.
    sysroot: []const u8,

    // From the JDK.
    java: []const u8,
    javac: []const u8,
    jar: []const u8,
    keytool: []const u8,

    pub const FindResult = union(enum) {
        found: Sdk,
        /// Explains what is missing.
        not_found: []const u8,
    };

    pub const FindOptions = struct {
        /// Default: the ANDROID_HOME environment variable.
        sdk_path: ?[]const u8 = null,
        /// Default: the newest NDK in the SDK's `ndk` directory.
        ndk_path: ?[]const u8 = null,
    };

    /// Locates the Android SDK, the NDK and a JDK on this machine.
    pub fn find(b: *Build, options: FindOptions) FindResult {
        // What follows looks at environment variables and at directories
        // outside the project, which the build system cannot watch for
        // changes, so tell it not to reuse the result of this function.
        b.graph.poisonCache();

        const env = &b.graph.environ_map;
        const exe = b.graph.host.result.exeFileExt();

        const root = options.sdk_path orelse env.get("ANDROID_HOME") orelse env.get("ANDROID_SDK_ROOT") orelse
            return .{ .not_found =
            \\Android SDK not found. Set ANDROID_HOME or pass -Dandroid-sdk=<path>.
            \\Android Studio installs it to ~/Android/Sdk (Linux), ~/Library/Android/sdk
            \\(macOS) or %LOCALAPPDATA%\Android\Sdk (Windows).
        };

        const build_tools_version = newestVersion(b, b.pathJoin(&.{ root, "build-tools" }), "") orelse
            return .{ .not_found = b.fmt("no build tools in {s}/build-tools. Install them with: sdkmanager \"build-tools;{d}.0.0\"", .{ root, target_api_level }) };
        if (leadingNumber(build_tools_version) < 35) {
            return .{ .not_found = b.fmt("Android build tools {s} are too old; version 35 or newer is needed. Install them with: sdkmanager \"build-tools;35.0.0\"", .{build_tools_version}) };
        }
        const build_tools = b.pathJoin(&.{ root, "build-tools", build_tools_version });

        const platform_version = newestVersion(b, b.pathJoin(&.{ root, "platforms" }), "android-") orelse "0";
        if (leadingNumber(platform_version) < target_api_level) {
            return .{ .not_found = b.fmt("no Android platform {d} or newer in {s}/platforms. Install one with: sdkmanager \"platforms;android-{d}\"", .{ target_api_level, root, target_api_level }) };
        }

        const ndk = options.ndk_path orelse env.get("ANDROID_NDK_HOME") orelse env.get("ANDROID_NDK_ROOT") orelse ndk: {
            const version = newestVersion(b, b.pathJoin(&.{ root, "ndk" }), "") orelse
                return .{ .not_found = b.fmt("no Android NDK in {s}/ndk. Install one with: sdkmanager --install ndk-bundle (or pick a version under 'SDK Tools' in Android Studio), or pass -Dandroid-ndk=<path>.", .{root}) };
            break :ndk b.pathJoin(&.{ root, "ndk", version });
        };
        // The NDK calls its 64-bit host tools x86_64 even where they are
        // universal binaries (macOS).
        const ndk_host = switch (b.graph.host.result.os.tag) {
            .linux => "linux-x86_64",
            .macos => "darwin-x86_64",
            .windows => "windows-x86_64",
            else => return .{ .not_found = "the Android NDK is only available for Linux, macOS and Windows" },
        };
        const sysroot = b.pathJoin(&.{ ndk, "toolchains", "llvm", "prebuilt", ndk_host, "sysroot" });
        if (!exists(b, b.pathJoin(&.{ sysroot, "usr", "include", "jni.h" }))) {
            return .{ .not_found = b.fmt("'{s}' does not look like an Android NDK ({s} is missing)", .{ ndk, sysroot }) };
        }

        const jdk_problem = "no JDK found, which is needed to compile the Java part of the app. Install JDK 17 or newer and put it on PATH or set JAVA_HOME.";
        const platform_tools_adb = b.pathJoin(&.{ root, "platform-tools", b.fmt("adb{s}", .{exe}) });

        return .{
            .found = .{
                .b = b,
                .aapt2 = b.pathJoin(&.{ build_tools, b.fmt("aapt2{s}", .{exe}) }),
                .zipalign = b.pathJoin(&.{ build_tools, b.fmt("zipalign{s}", .{exe}) }),
                .d8_jar = b.pathJoin(&.{ build_tools, "lib", "d8.jar" }),
                .apksigner_jar = b.pathJoin(&.{ build_tools, "lib", "apksigner.jar" }),
                // Only `zig build run` needs adb, so don't insist on it here.
                .adb = if (exists(b, platform_tools_adb)) platform_tools_adb else "adb",
                .android_jar = .{ .cwd_relative = b.pathJoin(&.{ root, "platforms", b.fmt("android-{s}", .{platform_version}), "android.jar" }) },
                .sysroot = sysroot,
                .java = findJdkTool(b, "java") orelse return .{ .not_found = jdk_problem },
                .javac = findJdkTool(b, "javac") orelse return .{ .not_found = jdk_problem },
                .jar = findJdkTool(b, "jar") orelse return .{ .not_found = jdk_problem },
                .keytool = findJdkTool(b, "keytool") orelse return .{ .not_found = jdk_problem },
            },
        };
    }

    // -- Native code ---------------------------------------------------------

    pub fn resolveTarget(sdk: *const Sdk, abi: Abi) Build.ResolvedTarget {
        return sdk.b.resolveTargetQuery(.{
            .cpu_arch = abi.cpuArch(),
            .os_tag = .linux,
            .abi = .android,
            .android_api_level = min_api_level,
        });
    }

    /// Points a library at the NDK. Needed for everything that is compiled
    /// for Android, including static libraries.
    pub fn configureCompile(sdk: *const Sdk, compile: *Step.Compile) void {
        const b = sdk.b;
        const abi = Abi.fromArch(compile.rootModuleTarget().cpu.arch).?;
        const include_dir = b.pathJoin(&.{ sdk.sysroot, "usr", "include" });
        const lib_dir = b.pathJoin(&.{ sdk.sysroot, "usr", "lib", abi.ndkTriple() });
        // Android's system libraries gain functions with every release, so the
        // NDK has one set of them per API level. Linking against the set for
        // the oldest supported release keeps newer functions out by accident.
        const api_lib_dir = b.pathJoin(&.{ lib_dir, b.fmt("{d}", .{min_api_level}) });

        // Zig does not ship Android's libc (bionic), so describe where the
        // NDK keeps it. This is the file format of `zig libc`.
        const libc_file = b.addWriteFiles().add(b.fmt("{s}.libc", .{abi.ndkTriple()}), b.fmt(
            \\include_dir={s}
            \\sys_include_dir={s}
            \\crt_dir={s}
            \\cc_dir={s}
            \\msvc_lib_dir=
            \\kernel32_lib_dir=
            \\darwin_sdk_dir=
            \\
        , .{ include_dir, b.pathJoin(&.{ include_dir, abi.ndkTriple() }), api_lib_dir, api_lib_dir }));
        compile.setLibCFile(libc_file);

        // Where to find liblog, libandroid, libGLESv2 and so on.
        compile.root_module.addLibraryPath(.{ .cwd_relative = api_lib_dir });
        compile.root_module.addLibraryPath(.{ .cwd_relative = lib_dir });

        // LLVM and LLD are what the NDK itself uses, and so what Android's
        // dynamic linker is tested against.
        compile.use_llvm = true;
        compile.use_lld = true;

        if (compile.isDynamicLibrary()) {
            // Devices with 16 KB memory pages (Android 15 and later) refuse to
            // load libraries that are laid out for 4 KB pages.
            compile.link_z_max_page_size = 16 * 1024;
        }
    }

    /// Lets a translate-c step find Android's C headers.
    pub fn configureTranslateC(sdk: *const Sdk, translate: *Step.TranslateC, abi: Abi) void {
        const b = sdk.b;
        const include_dir = b.pathJoin(&.{ sdk.sysroot, "usr", "include" });
        translate.addSystemIncludePath(.{ .cwd_relative = include_dir });
        translate.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ include_dir, abi.ndkTriple() }) });
        // Hide declarations of functions that the oldest supported Android
        // version does not have. (The C compiler defines this by itself.)
        translate.defineCMacro("__ANDROID_API__", b.fmt("{d}", .{min_api_level}));

        // Workaround for Zig 0.17: translate-c also searches the include
        // directories of the machine it runs on, after the ones given here.
        // Android's <limits.h> ends by including the next <limits.h> on the
        // search path, if there is one, which on a Linux machine is then the
        // one from /usr/include, written for a different libc. An empty
        // <limits.h> in between stops that.
        const stubs = b.addWriteFiles();
        _ = stubs.add("limits.h", "/* See configureTranslateC in build/android.zig. */\n");
        translate.addSystemIncludePath(stubs.getDirectory());
    }

    // -- Packaging -----------------------------------------------------------

    pub const JavaSources = struct {
        /// The directory that contains the top-level package directory.
        root: LazyPath,
        /// Paths relative to `root`, e.g. "com/example/app/MainActivity.java".
        files: []const []const u8,
    };

    pub const ApkOptions = struct {
        /// Debug builds are marked debuggable, which allows attaching a
        /// debugger and `adb shell run-as`.
        optimize: std.builtin.Optimize,
        manifest: LazyPath,
        /// The `res` directory, and the files in it (so that the build system
        /// knows when to rebuild).
        resource_dir: LazyPath,
        resource_files: []const []const u8,
        java: []const JavaSources,
        /// Shared libraries, one per ABI.
        native_libraries: []const *Step.Compile,
        /// Signing key. Without one, a throw-away debug key is generated.
        keystore: ?Keystore = null,
    };

    pub const Keystore = struct {
        file: LazyPath,
        password: []const u8,
    };

    /// Returns the finished APK: aligned, signed and ready to install.
    pub fn addApk(sdk: *const Sdk, options: ApkOptions) LazyPath {
        const b = sdk.b;
        const debug = options.optimize == .debug;
        const min_api = b.fmt("{d}", .{min_api_level});

        // Resources. `aapt2 compile` turns each file under res/ into a binary
        // format; `aapt2 link` assigns resource IDs, produces the resource
        // table (resources.arsc) and converts the manifest to binary XML.
        const compile_resources = sdk.command("aapt2 compile", &.{ sdk.aapt2, "compile", "--dir" });
        compile_resources.addDirectoryArg(options.resource_dir);
        for (options.resource_files) |file| compile_resources.addFileInput(options.resource_dir.path(b, file));
        compile_resources.addArg("-o");
        const compiled_resources = compile_resources.addOutputFileArg("resources.flat.zip");

        const link_resources = sdk.command("aapt2 link", &.{ sdk.aapt2, "link", "--output-to-dir", "-o" });
        const linked_resources = link_resources.addOutputDirectoryArg("resources");
        link_resources.addArg("-I");
        link_resources.addFileArg(sdk.android_jar);
        link_resources.addArg("--manifest");
        link_resources.addFileArg(options.manifest);
        link_resources.addArgs(&.{ "--min-sdk-version", min_api });
        link_resources.addArgs(&.{ "--target-sdk-version", b.fmt("{d}", .{target_api_level}) });
        if (debug) link_resources.addArg("--debug-mode");
        link_resources.addFileArg(compiled_resources);

        // Java. Android does not run .class files, so `d8` converts them to
        // its own bytecode format, all in one file: classes.dex.
        const javac = sdk.command("javac", &.{ sdk.javac, "-encoding", "UTF-8", "--release", "11", "-nowarn", "-XDsuppressNotes", "-classpath" });
        javac.addFileArg(sdk.android_jar);
        javac.addArg("-d");
        const classes_dir = javac.addOutputDirectoryArg("classes");
        for (options.java) |sources| {
            for (sources.files) |file| javac.addFileArg(sources.root.path(b, file));
        }

        // d8 wants a list of .class files or an archive of them. The names of
        // the .class files are not known up front (nested classes get their
        // own), so make an archive.
        const jar_classes = sdk.command("jar (classes)", &.{ sdk.jar, "--create", "--no-manifest", "--file" });
        const classes_jar = jar_classes.addOutputFileArg("classes.jar");
        jar_classes.addArg("-C");
        jar_classes.addDirectoryArg(classes_dir);
        jar_classes.addArg(".");

        const d8 = sdk.command("d8", &.{ sdk.java, "-classpath", sdk.d8_jar, "com.android.tools.r8.D8" });
        d8.addArg(if (debug) "--debug" else "--release");
        d8.addArgs(&.{ "--min-api", min_api });
        d8.addArg("--lib");
        d8.addFileArg(sdk.android_jar);
        d8.addArg("--output");
        const dex_dir = d8.addOutputDirectoryArg("dex");
        d8.addFileArg(classes_jar);

        // Native code goes in lib/<abi>/lib<name>.so.
        const native = b.addWriteFiles();
        for (options.native_libraries) |library| {
            const abi = Abi.fromArch(library.rootModuleTarget().cpu.arch).?;
            _ = native.addCopyFile(library.getEmittedBin(), b.fmt("lib/{t}/lib{s}.so", .{ abi, library.name }));
        }

        // An APK is a zip file. `jar` is used to create it because every JDK
        // has it on every OS. Nothing is compressed: Android maps the resource
        // table and native libraries straight from the APK into memory, which
        // only works for uncompressed entries.
        const package = sdk.command("jar (apk)", &.{ sdk.jar, "--create", "--no-manifest", "--no-compress", "--file" });
        const unaligned_apk = package.addOutputFileArg("unaligned.apk");
        package.addArg("-C");
        package.addDirectoryArg(linked_resources);
        package.addArg(".");
        package.addArg("-C");
        package.addDirectoryArg(dex_dir);
        package.addArg("classes.dex");
        package.addArg("-C");
        package.addDirectoryArg(native.getDirectory());
        package.addArg("lib");

        // For that mapping to work the entries also have to start at suitable
        // offsets within the file: multiples of 4 bytes in general, and of the
        // memory page size (up to 16 KB) for native libraries.
        const zipalign = sdk.command("zipalign", &.{ sdk.zipalign, "-P", "16", "-f", "4" });
        zipalign.addFileArg(unaligned_apk);
        const aligned_apk = zipalign.addOutputFileArg("aligned.apk");

        // Android only installs signed APKs. Signing has to come last, since
        // the signature covers the whole file.
        const keystore = options.keystore orelse sdk.addDebugKeystore();
        // apksigner loads a native library, which newer JDKs warn about
        // unless they are told that it is expected.
        const sign = sdk.command("apksigner", &.{ sdk.java, "--enable-native-access=ALL-UNNAMED", "-jar", sdk.apksigner_jar, "sign" });
        sign.addArgs(&.{ "--min-sdk-version", min_api });
        sign.addArg("--ks");
        sign.addFileArg(keystore.file);
        sign.addArgs(&.{ "--ks-pass", b.fmt("pass:{s}", .{keystore.password}) });
        sign.addArg("--out");
        const signed_apk = sign.addOutputFileArg("signed.apk");
        sign.addFileArg(aligned_apk);

        return signed_apk;
    }

    /// Generates a key for signing development builds.
    ///
    /// The key lives in the build cache. Android refuses to update an
    /// installed app with an APK that is signed by a different key, so after
    /// clearing the cache the app has to be uninstalled once.
    fn addDebugKeystore(sdk: *const Sdk) Keystore {
        const password = "android";
        const keytool = sdk.command("keytool", &.{ sdk.keytool, "-genkeypair", "-keystore" });
        const file = keytool.addOutputFileArg("debug.keystore");
        keytool.addArgs(&.{
            "-storepass", password,
            "-keypass",   password,
            "-alias",     "debug",
            "-keyalg",    "RSA",
            "-keysize",   "2048",
            "-validity",  "10000",
            "-dname",     "CN=Debug",
        });
        // keytool describes the key it generated on stderr; nobody needs that.
        _ = keytool.captureStdErr(.{});
        return .{ .file = file, .password = password };
    }

    /// Installs the APK on the connected device or running emulator and
    /// starts the given activity, e.g. "com.example.app/.MainActivity".
    pub fn addInstallAndLaunch(sdk: *const Sdk, apk: LazyPath, activity: []const u8) *Step {
        const install = sdk.command("adb install", &.{ sdk.adb, "install", "-r" });
        install.addFileArg(apk);

        const launch = sdk.command("adb shell am start", &.{ sdk.adb, "shell", "am", "start", "-S", "-n", activity });
        launch.step.dependOn(&install.step);
        return &launch.step;
    }

    fn command(sdk: *const Sdk, name: []const u8, argv: []const []const u8) *Step.Run {
        const run = sdk.b.addSystemCommand(argv);
        run.setName(name);
        return run;
    }
};

fn findJdkTool(b: *Build, name: []const u8) ?[]const u8 {
    if (b.graph.environ_map.get("JAVA_HOME")) |home| {
        return b.pathJoin(&.{ home, "bin", b.fmt("{s}{s}", .{ name, b.graph.host.result.exeFileExt() }) });
    }
    return b.findProgram(.{ .names = &.{name} });
}

fn exists(b: *Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

/// Looks in `dir_path` for entries that are named `prefix` followed by a
/// version number, and returns the highest version number.
fn newestVersion(b: *Build, dir_path: []const u8, prefix: []const u8) ?[]const u8 {
    const io = b.graph.io;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var newest: ?[]const u8 = null;
    var it = dir.iterate();
    while (it.next(io) catch return null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const version = entry.name[prefix.len..];
        // Skips preview releases such as "android-Baklava" or "36.0.0-rc1".
        if (version.len == 0 or std.mem.indexOfNone(u8, version, "0123456789.") != null) continue;
        if (newest == null or versionLessThan(newest.?, version)) newest = b.dupe(version);
    }
    return newest;
}

fn versionLessThan(lhs: []const u8, rhs: []const u8) bool {
    var lhs_parts = std.mem.tokenizeScalar(u8, lhs, '.');
    var rhs_parts = std.mem.tokenizeScalar(u8, rhs, '.');
    while (true) {
        const lhs_part = lhs_parts.next() orelse return rhs_parts.next() != null;
        const rhs_part = rhs_parts.next() orelse return false;
        const lhs_number = std.fmt.parseUnsigned(u64, lhs_part, 10) catch 0;
        const rhs_number = std.fmt.parseUnsigned(u64, rhs_part, 10) catch 0;
        if (lhs_number != rhs_number) return lhs_number < rhs_number;
    }
}

/// "35.0.1" -> 35
fn leadingNumber(version: []const u8) u64 {
    var parts = std.mem.tokenizeScalar(u8, version, '.');
    return std.fmt.parseUnsigned(u64, parts.next() orelse return 0, 10) catch 0;
}
