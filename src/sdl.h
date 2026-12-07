// The C API surface that gets translated to Zig (see `addTranslateC` in
// build.zig) and imported in main.zig as `@import("sdl")`.

// main.zig provides the platform entry points itself, so tell SDL_main.h not
// to rename `main` or define one for us. We still include it for the
// declarations of SDL_RunApp and SDL_EnterAppMainCallbacks.
#define SDL_MAIN_HANDLED

#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>
