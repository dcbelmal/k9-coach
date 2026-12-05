package pl.k9coach.app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.view.View
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * 0.29.1: karta aktywnego spaceru / treningu na ekranie blokady.
 *
 * Trzy warianty, nigdy łączone w jednym powiadomieniu:
 *  1. Android Live Updates (Android 16+, gdy system i użytkownik pozwalają –
 *     NotificationManager.canPostPromotedNotifications). Live Update NIE może
 *     mieć własnego widoku (RemoteViews) ani być „colorized” – to systemowy
 *     szablon BigText z chronometrem i chipem na pasku stanu.
 *  2. Własny widok RemoteViews z DecoratedCustomViewStyle (pozostałe telefony,
 *     także Xiaomi HyperOS) – duży czas, dystans Twój i psa, tempo, kropki GPS
 *     i LoRa/Bluetooth. Nagłówek i przycisk Pauza/Wznów rysuje system.
 *  3. Zwykłe powiadomienie BigText – gdy wariant 2 się nie uda.
 *
 * Zawsze to samo id ([ID]) co powiadomienie usługi lokalizacji (geolocator),
 * więc karta zastępuje je zamiast dodawać kolejne. Treść odświeża Flutter
 * (co 5 s); identyczna treść nie jest wysyłana ponownie (bateria).
 */
object ActivityCard {
    const val ID = 75415
    const val CHANNEL = "k9_training_live"
    const val ACTION = "pl.k9coach.app.ACTIVITY_CARD"
    const val EXTRA_CMD = "valkor_card_cmd"
    const val CMD_PAUSE = "pauza"
    const val CMD_RESUME = "wznow"
    const val CMD_OPEN = "otworz"

    /** Wymuszony wariant (testy na telefonie): null = automatycznie. */
    var forced: String? = null
    private var lastKey: String? = null
    var lastMode: String = ""
        private set

    private const val GREEN = 0xFF34C759.toInt()
    private const val YELLOW = 0xFFFFC53D.toInt()
    private const val RED = 0xFFFF453A.toInt()
    private const val GREY = 0xFF9A9AA1.toInt()
    private const val ORANGE = 0xFFF5821F.toInt()

    private fun level(s: String?) = when (s) {
        "ok" -> GREEN
        "warn" -> YELLOW
        "bad" -> RED
        else -> GREY
    }

    /** Czy system przyjmie Live Update od aplikacji (Android 16+, zgoda użytkownika). */
    fun liveUpdatesAvailable(ctx: Context): Boolean {
        if (Build.VERSION.SDK_INT < 36) return false
        return try {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            val m = nm.javaClass.getMethod("canPostPromotedNotifications")
            m.invoke(nm) as? Boolean ?: false
        } catch (_: Throwable) {
            false
        }
    }

    fun info(ctx: Context): Map<String, Any> = mapOf(
        "sdk" to Build.VERSION.SDK_INT,
        "manufacturer" to Build.MANUFACTURER,
        "liveUpdates" to liveUpdatesAvailable(ctx),
        "notificationsEnabled" to NotificationManagerCompat.from(ctx).areNotificationsEnabled(),
        "lastMode" to lastMode,
    )

    private fun ensureChannel(ctx: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val nm = ctx.getSystemService(NotificationManager::class.java)
        if (nm.getNotificationChannel(CHANNEL) != null) return
        val ch = NotificationChannel(CHANNEL, "Trening na żywo", NotificationManager.IMPORTANCE_DEFAULT)
        ch.description = "Czas i dystans trwającego treningu"
        ch.setSound(null, null)
        ch.enableVibration(false)
        ch.lockscreenVisibility = android.app.Notification.VISIBILITY_PUBLIC
        nm.createNotificationChannel(ch)
    }

    private fun pending(ctx: Context, cmd: String, code: Int): PendingIntent {
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        return if (cmd == CMD_OPEN) {
            val i = Intent(ctx, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                .putExtra(EXTRA_CMD, cmd)
            PendingIntent.getActivity(ctx, code, i, flags)
        } else {
            // Pauza/Wznów bez odblokowania telefonu: broadcast do odbiornika w MainActivity.
            val i = Intent(ACTION).setPackage(ctx.packageName).putExtra(EXTRA_CMD, cmd)
            PendingIntent.getBroadcast(ctx, code, i, flags)
        }
    }

    /** Pokazuje lub odświeża kartę. Zwraca użyty wariant: live_update / wlasny_widok / standard. */
    fun show(ctx: Context, d: Map<String, Any?>): String {
        // Czas biegnie w chronometrze – sam upływ czasu nie wymaga ponownego wysłania.
        val key = (if (d["paused"] == true) d else d - "elapsedMs").toString()
        if (key == lastKey && lastMode.isNotEmpty()) return lastMode
        ensureChannel(ctx)
        val want = forced ?: (d["force"] as? String)
        val mode = when {
            want == "standard" -> "standard"
            want == "wlasny_widok" -> "wlasny_widok"
            want == "live_update" || liveUpdatesAvailable(ctx) -> "live_update"
            else -> "wlasny_widok"
        }
        val used = try {
            post(ctx, build(ctx, d, mode))
            mode
        } catch (e: Throwable) {
            post(ctx, build(ctx, d, "standard"))
            "standard"
        }
        lastKey = key
        lastMode = used
        return used
    }

    fun cancel(ctx: Context) {
        lastKey = null
        NotificationManagerCompat.from(ctx).cancel(ID)
    }

    @Suppress("MissingPermission")
    private fun post(ctx: Context, n: android.app.Notification) {
        NotificationManagerCompat.from(ctx).notify(ID, n)
    }

    private fun s(d: Map<String, Any?>, k: String) = (d[k] as? String)?.takeIf { it.isNotEmpty() }

    private fun build(ctx: Context, d: Map<String, Any?>, mode: String): android.app.Notification {
        val paused = d["paused"] == true
        val elapsedMs = (d["elapsedMs"] as? Number)?.toLong() ?: 0L
        val state = s(d, "state") ?: ""
        val timeLabel = s(d, "timeLabel") ?: ""
        val timeText = s(d, "timeText") ?: ""
        val user = s(d, "user") ?: "0 m"
        val userLabel = s(d, "userLabel") ?: ""
        val dog = s(d, "dog")
        val dogLabel = s(d, "dogLabel") ?: ""
        val pace = s(d, "pace") ?: "—"
        val paceLabel = s(d, "paceLabel") ?: ""
        val dogName = s(d, "dogName")
        val gpsLevel = s(d, "gpsLevel")
        val link = s(d, "link")
        val linkLevel = s(d, "linkLevel")
        val short = s(d, "short") ?: ""
        val gpsLabel = s(d, "gpsLabel") ?: "GPS"
        val actionLabel = if (paused) (s(d, "resumeLabel") ?: "Wznów") else (s(d, "pauseLabel") ?: "Pauza")
        val title = s(d, "title") ?: state
        val text = s(d, "text") ?: ""

        val b = NotificationCompat.Builder(ctx, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_valkor)
            .setColor(ORANGE)
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_WORKOUT)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setContentIntent(pending(ctx, CMD_OPEN, 1))
            .addAction(0, actionLabel, pending(ctx, if (paused) CMD_RESUME else CMD_PAUSE, 2))
            .setContentTitle(title)
            .setContentText(text)
        if (paused) {
            b.setShowWhen(false).setUsesChronometer(false)
        } else {
            b.setShowWhen(true).setUsesChronometer(true).setWhen(System.currentTimeMillis() - elapsedMs)
        }

        // Linia stanu z kolorowymi kropkami (Live Update i wariant awaryjny).
        fun statusLine(): CharSequence {
            val sb = SpannableStringBuilder()
            fun dot(c: Int) {
                val st = sb.length
                sb.append("●")
                sb.setSpan(ForegroundColorSpan(c), st, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            }
            if (gpsLevel != null) {
                dot(level(gpsLevel)); sb.append(" ").append(gpsLabel)
            }
            if (link != null) {
                sb.append("   "); dot(level(linkLevel)); sb.append(" ").append(link)
            }
            if (short.isNotEmpty()) sb.append(" · ").append(short)
            return sb
        }

        when (mode) {
            "live_update" -> {
                // Live Update: tylko szablon systemowy (bez RemoteViews, bez colorized).
                val big = SpannableStringBuilder()
                big.append(s(d, "distLine") ?: user)
                if (gpsLevel != null || link != null) big.append("\n").append(statusLine())
                b.setStyle(NotificationCompat.BigTextStyle().bigText(big).setBigContentTitle(title))
                    .setRequestPromotedOngoing(true)
                if (paused) b.setShortCriticalText(s(d, "chipPaused") ?: "II")
            }
            "wlasny_widok" -> {
                val small = RemoteViews(ctx.packageName, R.layout.valkor_card_small)
                val large = RemoteViews(ctx.packageName, R.layout.valkor_card_big)
                val base = SystemClock.elapsedRealtime() - elapsedMs
                for (v in listOf(small, large)) {
                    v.setChronometer(R.id.vc_time, base, null, !paused)
                    v.setTextColor(R.id.vc_gps_dot, level(gpsLevel))
                    v.setTextViewText(R.id.vc_gps, gpsLabel)
                    v.setTextViewText(R.id.vc_short, short)
                    val trackerVis = if (gpsLevel == null) View.GONE else View.VISIBLE
                    v.setViewVisibility(R.id.vc_gps_dot, trackerVis)
                    v.setViewVisibility(R.id.vc_gps, trackerVis)
                    val linkVis = if (link == null) View.GONE else View.VISIBLE
                    v.setViewVisibility(R.id.vc_link_dot, linkVis)
                    v.setViewVisibility(R.id.vc_link, linkVis)
                    v.setTextColor(R.id.vc_link_dot, level(linkLevel))
                    v.setTextViewText(R.id.vc_link, link ?: "")
                }
                small.setTextViewText(R.id.vc_distances, s(d, "distLine") ?: user)
                large.setTextViewText(R.id.vc_state, state)
                large.setTextColor(R.id.vc_state_dot, if (paused) YELLOW else GREEN)
                large.setTextViewText(R.id.vc_time_label, timeLabel)
                large.setTextViewText(R.id.vc_user_label, userLabel)
                large.setTextViewText(R.id.vc_user, user)
                large.setViewVisibility(R.id.vc_col_dog, if (dog == null) View.GONE else View.VISIBLE)
                large.setTextViewText(R.id.vc_dog_label, dogLabel)
                large.setTextViewText(R.id.vc_dog, dog ?: "")
                large.setTextViewText(R.id.vc_pace_label, paceLabel)
                large.setTextViewText(R.id.vc_pace, pace)
                large.setViewVisibility(R.id.vc_dog_name, if (dogName == null) View.GONE else View.VISIBLE)
                large.setTextViewText(R.id.vc_dog_name, dogName ?: "")
                if (paused && timeText.isNotEmpty()) {
                    // Chronometr zatrzymany pokazuje wartość z chwili rysowania – dokładnie czas treningu.
                    large.setChronometer(R.id.vc_time, base, null, false)
                }
                b.setStyle(NotificationCompat.DecoratedCustomViewStyle())
                    .setCustomContentView(small)
                    .setCustomBigContentView(large)
                    // Ekran blokady z ukrytą treścią / systemy bez własnych widoków: wersja standardowa.
                    .setPublicVersion(build(ctx, d, "standard"))
            }
            else -> {
                val big = SpannableStringBuilder()
                big.append(s(d, "distLine") ?: user)
                if (gpsLevel != null || link != null) big.append("\n").append(statusLine())
                b.setStyle(NotificationCompat.BigTextStyle().bigText(big).setBigContentTitle(title))
            }
        }
        return b.build()
    }
}
