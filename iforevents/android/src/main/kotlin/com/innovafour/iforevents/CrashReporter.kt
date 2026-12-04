package com.innovafour.iforevents

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

/** What every crash of this launch is reported with. */
data class CrashMeta(
    val release: String,
    val dist: String?,
    val environment: String,
    val sessionId: String?,
    val userId: String?,
)

/**
 * Catches uncaught JVM exceptions, writes each as an error event (the
 * format of `POST /v1/events/error`) to the app's files, then lets the
 * previous handler (Android's, which kills the process) run. The Dart side
 * sends the files on the next launch and deletes them.
 */
object CrashReporter {
    private const val DIR = "iforevents/crashes"
    private const val MAX_FILES = 10
    private const val MAX_FRAMES = 100
    private const val MAX_CAUSES = 5

    @Volatile private var meta: CrashMeta? = null
    @Volatile private var installed = false
    private var appContext: Context? = null

    private val notInApp = listOf(
        "java.", "javax.", "jdk.", "sun.", "kotlin.", "kotlinx.", "android.", "androidx.",
        "com.android.", "dalvik.", "libcore.", "com.google.android.", "io.flutter.", "org.json.",
    )

    @Synchronized
    fun install(context: Context, meta: CrashMeta) {
        this.meta = meta
        appContext = context.applicationContext
        if (installed) return
        installed = true
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                write(thread, error)
            } catch (_: Throwable) {
                // Never get in the way of the crash itself.
            }
            if (previous != null) {
                previous.uncaughtException(thread, error)
            } else {
                android.os.Process.killProcess(android.os.Process.myPid())
                kotlin.system.exitProcess(10)
            }
        }
    }

    fun update(meta: CrashMeta) {
        this.meta = meta
    }

    /** The crashes written by earlier launches: `{id, json}`, oldest first. */
    fun pending(context: Context): List<Map<String, String>> {
        val dir = File(context.filesDir, DIR)
        val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".json") } ?: return emptyList()
        return files.sortedBy { it.lastModified() }.mapNotNull { f ->
            try {
                mapOf("id" to f.name.removeSuffix(".json"), "json" to f.readText())
            } catch (_: Exception) {
                f.delete()
                null
            }
        }
    }

    fun delete(context: Context, id: String) {
        if (id.isEmpty() || id.contains('/') || id.contains("..")) return
        File(File(context.filesDir, DIR), "$id.json").delete()
    }

    private fun write(thread: Thread, error: Throwable) {
        val context = appContext ?: return
        val dir = File(context.filesDir, DIR)
        if (!dir.exists() && !dir.mkdirs()) return
        val existing = dir.listFiles { f -> f.name.endsWith(".json") }?.sortedBy { it.lastModified() } ?: emptyList()
        // A crash loop must not fill the disk: keep the newest few.
        existing.dropLast(MAX_FILES - 1).forEach { it.delete() }
        val id = UUID.randomUUID().toString()
        val event = eventFor(context, thread, error, id)
        val tmp = File(dir, "$id.tmp")
        tmp.writeText(event.toString())
        tmp.renameTo(File(dir, "$id.json"))
    }

    fun eventFor(context: Context, thread: Thread, error: Throwable, id: String): JSONObject {
        val m = meta
        val event = JSONObject()
        event.put("event_id", id)
        event.put("timestamp", isoNow())
        event.put("level", "fatal")
        event.put("platform", "java")
        if (m != null) {
            if (m.release.isNotEmpty()) event.put("release", m.release)
            m.dist?.let { event.put("dist", it) }
            event.put("environment", m.environment)
            m.sessionId?.let { event.put("session_id", it) }
            m.userId?.let { event.put("user", JSONObject().put("id", it)) }
        }
        event.put("exception", exceptions(error, context.packageName))
        event.put("contexts", contexts(context))
        event.put("extra", JSONObject().put("thread", thread.name))
        return event
    }

    /** The exception and its causes, oldest cause first. */
    private fun exceptions(error: Throwable, appPackage: String): JSONArray {
        val chain = mutableListOf<Throwable>()
        var current: Throwable? = error
        while (current != null && chain.size <= MAX_CAUSES && current !in chain) {
            chain.add(current)
            current = current.cause
        }
        val values = JSONArray()
        chain.asReversed().forEachIndexed { index, t ->
            val isTop = index == chain.size - 1
            val ex = JSONObject()
            ex.put("type", t.javaClass.name)
            ex.put("value", t.message ?: "")
            ex.put(
                "mechanism",
                JSONObject().put("type", if (isTop) "UncaughtExceptionHandler" else "chained").put("handled", false),
            )
            ex.put("stacktrace", JSONObject().put("frames", frames(t.stackTrace, appPackage)))
            values.put(ex)
        }
        return values
    }

    private fun frames(trace: Array<StackTraceElement>, appPackage: String): JSONArray {
        val frames = JSONArray()
        // Java traces are newest first; the api wants oldest first.
        for (el in trace.take(MAX_FRAMES).asReversed()) {
            val f = JSONObject()
            f.put("module", el.className)
            f.put("function", el.methodName)
            el.fileName?.let { f.put("filename", it) }
            if (el.lineNumber >= 0) f.put("lineno", el.lineNumber)
            if (el.isNativeMethod) f.put("native", true)
            val inApp = el.className.startsWith("$appPackage.") || notInApp.none { el.className.startsWith(it) }
            f.put("in_app", inApp)
            f.put("platform", "java")
            frames.put(f)
        }
        return frames
    }

    private fun contexts(context: Context): JSONObject {
        val contexts = JSONObject()
        contexts.put(
            "device",
            JSONObject()
                .put("type", "mobile")
                .put("manufacturer", Build.MANUFACTURER)
                .put("brand", Build.BRAND)
                .put("model", Build.MODEL)
                .put("arch", Build.SUPPORTED_ABIS.firstOrNull() ?: ""),
        )
        contexts.put("os", JSONObject().put("name", "Android").put("version", Build.VERSION.RELEASE).put("api_level", Build.VERSION.SDK_INT))
        try {
            val info = context.packageManager.getPackageInfo(context.packageName, 0)
            @Suppress("DEPRECATION")
            val build = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode.toString() else info.versionCode.toString()
            contexts.put(
                "app",
                JSONObject().put("identifier", context.packageName).put("version", info.versionName ?: "").put("build", build),
            )
        } catch (_: PackageManager.NameNotFoundException) {
            contexts.put("app", JSONObject().put("identifier", context.packageName))
        }
        return contexts
    }

    private fun isoNow(): String {
        val format = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        format.timeZone = TimeZone.getTimeZone("UTC")
        return format.format(Date())
    }
}
