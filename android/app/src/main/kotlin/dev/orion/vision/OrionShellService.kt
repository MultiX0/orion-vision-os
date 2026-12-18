package dev.orion.vision

import android.content.AttributionSource
import android.content.Context
import android.content.ContextWrapper
import android.hardware.display.DisplayManager
import android.os.Build
import android.hardware.display.VirtualDisplay
import android.os.Process
import android.util.Log
import android.view.Surface
import java.io.BufferedReader
import java.io.InputStreamReader

/**
 * Runs inside Shizuku's user service process with the shell UID (M3b).
 * Android lets an app launch activities only onto displays it owns, so the
 * virtual display is created here, owned by the shell, as a public trusted
 * display; the app's texture surface is its sink, and `am start --display`
 * and `input -d` from the same UID put a native app on it and drive it.
 * Nothing here runs without Shizuku; the app never holds the privilege.
 */
class OrionShellService : IOrionShell.Stub {
    private val context: Context?
    private val displays = HashMap<Int, VirtualDisplay>()

    constructor() : super() {
        context = systemContext()?.let { ShellContext(it) }
    }

    @Suppress("unused")
    constructor(ctx: Context) : super() {
        context = ShellContext(ctx)
    }

    /**
     * The display service checks that the package name belongs to the calling
     * UID; this process is the shell, whose package is com.android.shell (as
     * scrcpy's FakeContext reports).
     */
    private class ShellContext(base: Context) : ContextWrapper(base) {
        override fun getPackageName(): String = SHELL_PACKAGE
        override fun getOpPackageName(): String = SHELL_PACKAGE
        override fun getAttributionSource(): AttributionSource {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                return AttributionSource.Builder(Process.myUid()).setPackageName(SHELL_PACKAGE).build()
            }
            return super.getAttributionSource()
        }
    }

    private fun systemContext(): Context? = try {
        val at = Class.forName("android.app.ActivityThread")
        val thread = at.getMethod("systemMain").invoke(null)
        at.getMethod("getSystemContext").invoke(thread) as Context
    } catch (t: Throwable) {
        null
    }

    override fun createDisplay(surface: Surface, width: Int, height: Int, dpi: Int, name: String): Int {
        val ctx = context ?: return -1
        return try {
            val dm = ctx.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
            // Flags of DisplayManager that the SDK hides; the shell UID may set them.
            val flags = FLAG_PUBLIC or FLAG_OWN_CONTENT_ONLY or FLAG_SUPPORTS_TOUCH or FLAG_ROTATES_WITH_CONTENT or
                FLAG_DESTROY_CONTENT_ON_REMOVAL or FLAG_SHOULD_SHOW_SYSTEM_DECORATIONS or FLAG_TRUSTED or
                FLAG_OWN_DISPLAY_GROUP or FLAG_ALWAYS_UNLOCKED or FLAG_TOUCH_FEEDBACK_DISABLED or FLAG_OWN_FOCUS
            val vd = dm.createVirtualDisplay(name, width, height, dpi, surface, flags) ?: return -1
            val id = vd.display.displayId
            displays[id] = vd
            id
        } catch (t: Throwable) {
            -1
        }
    }

    override fun setDisplaySurface(displayId: Int, surface: Surface) {
        displays[displayId]?.surface = surface
    }

    override fun releaseDisplay(displayId: Int) {
        displays.remove(displayId)?.release()
    }

    override fun exec(command: String): String {
        return try {
            val p = ProcessBuilder("sh", "-c", command).redirectErrorStream(true).start()
            val out = BufferedReader(InputStreamReader(p.inputStream)).readText()
            p.waitFor()
            out
        } catch (t: Throwable) {
            "error: ${t.message}"
        }
    }

    override fun destroy() {
        for (d in displays.values) d.release()
        displays.clear()
        System.exit(0)
    }

    companion object {
        private const val TAG = "OrionShell"
        private const val SHELL_PACKAGE = "com.android.shell"
        const val FLAG_PUBLIC = 1 shl 0
        const val FLAG_OWN_CONTENT_ONLY = 1 shl 3
        const val FLAG_SUPPORTS_TOUCH = 1 shl 6
        const val FLAG_ROTATES_WITH_CONTENT = 1 shl 7
        const val FLAG_DESTROY_CONTENT_ON_REMOVAL = 1 shl 8
        const val FLAG_SHOULD_SHOW_SYSTEM_DECORATIONS = 1 shl 9
        const val FLAG_TRUSTED = 1 shl 10
        const val FLAG_OWN_DISPLAY_GROUP = 1 shl 11
        const val FLAG_ALWAYS_UNLOCKED = 1 shl 12
        const val FLAG_TOUCH_FEEDBACK_DISABLED = 1 shl 13
        const val FLAG_OWN_FOCUS = 1 shl 14
    }
}
