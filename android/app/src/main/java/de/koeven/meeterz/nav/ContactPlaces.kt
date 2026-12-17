package de.koeven.meeterz.nav

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.provider.ContactsContract.CommonDataKinds.StructuredPostal
import androidx.core.content.ContextCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Kontakte als Ziel: „Mama“ eintippen → „Mama (Privat)“ mit ihrer Adresse (wie iOS, 17.12.). Gelesen werden nur Name und
 * Adressen; nichts verlässt das Gerät. Nach der Berechtigung gefragt wird nur in der Suche am Handy, nie im Auto.
 */
object ContactPlaces {
    private val geocoded = mutableMapOf<String, Pair<Double, Double>>()

    fun allowed(c: Context) = ContextCompat.checkSelfPermission(c, Manifest.permission.READ_CONTACTS) == PackageManager.PERMISSION_GRANTED

    /** Einmal gefragt? (Danach nicht bei jeder Suche erneut) */
    fun shouldAsk(c: Context): Boolean {
        val prefs = c.getSharedPreferences("app", Context.MODE_PRIVATE)
        if (allowed(c) || prefs.getBoolean("contacts.asked", false)) return false
        prefs.edit().putBoolean("contacts.asked", true).apply()
        return true
    }

    /** Kontakte, deren Name passt, je Adresse ein Treffer (höchstens 8) */
    @Suppress("DEPRECATION")
    suspend fun search(query: String): List<PlaceSearch.Place> = withContext(Dispatchers.IO) {
        val context = de.koeven.meeterz.AppState.appContextOrNull() ?: return@withContext emptyList()
        if (query.length < 3 || !allowed(context)) return@withContext emptyList()
        val found = mutableListOf<Pair<String, String>>()   // Name (Art), Adresse
        runCatching {
            context.contentResolver.query(
                StructuredPostal.CONTENT_URI,
                arrayOf(StructuredPostal.DISPLAY_NAME, StructuredPostal.FORMATTED_ADDRESS, StructuredPostal.TYPE, StructuredPostal.LABEL),
                "${StructuredPostal.DISPLAY_NAME} LIKE ?", arrayOf("%$query%"), "${StructuredPostal.DISPLAY_NAME} ASC"
            )?.use { c ->
                while (c.moveToNext() && found.size < 8) {
                    val name = c.getString(0) ?: continue
                    val address = c.getString(1)?.replace("\n", ", ")?.takeIf { it.isNotBlank() } ?: continue
                    val kind = StructuredPostal.getTypeLabel(context.resources, c.getInt(2), c.getString(3))?.toString()
                    found += (if (kind.isNullOrBlank()) name else "$name ($kind)") to address
                }
            }
        }
        if (!android.location.Geocoder.isPresent()) return@withContext emptyList()
        val geocoder = android.location.Geocoder(context, java.util.Locale.getDefault())
        found.mapNotNull { (name, address) ->
            val point = geocoded[address] ?: runCatching { geocoder.getFromLocationName(address, 1)?.firstOrNull() }.getOrNull()
                ?.let { it.latitude to it.longitude }?.also { geocoded[address] = it }
            point?.let { PlaceSearch.Place(name, address, it.first, it.second) }
        }
    }
}
