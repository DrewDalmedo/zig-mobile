package com.example.zigmobile;

import org.libsdl.app.SDLActivity;

/**
 * The entry point of the app on Android.
 *
 * All the work is done by SDLActivity, which is part of SDL: it creates the
 * window, loads the native code and calls its SDL_main function on a new
 * thread. The only thing to tell it is which libraries to load.
 */
public class MainActivity extends SDLActivity {
    @Override
    protected String[] getLibraries() {
        // Just libmain.so, which is what build.zig builds from src/main.zig.
        // SDL itself is linked into it, so there is no separate libSDL3.so.
        return new String[] { "main" };
    }
}
