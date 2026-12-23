package de.koeven.meeterz.nav

import android.content.Context
import com.mapbox.common.NetworkRestriction
import com.mapbox.common.TileRegionLoadOptions
import com.mapbox.common.TileStore
import com.mapbox.geojson.Geometry
import com.mapbox.geojson.LineString
import com.mapbox.geojson.Point
import com.mapbox.geojson.Polygon
import com.mapbox.maps.GlyphsRasterizationMode
import com.mapbox.maps.OfflineManager
import com.mapbox.maps.Style
import com.mapbox.maps.StylePackLoadOptions
import com.mapbox.maps.TilesetDescriptorOptions
import com.mapbox.navigation.core.lifecycle.MapboxNavigationApp
import com.mapbox.turf.TurfMeasurement
import de.koeven.meeterz.AppState
import de.koeven.meeterz.Diag
import de.koeven.meeterz.tr
import de.koeven.meeterz.ui.UiPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * Offline-Karten (wie iOS OfflineMaps): Karte und Navigationsdaten aufs Gerät, damit Führung und Neuberechnung ohne Netz
 * weiterlaufen. Zuhause/Arbeit (25 km) automatisch nur über WLAN alle 30 Tage, Routenkorridor beim Start einer
 * Autofahrt, Umgebung (50 km) von Hand in den Einstellungen. Alles im gemeinsamen TileStore von Karte und Navigation.
 */
object OfflineMaps {
    data class Region(val id: String, val bytes: Long, val complete: Boolean)

    private val _regions = MutableStateFlow<List<Region>>(emptyList())
    val regions: StateFlow<List<Region>> = _regions
    private val _loading = MutableStateFlow<Map<String, Double>>(emptyMap())
    val loading: StateFlow<Map<String, Double>> = _loading

    private val tileStore by lazy { TileStore.create() }
    private val offline by lazy { OfflineManager() }
    private val tasks = mutableMapOf<String, com.mapbox.common.Cancelable>()

    private fun prefs() = AppState.appContextOrNull()?.getSharedPreferences("offline", Context.MODE_PRIVATE)
    private fun styleUri() = if (UiPreferences.mapStyle.value == "satellite") Style.STANDARD_SATELLITE else Style.STANDARD

    /** Nach dem Laden der Favoriten: Zuhause und Arbeit, wenn älter als 30 Tage oder verschoben */
    fun refreshFavorites() {
        val p = prefs() ?: return
        for (fav in AppState.favorites.items.value.filter { it.kind == "home" || it.kind == "work" }) {
            val id = fav.kind
            val stamp = "$id|${"%.3f,%.3f".format(java.util.Locale.US, fav.lat, fav.lng)}"
            if (p.getString(id, null) == stamp && System.currentTimeMillis() - p.getLong("$id.at", 0) < 30L * 86_400_000) continue
            load(id, circle(fav.lat, fav.lng, 25_000.0), 14, wifiOnly = true) { ok ->
                if (ok) p.edit().putString(id, stamp).putLong("$id.at", System.currentTimeMillis()).apply()
            }
        }
    }

    /** Start einer Autofahrt: Kacheln entlang der Route (ab 5 km) */
    fun route(line: LineString?) {
        if (line == null || line.coordinates().size < 2 || TurfMeasurement.length(line, "meters") < 5_000) return
        load("route", line, 16, wifiOnly = false)
    }

    fun loadAround(lat: Double, lng: Double) = load("area-${System.currentTimeMillis() / 1000}", circle(lat, lng, 50_000.0), 14, wifiOnly = false)

    fun remove(id: String) {
        tasks.remove(id)?.cancel()
        tileStore.removeTileRegion(id)
        if (id == "home" || id == "work") prefs()?.edit()?.remove(id)?.apply()
        refresh()
    }

    fun refresh() {
        tileStore.getAllTileRegions { result ->
            _regions.value = result.value.orEmpty().map { Region(it.id, it.completedResourceSize, it.completedResourceCount >= it.requiredResourceCount) }
                .sortedBy { it.id }
        }
    }

    private fun load(id: String, geometry: Geometry, maxZoom: Int, wifiOnly: Boolean, done: ((Boolean) -> Unit)? = null) {
        val nav = MapboxNavigationApp.current() ?: return
        tasks.remove(id)?.cancel()
        val style = styleUri()
        offline.loadStylePack(style, StylePackLoadOptions.Builder().glyphsRasterizationMode(GlyphsRasterizationMode.IDEOGRAPHS_RASTERIZED_LOCALLY)
            .acceptExpired(true).build()) { }
        val mapTiles = offline.createTilesetDescriptor(TilesetDescriptorOptions.Builder().styleURI(style).minZoom(0).maxZoom(maxZoom.toByte()).build())
        val navTiles = nav.tilesetDescriptorFactory.getLatest()
        val options = TileRegionLoadOptions.Builder().geometry(geometry).descriptors(listOf(mapTiles, navTiles)).acceptExpired(true)
            .networkRestriction(if (wifiOnly) NetworkRestriction.DISALLOW_EXPENSIVE else NetworkRestriction.NONE).build()
        _loading.value = _loading.value + (id to 0.0)
        val started = System.currentTimeMillis()
        tasks[id] = tileStore.loadTileRegion(id, options, { p ->
            val share = if (p.requiredResourceCount > 0) p.completedResourceCount.toDouble() / p.requiredResourceCount else 0.0
            if (id in _loading.value) _loading.value = _loading.value + (id to share)
        }) { result ->
            _loading.value = _loading.value - id
            tasks.remove(id)
            if (result.isValue) {
                Diag.log("Offline-Karte $id: ${result.value!!.completedResourceSize / 1_000_000} MB in ${(System.currentTimeMillis() - started) / 1000} s")
                done?.invoke(true)
            } else {
                Diag.log("Offline-Karte $id nicht geladen: ${result.error?.message}")
                done?.invoke(false)
            }
            refresh()
        }
    }

    private fun circle(lat: Double, lng: Double, radius: Double): Polygon {
        val ring = (0..32).map { i ->
            val a = (i % 32) / 32.0 * 2 * Math.PI
            Point.fromLngLat(lng + radius * Math.sin(a) / (111_320 * Math.cos(Math.toRadians(lat))), lat + radius * Math.cos(a) / 111_320)
        }
        return Polygon.fromLngLats(listOf(ring))
    }

    fun title(id: String) = when (id) {
        "home" -> tr("Umgebung Zuhause"); "work" -> tr("Umgebung Arbeit"); "route" -> tr("Letzte Route"); else -> tr("Umgebung (50 km)")
    }
}
