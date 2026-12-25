package com.matchroom.app;

/**
 * Shizuku UserService interface. The implementation (ScreenshotUserService)
 * runs in a shell/root-identity process spawned by Shizuku, not in the app
 * process. It is loaded by class name from the APK; it does not need a
 * <service> entry in AndroidManifest.xml.
 *
 * The PNG is transferred in chunks because a single Binder transaction is
 * limited to ~1 MB and a full-screen PNG is usually larger.
 */
interface IScreenshotService {
    /** Capture the screen as PNG, cache it in the service, return its size. */
    int capture() = 1;

    /** Return up to length bytes of the cached PNG starting at offset. */
    byte[] readChunk(int offset, int length) = 2;

    /** Foreground app package via dumpsys, or empty string. */
    String foregroundPackage() = 3;

    /** GPU busy percent via sysfs, or -1 if unreadable. */
    int gpuBusy() = 4;

    /** Fixed diagnostics commands: 1=gfxinfo(arg=pkg) 2=SF --list 3=SF --latency(arg=layer). */
    String shellFixed(int what, String arg) = 5;

    /** Required by Shizuku: transaction code 16777114 destroys the service. */
    void destroy() = 16777114;
}
