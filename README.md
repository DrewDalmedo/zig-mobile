# zig-mobile

An example [SDL3](https://libsdl.org) app written in [Zig](https://ziglang.org),
with a single `build.zig` that builds it for **Windows**, **iOS** and
**Android**. Linux and macOS come along for free.

The app is one source file, [`src/main.zig`](src/main.zig): a square bounces
around the screen, and you can grab it with the mouse or a finger and throw it.
There is no Xcode project, no Gradle and no CMake. Zig compiles the app and SDL
itself for every platform, and the build script assembles the iOS app bundle
and the Android APK.

## Building

You need Zig 0.17. The target decides what gets built:

| Target         | Command                                    | Result                       |
| -------------- | ------------------------------------------ | ---------------------------- |
| This computer  | `zig build`                                | `zig-out/bin/zig-mobile`     |
| Windows        | `zig build -Dtarget=x86_64-windows`        | `zig-out/bin/zig-mobile.exe` |
| iOS device     | `zig build -Dtarget=aarch64-ios`           | `zig-out/zig-mobile.app`     |
| iOS simulator  | `zig build -Dtarget=aarch64-ios-simulator` | `zig-out/zig-mobile.app`     |
| Android        | `zig build -Dandroid`                      | `zig-out/zig-mobile.apk`     |

Put `run` after `zig build` to also start the app: directly on a desktop, in
the booted iOS simulator, or on the connected Android device or emulator.
`-Doptimize=fast` or `-Doptimize=small` makes a release build.

The first build of each target downloads SDL and compiles it, which takes a
couple of minutes. After that, builds take seconds.

### Windows

Nothing else to install. The Windows build works from any OS, because Zig
ships what is needed to cross-compile to Windows. `aarch64-windows` works too.

Debug builds open a console window that shows the log; release builds are pure
GUI programs.

### iOS

Needs a Mac with Xcode and its iOS platform installed (Xcode > Settings >
Components). Xcode itself is not used, only the iOS SDK inside it, which the
build script finds with `xcrun`.

```sh
open -a Simulator                                  # boot a simulator
zig build run -Dtarget=aarch64-ios-simulator       # install and start the app
```

On an Intel Mac the simulator target is `x86_64-ios-simulator` (the build
script handles it the same way, but nobody has tried it yet).

To run on a real device, the app bundle has to be signed with your Apple
developer identity, which this example leaves to you. With a development
certificate in your keychain and a provisioning profile for the bundle ID, it
goes roughly like this. Take it as a starting point: these steps have not been
run against this project.

```sh
zig build -Dtarget=aarch64-ios
app=zig-out/zig-mobile.app
cp profile.mobileprovision $app/embedded.mobileprovision
security cms -D -i profile.mobileprovision > profile.plist
/usr/libexec/PlistBuddy -x -c 'Print :Entitlements' profile.plist > entitlements.plist
codesign --force --sign "Apple Development: Your Name (TEAMID)" --entitlements entitlements.plist $app
xcrun devicectl device install app --device <device name or id> $app
```

Change the bundle ID (`app.id` in `build.zig`) to one your profile covers.

### Android

Needs the Android SDK with these packages (install them from Android Studio's
SDK Manager, or with `sdkmanager`), and a JDK (17 or newer):

```sh
sdkmanager "platform-tools" "build-tools;36.0.0" "platforms;android-36" "ndk;28.2.13676358"
```

Newer versions are fine; build tools and platform 35 are the minimum. The
build script looks for the SDK in `ANDROID_HOME` (or `-Dandroid-sdk=<path>`)
and uses the newest versions it finds there. The JDK is taken from `JAVA_HOME`
or `PATH`.

```sh
zig build run -Dandroid                           # APK for all ABIs
zig build run -Dtarget=aarch64-linux-android      # just arm64-v8a: faster to build
zig build run -Dtarget=x86_64-linux-android       # just x86_64: for the emulator on a PC
adb logcat -s SDL SDL/APP                         # see the app's log
```

The APK is signed with a debug key that is generated on first use and kept in
`.zig-cache`. If that key is lost (say, the cache was deleted), Android will
refuse to install over the old app: uninstall it once with
`adb uninstall com.example.zigmobile`. To sign with your own key, pass a
`keystore` to `addApk` in `build.zig`.

## What has been tested

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs these checks on
every pull request and every push to `main`, on GitHub's Linux, Windows and
macOS machines:

- **Desktop.** Builds on all three, and starts the app without a display to
  see that it comes up. The Linux machine also cross-compiles for Windows.
- **Android.** Builds the APK, installs and starts it in an emulator
  (Android 15, x86_64) with `zig build run`, and looks for the app's start-up
  line in the log.
- **iOS.** Builds for devices and for the simulator, installs and starts the
  app in an iPhone simulator with `zig build run`, and looks for the same
  line in its output.

Not tested: real phones and tablets. The `arm64-v8a` half of the APK is built
but has only ever been run as `x86_64`, and the iOS device build has never
been signed and installed.

## How it works

```
build.zig            picks what to build from the target
build.zig.zon        the two SDL dependencies
build/sdl.zig        compiles SDL for iOS and Android
build/ios.zig        iOS SDK lookup, app bundle, simulator
build/android.zig    Android SDK/NDK lookup, APK packaging, adb
src/main.zig         the app
src/sdl.h            the SDL headers that main.zig sees
android/             manifest, resources and the Java activity
```

**One entry point.** The app uses SDL's
[main callbacks](https://wiki.libsdl.org/SDL3/README-main-functions): instead of
a `main` with a loop in it, it gives SDL four functions (init, event, iterate,
quit). That is what lets the same code run on iOS and Android, where the OS
owns the main loop. `main.zig` exports `main` on desktop and iOS, and
`SDL_main` on Android, where the app is a shared library rather than an
executable.

**SDL's C API in Zig.** `build.zig` runs Zig's translate-c on `src/sdl.h`, and
`main.zig` imports the result as `@import("sdl")`.

**SDL from two places.** For desktop targets, the build uses
[castholm/SDL](https://github.com/castholm/SDL), SDL ported to the Zig build
system. It does not cover iOS and Android, so for those `build/sdl.zig`
compiles the official SDL sources directly, with the ready-made build
configurations and source lists that SDL keeps for its Xcode and Android
builds. Both are SDL 3.4.

**iOS.** Zig links the executable against the iOS SDK. An app bundle is just
a directory with the executable and an `Info.plist`, which `build/ios.zig`
writes.

**Android.** An Android app starts in Java. SDL provides the activity
(`SDLActivity`), which loads the native code as a shared library,
`libmain.so`, and calls its `SDL_main`. Zig builds that library, with SDL
linked into it, once per ABI (`arm64-v8a` and `x86_64`). `build/android.zig`
then does what Gradle would otherwise do, by running the SDK's tools: `aapt2`
for the manifest and resources, `javac` and `d8` for the Java code, then `jar`,
`zipalign` and `apksigner` to package, align and sign the APK.

## Making it yours

- The name, ID and version are at the top of `build.zig`. On Android the ID
  also appears in `android/AndroidManifest.xml` and as the package of
  `MainActivity.java` (and so in its path).
- The minimum OS versions are at the top of `build/ios.zig` (iOS 15) and
  `build/android.zig` (Android 7.0, API 24).
- To use more of SDL's headers, or other C libraries, add them to `src/sdl.h`.
