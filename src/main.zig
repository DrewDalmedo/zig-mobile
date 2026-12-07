//! A small SDL3 app written in Zig. The same source runs on Windows, iOS and
//! Android (and on desktop Linux and macOS).
//!
//! A square bounces around the window. Press it with the mouse or a finger to
//! grab it, drag it around, and let go to throw it.

const std = @import("std");
const builtin = @import("builtin");

/// SDL's C API, translated from src/sdl.h by the build script.
const c = @import("sdl");
/// The app's name, ID and version, from the top of build.zig.
const config = @import("config");

const log = std.log;
const is_android = builtin.abi.isAndroid();

// -- Entry points -----------------------------------------------------------
//
// SDL offers two ways to structure a program: a classic `main` that owns the
// loop, or a set of callbacks that SDL calls. Mobile platforms want to own
// the main loop themselves, so the callback style is the one that works
// everywhere without platform-specific code.

/// Desktop and iOS build an ordinary executable. `SDL_RunApp` does whatever
/// start-up the platform needs (on iOS that is `UIApplicationMain`) and then
/// calls `sdlMain`.
pub fn main(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    return c.SDL_RunApp(argc, argv, sdlMain, null);
}

/// Hands control to SDL, which calls the four `app*` functions below.
///
/// Android has no executable: the app is a shared library that SDL's Java
/// activity loads, and it looks up this function under the name `SDL_main`.
fn sdlMain(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    return c.SDL_EnterAppMainCallbacks(argc, argv, appInit, appIterate, appEvent, appQuit);
}

comptime {
    if (is_android) {
        @export(&sdlMain, .{ .name = "SDL_main" });
    } else {
        @export(&main, .{ .name = "main" });
    }
}

// -- Logging ----------------------------------------------------------------
//
// Route `std.log` and panics through SDL so they end up where each platform
// expects them: logcat on Android, the Xcode/device console on iOS, the
// debugger output on Windows and stderr elsewhere.

pub const std_options: std.Options = .{ .logFn = logToSdl };

fn logToSdl(
    comptime level: log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    var buf: [1024]u8 = undefined;
    const text = std.mem.printSentinel(&buf, prefix ++ format, args, 0) catch "(log message too long)";
    const priority = switch (level) {
        .err => c.SDL_LOG_PRIORITY_ERROR,
        .warn => c.SDL_LOG_PRIORITY_WARN,
        .info => c.SDL_LOG_PRIORITY_INFO,
        .debug => c.SDL_LOG_PRIORITY_DEBUG,
    };
    c.SDL_LogMessage(c.SDL_LOG_CATEGORY_APPLICATION, priority, "%s", text.ptr);
}

pub const panic = std.debug.FullPanic(panicToSdl);

fn panicToSdl(msg: []const u8, first_trace_addr: ?usize) noreturn {
    const len: c_int = @intCast(@min(msg.len, 1024));
    c.SDL_LogMessage(c.SDL_LOG_CATEGORY_APPLICATION, c.SDL_LOG_PRIORITY_CRITICAL, "panic: %.*s", len, msg.ptr);
    std.debug.defaultPanic(msg, first_trace_addr);
}

// -- The app ----------------------------------------------------------------

const Vec2 = @Vector(2, f32);

/// How long, in seconds, pointer movement keeps contributing to the speed the
/// square is thrown at.
const throw_memory = 0.04;

fn seconds(ns: u64) f32 {
    return @as(f32, @floatFromInt(ns)) / std.time.ns_per_s;
}

const App = struct {
    window: *c.SDL_Window,
    renderer: *c.SDL_Renderer,
    last_frame_ns: u64,

    /// Centre of the square, in pixels.
    pos: Vec2,
    /// Pixels per second.
    vel: Vec2,
    hue: f32 = 0.55,

    /// Set while the square is being dragged.
    grab: ?struct {
        /// From the pointer to the centre of the square.
        offset: Vec2,
        last_motion_ns: u64,
    } = null,

    hud: [3][64:0]u8,

    const allocator = std.heap.c_allocator;

    fn create() !*App {
        if (!c.SDL_SetAppMetadata(config.display_name, config.version, config.id)) return error.SdlError;
        if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return error.SdlError;
        errdefer c.SDL_Quit();

        // The size only matters on desktop; on a phone the window is the screen.
        var window: ?*c.SDL_Window = null;
        var renderer: ?*c.SDL_Renderer = null;
        const flags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (!c.SDL_CreateWindowAndRenderer(config.display_name, 480, 800, flags, &window, &renderer)) return error.SdlError;
        errdefer c.SDL_DestroyWindow(window);
        errdefer c.SDL_DestroyRenderer(renderer);
        _ = c.SDL_SetRenderVSync(renderer, 1);

        const app = try allocator.create(App);
        errdefer allocator.destroy(app);
        app.* = .{
            .window = window.?,
            .renderer = renderer.?,
            .last_frame_ns = c.SDL_GetTicksNS(),
            .pos = undefined,
            .vel = undefined,
            .hud = undefined,
        };
        app.pos = app.outputSize() / @as(Vec2, @splat(2));
        app.vel = @as(Vec2, .{ 190, 240 }) * @as(Vec2, @splat(app.scale()));

        const version = c.SDL_GetVersion();
        _ = try std.mem.printSentinel(&app.hud[0], "Zig {s} + SDL {d}.{d}.{d}", .{
            builtin.zig_version_string,
            @divTrunc(version, 1_000_000),
            @mod(@divTrunc(version, 1000), 1000),
            @mod(version, 1000),
        }, 0);
        _ = try std.mem.printSentinel(&app.hud[1], "{s} / {s}", .{
            std.mem.span(c.SDL_GetPlatform()),
            std.mem.span(c.SDL_GetRendererName(renderer)),
        }, 0);
        _ = try std.mem.printSentinel(&app.hud[2], "Drag the square, let go to throw it", .{}, 0);

        log.info("{s}, {s}", .{ std.mem.sliceTo(&app.hud[0], 0), std.mem.sliceTo(&app.hud[1], 0) });
        return app;
    }

    fn destroy(app: *App) void {
        c.SDL_DestroyRenderer(app.renderer);
        c.SDL_DestroyWindow(app.window);
        allocator.destroy(app);
    }

    /// Size of the drawable area in pixels. It changes when a desktop window
    /// is resized and when a phone is rotated.
    fn outputSize(app: *const App) Vec2 {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetRenderOutputSize(app.renderer, &w, &h);
        return .{ @floatFromInt(w), @floatFromInt(h) };
    }

    /// Pixels per density-independent unit: 1 on a standard monitor, 2 to 3
    /// on most phones. Sizes are multiplied by this so the square is roughly
    /// the same physical size everywhere.
    fn scale(app: *const App) f32 {
        const s = c.SDL_GetWindowDisplayScale(app.window);
        return if (s > 0) s else 1;
    }

    fn halfSize(app: *const App) f32 {
        return 44 * app.scale();
    }

    fn handleEvent(app: *App, event: *c.SDL_Event) c.SDL_AppResult {
        // Mouse and touch positions arrive in window coordinates; convert
        // them to the pixel coordinates we draw in.
        _ = c.SDL_ConvertEventToRenderCoordinates(app.renderer, event);

        switch (event.type) {
            c.SDL_EVENT_QUIT => return c.SDL_APP_SUCCESS,

            c.SDL_EVENT_KEY_DOWN => {
                if (event.key.scancode == c.SDL_SCANCODE_ESCAPE) return c.SDL_APP_SUCCESS;
            },

            // SDL also delivers the first finger as mouse events, so this one
            // code path covers the mouse on desktop and touch on phones.
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                const pointer: Vec2 = .{ event.button.x, event.button.y };
                const offset = app.pos - pointer;
                if (@reduce(.Max, @abs(offset)) <= app.halfSize()) {
                    app.grab = .{ .offset = offset, .last_motion_ns = event.button.timestamp };
                    app.vel = .{ 0, 0 };
                }
            },
            c.SDL_EVENT_MOUSE_MOTION => if (app.grab) |*grab| {
                app.pos = @as(Vec2, .{ event.motion.x, event.motion.y }) + grab.offset;

                // Track how fast the pointer is moving, so that the square
                // carries on at that speed when it is let go.
                const dt = seconds(event.motion.timestamp -| grab.last_motion_ns);
                if (dt > 0) {
                    const pointer_vel = @as(Vec2, .{ event.motion.xrel, event.motion.yrel }) / @as(Vec2, @splat(dt));
                    const keep: Vec2 = @splat(@exp(-dt / throw_memory));
                    app.vel = pointer_vel + (app.vel - pointer_vel) * keep;
                    grab.last_motion_ns = event.motion.timestamp;
                }
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => if (app.grab) |grab| {
                // A pointer that rested before letting go drops the square
                // rather than throwing it.
                const rested = seconds(event.button.timestamp -| grab.last_motion_ns);
                app.vel *= @splat(@exp(-rested / throw_memory));
                app.grab = null;
            },

            else => {},
        }
        return c.SDL_APP_CONTINUE;
    }

    fn update(app: *App) void {
        const now = c.SDL_GetTicksNS();
        // Cap the step so the square doesn't teleport after the app was
        // suspended or a window was being dragged.
        const dt = @min(seconds(now - app.last_frame_ns), 0.05);
        app.last_frame_ns = now;

        if (app.grab == null) app.pos += app.vel * @as(Vec2, @splat(dt));

        // Bounce off the edges of the window.
        const half = app.halfSize();
        const size = app.outputSize();
        inline for (0..2) |axis| {
            const min = half;
            const max = @max(min, size[axis] - half);
            if (app.pos[axis] < min or app.pos[axis] > max) {
                app.pos[axis] = std.math.clamp(app.pos[axis], min, max);
                if (app.grab == null) {
                    app.vel[axis] = -app.vel[axis];
                    app.hue = @mod(app.hue + 0.17, 1);
                }
            }
        }
    }

    fn draw(app: *const App) void {
        const r = app.renderer;

        _ = c.SDL_SetRenderDrawColorFloat(r, 0.06, 0.07, 0.10, 1);
        _ = c.SDL_RenderClear(r);

        const half = app.halfSize();
        const rgb = hsvToRgb(app.hue, if (app.grab != null) 0.35 else 0.75, 1);
        _ = c.SDL_SetRenderDrawColorFloat(r, rgb[0], rgb[1], rgb[2], 1);
        _ = c.SDL_RenderFillRect(r, &.{
            .x = app.pos[0] - half,
            .y = app.pos[1] - half,
            .w = half * 2,
            .h = half * 2,
        });

        // Text goes inside the safe area, clear of notches and system bars,
        // and shrinks when the screen is too narrow for the longest line.
        var safe: c.SDL_Rect = .{};
        _ = c.SDL_GetRenderSafeArea(r, &safe);
        const char_size: f32 = c.SDL_DEBUG_TEXT_FONT_CHARACTER_SIZE;
        const line_height = 1.5 * char_size;
        const margin = 8;
        var longest: usize = 0;
        for (&app.hud) |*line| longest = @max(longest, std.mem.sliceTo(line, 0).len);
        const full_width = @as(f32, @floatFromInt(longest)) * char_size + 2 * margin;
        const text_scale = @min(1.5 * app.scale(), @as(f32, @floatFromInt(@max(safe.w, 1))) / full_width);
        _ = c.SDL_SetRenderScale(r, text_scale, text_scale);
        _ = c.SDL_SetRenderDrawColorFloat(r, 0.85, 0.87, 0.92, 1);
        for (&app.hud, 0..) |*line, i| {
            const x = @as(f32, @floatFromInt(safe.x)) / text_scale + margin;
            const y = @as(f32, @floatFromInt(safe.y)) / text_scale + margin + line_height * @as(f32, @floatFromInt(i));
            _ = c.SDL_RenderDebugText(r, x, y, line);
        }
        _ = c.SDL_SetRenderScale(r, 1, 1);

        _ = c.SDL_RenderPresent(r);
    }
};

fn hsvToRgb(h: f32, s: f32, v: f32) [3]f32 {
    var rgb: [3]f32 = undefined;
    for (&rgb, [_]f32{ 0, 2.0 / 3.0, 1.0 / 3.0 }) |*channel, shift| {
        const k = @mod(h + shift, 1) * 6;
        channel.* = v * (1 - s * std.math.clamp(@min(k - 1, 5 - k), 0, 1));
    }
    return rgb;
}

// -- SDL callbacks ----------------------------------------------------------

/// Called once at start-up.
fn appInit(appstate: [*c]?*anyopaque, _: c_int, _: [*c][*c]u8) callconv(.c) c.SDL_AppResult {
    const app = App.create() catch |err| {
        log.err("start-up failed: {t}: {s}", .{ err, c.SDL_GetError() });
        return c.SDL_APP_FAILURE;
    };
    appstate.* = app;
    return c.SDL_APP_CONTINUE;
}

/// Called once per frame.
fn appIterate(appstate: ?*anyopaque) callconv(.c) c.SDL_AppResult {
    const app: *App = @ptrCast(@alignCast(appstate));
    app.update();
    app.draw();
    return c.SDL_APP_CONTINUE;
}

/// Called for every input or system event.
fn appEvent(appstate: ?*anyopaque, event: [*c]c.SDL_Event) callconv(.c) c.SDL_AppResult {
    const app: *App = @ptrCast(@alignCast(appstate));
    return app.handleEvent(event);
}

/// Called once before the process exits. SDL shuts itself down afterwards.
fn appQuit(appstate: ?*anyopaque, _: c.SDL_AppResult) callconv(.c) void {
    // `appstate` is null if `appInit` failed.
    const app: *App = @ptrCast(@alignCast(appstate orelse return));
    app.destroy();
}
