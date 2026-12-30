package de.koeven.meeterz.nav

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.os.Build
import androidx.core.app.NotificationCompat
import de.koeven.meeterz.AppState
import de.koeven.meeterz.Diag
import de.koeven.meeterz.R
import de.koeven.meeterz.ev.ChargePlanner
import de.koeven.meeterz.tr
import de.koeven.meeterz.ui.MainActivity

/**
 * Fußweg nach dem Parken (wie iOS WalkOn): Nach einem angenommenen Parkplatz-Vorschlag bietet eine
 * Mitteilung die Fußgänger-Führung für die letzten Meter an.
 */
object WalkOn {
    private fun prefs() = AppState.appContextOrNull()?.getSharedPreferences("walkon", Context.MODE_PRIVATE)

    /** Neue Navigation: altes Ziel (abgebrochene Fahrt) vergessen */
    fun forget() { prefs()?.edit()?.clear()?.apply() }

    /** Neue Autofahrt: Endet die Route ein Stück vor dem Ziel (nur zu Fuß erreichbar), Ziel merken – wie iOS (30.12.) */
    fun planned(name: String, lat: Double, lng: Double, endLat: Double?, endLng: Double?) {
        forget()
        if (endLat == null || endLng == null) return
        val d = ChargePlanner.distance(endLat, endLng, lat, lng)
        if (d < 100) return
        Diag.log("Fußweg vorgemerkt: Route endet ${d.toInt()} m vor $name")
        driving(name, lat, lng)
    }

    /** Parkplatz statt Ziel angesteuert (parkInstead): eigentliches Ziel merken – sonst kein Fußweg (30.12.) */
    fun driving(name: String, lat: Double, lng: Double) {
        prefs()?.edit()?.putString("name", name)?.putFloat("lat", lat.toFloat())?.putFloat("lng", lng.toFloat())
            ?.putLong("at", System.currentTimeMillis())?.apply()
    }

    /** Parken erkannt: Ziel der letzten Fahrt noch ein Stück entfernt → Fußweg anbieten (einmal je Fahrt) */
    fun parked(lat: Double, lng: Double) {
        val p = prefs() ?: return
        val name = p.getString("name", null) ?: return
        val tLat = p.getFloat("lat", 0f).toDouble(); val tLng = p.getFloat("lng", 0f).toDouble()
        val at = p.getLong("at", 0)
        p.edit().clear().apply()
        val meters = ChargePlanner.distance(lat, lng, tLat, tLng)
        if (System.currentTimeMillis() - at > 3 * 3_600_000 || meters < 100 || meters > 2_000) return
        val minutes = maxOf(1, Math.round(meters * 1.3 / 80).toInt())   // ~30 % Umweg, 80 m je Minute
        Diag.log("Fußweg angeboten: ${meters.toInt()} m bis $name")
        val c = AppState.appContextOrNull() ?: return
        val manager = c.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26 && manager.getNotificationChannel("walk") == null) {
            manager.createNotificationChannel(NotificationChannel("walk", tr("Fußweg"), NotificationManager.IMPORTANCE_HIGH))
        }
        val distance = if (meters < 1000) "${Math.round(meters / 10) * 10} m" else String.format(java.util.Locale.getDefault(), "%.1f km", meters / 1000)
        val open = PendingIntent.getActivity(c, 4711, MainActivity.planIntent(c, name, tLat, tLng).putExtra("plan_mode", TravelMode.WALK.key),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        runCatching {
            manager.notify(4711, NotificationCompat.Builder(c, "walk")
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(tr("Zu Fuß weiter zu %@", name))
                .setContentText(tr("Noch %@ · ca. %lld Min. – antippen für den Fußweg", distance, minutes))
                .setContentIntent(open).setAutoCancel(true).build())
        }
    }
}
