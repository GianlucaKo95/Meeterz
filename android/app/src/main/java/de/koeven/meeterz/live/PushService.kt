package de.koeven.meeterz.live

import de.koeven.meeterz.tr
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.location.LocationManager
import android.os.Build
import androidx.core.app.NotificationCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import de.koeven.meeterz.AppState
import de.koeven.meeterz.R
import de.koeven.meeterz.auth.AuthRepository
import de.koeven.meeterz.data.Backend
import de.koeven.meeterz.ui.MainActivity
import io.github.jan.supabase.functions.functions
import io.github.jan.supabase.postgrest.postgrest
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** Push über Firebase (iOS: APNs). Sichtbare Mitteilungen und der stille „Standort senden“-Push. */
class PushService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        AppState.scope.launch { register(token) }
    }

    override fun onMessageReceived(message: RemoteMessage) {
        when (message.data["kind"]) {
            // Freund hat die Karte offen und möchte meine aktuelle Position
            "locate" -> sendLocationOnce(this)
            else -> message.notification?.let { show(this, it.title ?: tr("Meeterz"), it.body ?: "") }
        }
        // Neue Anfrage, Nachricht o. Ä.: gleich aktualisieren
        AppState.scope.launch {
            AppState.refreshFriends(); AppState.messages.refresh()
            if (message.data["kind"]?.startsWith("meetup") == true) AppState.meetups.refresh()
        }
    }

    companion object {
        private const val CHANNEL = "meeterz"

        fun available(context: Context) = FirebaseApp.getApps(context).isNotEmpty()

        /** Nach der Anmeldung: Token holen und am Server hinterlegen */
        suspend fun registerCurrent(context: Context) {
            if (!available(context)) return
            runCatching { register(FirebaseMessaging.getInstance().token.await()) }
        }

        private var lastToken: String? = null
        private var inCarJob: kotlinx.coroutines.Job? = null

        /**
         * Im Auto: Nachrichten, „losgefahren“, Einladungen und Zusagen zeigt Android Auto selbst – der Server schickt sie
         * dann nicht zusätzlich aufs Handy (wie iOS, 22.12.). Gilt 15 Min., alle 10 Min. erneuert, solange verbunden.
         */
        fun setInCar(inCar: Boolean) {
            inCarJob?.cancel()
            inCarJob = AppState.scope.launch {
                val token = lastToken ?: runCatching { FirebaseMessaging.getInstance().token.await() }.getOrNull() ?: return@launch
                do {
                    runCatching {
                        Backend.client.postgrest.rpc("set_in_car", buildJsonObject { put("device_token", token); put("in_car", inCar) })
                    }
                    if (!inCar) break
                    kotlinx.coroutines.delay(600_000)
                } while (true)
            }
        }

        private suspend fun register(token: String) {
            lastToken = token
            if (AppState.auth.state.value !is AuthRepository.State.Ready) return
            runCatching {
                Backend.client.postgrest.rpc("register_device", buildJsonObject {
                    put("device_token", token); put("env", "production"); put("platform", "android")
                })
            }
        }

        /** Anderen Nutzer benachrichtigen (wie PushService.notify auf iOS) – Fehler sind egal */
        fun notify(kind: String, target: String, meetupId: String? = null, messageId: String? = null) {
            AppState.scope.launch {
                runCatching {
                    Backend.client.functions.invoke("notify", buildJsonObject {
                        put("kind", kind); put("target", target)
                        meetupId?.let { put("meetup_id", it) }; messageId?.let { put("message_id", it) }
                    })
                }
            }
        }

        /** Freunde bitten, kurz ihren Standort zu senden (stiller Push) */
        fun requestLocations(users: List<String>) {
            if (users.isEmpty()) return
            AppState.scope.launch {
                runCatching { Backend.client.functions.invoke("request_location", buildJsonObject { put("targets", JsonArray(users.map { JsonPrimitive(it) })) }) }
            }
        }

        /**
         * Ein Freund fragt nach meinem Standort: frisch orten statt der letzten bekannten Position (die konnte Minuten
         * alt sein – die Mitfahrer-Erkennung im Auto des Freundes wartete dann vergeblich, wie iOS 09.12.).
         * Die letzte bekannte geht sofort raus, wenn sie jünger als 20 s ist; sonst nach dem frischen Fix (max. ~10 s).
         */
        @SuppressLint("MissingPermission")
        private fun sendLocationOnce(context: Context) {
            val profile = (AppState.auth.state.value as? AuthRepository.State.Ready)?.profile ?: return
            val manager = context.getSystemService(Context.LOCATION_SERVICE) as LocationManager
            fun publish(loc: android.location.Location) {
                AppState.lastLocation = loc
                AppState.scope.launch {
                    AppState.hub.startPublishing(profile.id)
                    AppState.hub.publish(loc, profile.id, profile.sharingEnabled, force = true)
                }
            }
            val last = runCatching {
                listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER).mapNotNull { manager.getLastKnownLocation(it) }.maxByOrNull { it.time }
            }.getOrNull()
            if (last != null && System.currentTimeMillis() - last.time < 20_000) { publish(last); return }
            val provider = if (manager.isProviderEnabled(LocationManager.GPS_PROVIDER)) LocationManager.GPS_PROVIDER else LocationManager.NETWORK_PROVIDER
            val cancel = android.os.CancellationSignal()
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ cancel.cancel() }, 10_000)
            runCatching {
                androidx.core.location.LocationManagerCompat.getCurrentLocation(manager, provider, cancel,
                    androidx.core.content.ContextCompat.getMainExecutor(context)) { fresh ->
                    (fresh ?: last)?.let { publish(it) }
                }
            }.onFailure { last?.let { publish(it) } }
        }

        fun show(context: Context, title: String, body: String) {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (Build.VERSION.SDK_INT >= 26 && manager.getNotificationChannel(CHANNEL) == null) {
                manager.createNotificationChannel(NotificationChannel(CHANNEL, tr("Freunde und Treffen"), NotificationManager.IMPORTANCE_HIGH))
            }
            val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
            manager.notify(System.currentTimeMillis().toInt(), NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(title)
                .setContentText(body)
                .setContentIntent(open)
                .setAutoCancel(true)
                .build())
        }
    }
}
