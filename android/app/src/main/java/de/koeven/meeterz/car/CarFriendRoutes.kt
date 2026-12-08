package de.koeven.meeterz.car

import androidx.compose.ui.graphics.toArgb
import com.mapbox.geojson.Feature
import com.mapbox.geojson.FeatureCollection
import com.mapbox.geojson.LineString
import com.mapbox.geojson.Point
import com.mapbox.maps.extension.androidauto.MapboxCarMapObserver
import com.mapbox.maps.extension.androidauto.MapboxCarMapSurface
import com.mapbox.maps.extension.style.expressions.generated.Expression.Companion.get
import com.mapbox.maps.extension.style.layers.addLayer
import com.mapbox.maps.extension.style.layers.addLayerBelow
import com.mapbox.maps.extension.style.layers.generated.lineLayer
import com.mapbox.maps.extension.style.layers.properties.generated.LineCap
import com.mapbox.maps.extension.style.layers.properties.generated.LineJoin
import com.mapbox.maps.extension.style.sources.addSource
import com.mapbox.maps.extension.style.sources.generated.GeoJsonSource
import com.mapbox.maps.extension.style.sources.generated.geoJsonSource
import com.mapbox.maps.extension.style.sources.getSourceAs
import com.mapbox.maps.LayerPosition
import com.mapbox.maps.MapboxMap
import com.mapbox.maps.Style
import com.mapbox.maps.extension.style.expressions.generated.Expression.Companion.eq
import com.mapbox.maps.extension.style.expressions.generated.Expression.Companion.literal
import de.koeven.meeterz.AppState
import de.koeven.meeterz.nav.FriendRouteRuns
import de.koeven.meeterz.nav.NavigationController
import kotlinx.coroutines.flow.distinctUntilChanged
import de.koeven.meeterz.social.Passengers
import de.koeven.meeterz.ui.FriendPalette
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch

/** Routen der Freunde auf der Auto-Karte: in ihrer Farbe mit dunkler Umrandung, unter den Markierungen (CarPlay: FriendOverlay) */
class CarFriendRoutes : MapboxCarMapObserver {
    private var job: Job? = null

    override fun onAttached(mapboxCarMapSurface: MapboxCarMapSurface) {
        val map = mapboxCarMapSurface.mapSurface.mapboxMap
        job = CoroutineScope(SupervisorJob() + Dispatchers.Main).launch {
            // Live-Standorte und Fortschritt: Route hinter dem Freund abschneiden, gemeinsame Stücke grün
            combine(AppState.routes.routes, Passengers.version, AppState.hub.positions, NavigationController.progress) { routes, _, _, _ ->
                val riding = Passengers.riding
                FriendRouteRuns.pieces(routes.filterKeys { it !in riding }.values)
            }.distinctUntilChanged().collect { FriendRouteLayers.update(map, it) }
        }
    }

    override fun onDetached(mapboxCarMapSurface: MapboxCarMapSurface) {
        job?.cancel(); job = null
        FriendRouteLayers.remove(mapboxCarMapSurface.mapSurface.mapboxMap)
    }
}

/**
 * Freundes-Routen als Ebenen (Auto und Telefon): eigene Stücke in Freundesfarbe unter meiner Route, gemeinsame Stücke
 * grün darüber (wie iOS). Mapbox fügt seine Routenlinie erst beim Start der Führung hinzu, darum bei jeder
 * Aktualisierung die Reihenfolge prüfen.
 */
object FriendRouteLayers {
    private const val SOURCE = "meeterz-friend-routes"
    private const val CASING = "meeterz-friend-routes-casing"
    private const val LINE = "meeterz-friend-routes-line"
    private const val SHARED_CASING = "meeterz-friend-routes-shared-casing"
    private const val SHARED_LINE = "meeterz-friend-routes-shared-line"
    private const val FRIEND_DOTS = "meeterz-friends-dots"

    fun update(map: MapboxMap, pieces: List<FriendRouteRuns.Piece>) {
        val features = pieces.map { p ->
            Feature.fromGeometry(LineString.fromLngLats(p.coordinates.map { Point.fromLngLat(it.first, it.second) })).apply {
                val color = if (p.shared) FriendRouteRuns.SHARED_COLOR else FriendPalette.routeColor(p.friendId).toArgb()
                addStringProperty("color", String.format("#%06X", color and 0xFFFFFF))
                addBooleanProperty("shared", p.shared)
            }
        }
        map.getStyle { style ->
            val data = FeatureCollection.fromFeatures(features)
            val existing = style.getSourceAs<GeoJsonSource>(SOURCE)
            if (existing != null) { existing.featureCollection(data); order(style); return@getStyle }
            style.addSource(geoJsonSource(SOURCE) { featureCollection(data) })
            val own = eq(get("shared"), literal(false))
            val shared = eq(get("shared"), literal(true))
            val layers = listOf(
                lineLayer(CASING, SOURCE) { filter(own); lineColor("#050A12"); lineOpacity(0.92); lineWidth(8.0); lineCap(LineCap.ROUND); lineJoin(LineJoin.ROUND) },
                lineLayer(LINE, SOURCE) { filter(own); lineColor(get("color")); lineWidth(5.0); lineCap(LineCap.ROUND); lineJoin(LineJoin.ROUND) },
                lineLayer(SHARED_CASING, SOURCE) { filter(shared); lineColor("#050A12"); lineOpacity(0.92); lineWidth(12.0); lineCap(LineCap.ROUND); lineJoin(LineJoin.ROUND) },
                lineLayer(SHARED_LINE, SOURCE) { filter(shared); lineColor(get("color")); lineWidth(8.0); lineCap(LineCap.ROUND); lineJoin(LineJoin.ROUND) },
            )
            // Unter die Freundes-Markierungen, falls schon da (Auto: eigene Ebene, Telefon: Punkt-Annotationen)
            val markers = FRIEND_DOTS.takeIf { style.styleLayerExists(it) }
                ?: style.styleLayers.firstOrNull { it.id.contains("pointAnnotation") }?.id
            layers.forEach { if (markers != null) style.addLayerBelow(it, markers) else style.addLayer(it) }
            order(style)
        }
    }

    private fun order(style: Style) {
        val ids = style.styleLayers.map { it.id }
        val isOwn = { id: String -> id.startsWith("mapbox-layerGroup") || id.startsWith("mapbox-masking") || id.contains("route-line") }
        val first = ids.indexOfFirst(isOwn)
        val last = ids.indexOfLast(isOwn)
        if (first < 0) return
        if (ids.indexOf(CASING) > first) {
            style.moveStyleLayer(CASING, LayerPosition(null, ids[first], null))
            style.moveStyleLayer(LINE, LayerPosition(CASING, null, null))
        }
        if (ids.indexOf(SHARED_CASING) < last) {
            style.moveStyleLayer(SHARED_CASING, LayerPosition(ids[last], null, null))
            style.moveStyleLayer(SHARED_LINE, LayerPosition(SHARED_CASING, null, null))
        }
    }

    fun remove(map: MapboxMap) {
        map.getStyle { style ->
            listOf(SHARED_LINE, SHARED_CASING, LINE, CASING).forEach { if (style.styleLayerExists(it)) style.removeStyleLayer(it) }
            if (style.styleSourceExists(SOURCE)) style.removeStyleSource(SOURCE)
        }
    }
}
