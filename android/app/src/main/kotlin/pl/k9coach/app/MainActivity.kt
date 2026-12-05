package pl.k9coach.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter

class MainActivity : FlutterActivity() {
    private var cardChannel: MethodChannel? = null
    private var cardReceiver: BroadcastReceiver? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        installCrashRecorder()
        super.onCreate(savedInstanceState)
        registerCardReceiver()
    }

    override fun onDestroy() {
        cardReceiver?.let { runCatching { unregisterReceiver(it) } }
        cardReceiver = null
        super.onDestroy()
    }

    // 0.29.1: karta aktywności na ekranie blokady (ActivityCard) – kanał z Flutterem.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "valkor/activity_card")
        ch.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "show" -> {
                        @Suppress("UNCHECKED_CAST")
                        val d = call.arguments as? Map<String, Any?> ?: emptyMap()
                        result.success(ActivityCard.show(applicationContext, d))
                    }
                    "cancel" -> {
                        ActivityCard.cancel(applicationContext)
                        result.success(null)
                    }
                    "info" -> result.success(ActivityCard.info(applicationContext))
                    "force" -> {
                        ActivityCard.forced = call.arguments as? String
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Throwable) {
                result.error("karta", e.toString(), null)
            }
        }
        cardChannel = ch
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.getStringExtra(ActivityCard.EXTRA_CMD)?.let { cardChannel?.invokeMethod("command", it) }
    }

    // Pauza / Wznów z karty bez odblokowania telefonu (broadcast tylko z tej aplikacji).
    private fun registerCardReceiver() {
        val r = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                i.getStringExtra(ActivityCard.EXTRA_CMD)?.let { cardChannel?.invokeMethod("command", it) }
            }
        }
        val f = IntentFilter(ActivityCard.ACTION)
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(r, f, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(r, f)
        }
        cardReceiver = r
    }

    // 0.28.1: zapis przyczyny nagłego zamknięcia aplikacji (np. w trakcie
    // aktualizacji firmware obroży), żeby pokazać ją po ponownym uruchomieniu.
    // Plik: filesDir/valkor_last_crash.txt (= getApplicationSupportDirectory w Dart).
    private fun installCrashRecorder() {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        if (previous is CrashRecorder) return
        Thread.setDefaultUncaughtExceptionHandler(CrashRecorder(filesDir, previous))
    }

    private class CrashRecorder(
        private val dir: File,
        private val next: Thread.UncaughtExceptionHandler?,
    ) : Thread.UncaughtExceptionHandler {
        override fun uncaughtException(t: Thread, e: Throwable) {
            try {
                val sw = StringWriter()
                e.printStackTrace(PrintWriter(sw))
                val text = "${System.currentTimeMillis()}\n${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL} " +
                    "Android ${android.os.Build.VERSION.RELEASE} (API ${android.os.Build.VERSION.SDK_INT})\n" +
                    "thread ${t.name}\n" + sw.toString().take(6000)
                File(dir, "valkor_last_crash.txt").writeText(text)
            } catch (_: Throwable) {
            }
            next?.uncaughtException(t, e)
        }
    }
}
