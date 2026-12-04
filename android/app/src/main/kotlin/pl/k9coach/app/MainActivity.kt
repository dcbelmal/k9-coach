package pl.k9coach.app

import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        installCrashRecorder()
        super.onCreate(savedInstanceState)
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
