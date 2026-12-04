package com.innovafour.iforevents

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The native side of IForevents error tracking on Android: it records JVM
 * crashes the Dart side cannot see (Kotlin and Java code, plugins, the
 * engine's Java parts) and hands them to Dart on the next launch.
 */
class IforeventsPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var context: android.content.Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "iforevents/errors").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = context
        if (ctx == null) {
            result.error("no_context", "the plugin is not attached", null)
            return
        }
        try {
            when (call.method) {
                "install" -> {
                    CrashReporter.install(ctx, metaFrom(call))
                    result.success(null)
                }
                "update" -> {
                    CrashReporter.update(metaFrom(call))
                    result.success(null)
                }
                "pending" -> result.success(CrashReporter.pending(ctx))
                "delete" -> {
                    CrashReporter.delete(ctx, call.argument<String>("id") ?: "")
                    result.success(null)
                }
                "crash" -> {
                    result.success(null)
                    // On the main thread, after the reply, like a real crash.
                    Handler(Looper.getMainLooper()).post {
                        throw IllegalStateException("IForevents test crash")
                    }
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("iforevents_error", e.message, null)
        }
    }

    private fun metaFrom(call: MethodCall): CrashMeta = CrashMeta(
        release = call.argument<String>("release") ?: "",
        dist = call.argument<String>("dist"),
        environment = call.argument<String>("environment") ?: "production",
        sessionId = call.argument<String>("session_id"),
        userId = call.argument<String>("user_id"),
    )
}
