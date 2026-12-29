package de.koeven.meeterz.data

import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import de.koeven.meeterz.AppState
import de.koeven.meeterz.Diag
import de.koeven.meeterz.auth.AuthRepository
import de.koeven.meeterz.live.PushService
import io.github.jan.supabase.postgrest.postgrest
import kotlinx.serialization.Serializable

/**
 * Einladen per Link (wie iOS Invite, 29.12.): Link schicken → Freund tippt → App laden → anmelden → die Anfrage geht
 * von selbst an den Einladenden. Die Einladungsseite meldet den Klick; nach dem Anlegen des Kontos löst
 * [claimAfterSignUp] ihn ein (gleiche IP, Supabase claim_invite), sonst den Link aus der Zwischenablage. Ist die App
 * schon da, öffnet der Link sie direkt (meeterz://invite?von=…).
 */
object Invite {
    fun link(handle: String) = "https://gianlucako95.github.io/Meeterz/einladung.html?von=$handle"

    /** Benutzername aus meeterz://invite?von=… oder dem Link der Einladungsseite */
    fun handle(uri: Uri?): String? {
        if (uri == null || (uri.host != "invite" && uri.path?.endsWith("einladung.html") != true)) return null
        val h = uri.getQueryParameter("von").orEmpty().lowercase().filter { it.isLetterOrDigit() || it == '_' }
        return h.takeIf { it.length >= 3 }
    }

    suspend fun accept(handle: String) {
        val me = (AppState.auth.state.value as? AuthRepository.State.Ready)?.profile?.handle
        if (handle == me) return
        val ok = AppState.sendFriendRequest(handle)
        Diag.log("Einladung von @$handle: Anfrage ${if (ok) "gesendet" else "fehlgeschlagen"}")
    }

    @Serializable private data class Claimed(val inviter: String, val handle: String)

    /** Direkt nach dem Anlegen des Kontos */
    suspend fun claimAfterSignUp() {
        val row = runCatching { de.koeven.meeterz.data.Backend.client.postgrest.rpc("claim_invite").decodeList<Claimed>() }
            .getOrNull()?.firstOrNull()
        if (row != null) {
            Diag.log("Einladung von @${row.handle} erkannt (gleiches Netz) – Anfrage gesendet")
            AppState.refreshFriends()
            PushService.notify("friend_request", row.inviter)
            return
        }
        // Ersatz: Link aus der Zwischenablage, den die Einladungsseite beim Laden dort abgelegt hat
        val clip = (AppState.appContextOrNull()?.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager)?.primaryClip
        val text = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString()
        val handle = text?.let { handle(runCatching { Uri.parse(it.trim()) }.getOrNull()) }
        if (handle == null) { Diag.log("Keine Einladung gefunden"); return }
        accept(handle)
    }
}
