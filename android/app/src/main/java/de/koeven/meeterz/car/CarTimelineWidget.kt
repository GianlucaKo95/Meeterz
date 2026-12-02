package de.koeven.meeterz.car

import android.graphics.Rect
import com.mapbox.maps.EdgeInsets
import com.mapbox.maps.MapboxExperimental
import com.mapbox.maps.extension.androidauto.MapboxCarMapObserver
import com.mapbox.maps.extension.androidauto.MapboxCarMapSurface
import com.mapbox.maps.renderer.widget.BitmapWidget
import com.mapbox.maps.renderer.widget.WidgetPosition
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Zeitleiste „Wer ist wann da“ auf der Navigationskarte (wie CarPlayTimeline): unten links neben der Kartenmitte, nur
 * solange noch jemand zum selben Ziel fährt oder schon dort ist. Android Auto erlaubt keine eigenen Ansichten über der
 * Karte – darum als Bild-Widget auf der Kartenfläche. Zu wenig Platz: keine Einblendung.
 */
@OptIn(MapboxExperimental::class)
class CarTimelineWidget : MapboxCarMapObserver {
    private var surface: MapboxCarMapSurface? = null
    private var visible: Rect? = null
    private var widget: BitmapWidget? = null
    private var job: Job? = null

    override fun onAttached(mapboxCarMapSurface: MapboxCarMapSurface) {
        surface = mapboxCarMapSurface
        job = CoroutineScope(SupervisorJob() + Dispatchers.Main).launch {
            while (isActive) { update(); delay(10_000) }
        }
    }

    override fun onDetached(mapboxCarMapSurface: MapboxCarMapSurface) {
        job?.cancel(); job = null
        widget?.let { mapboxCarMapSurface.mapSurface.removeWidget(it) }
        widget = null
        surface = null
    }

    override fun onVisibleAreaChanged(visibleArea: Rect, edgeInsets: EdgeInsets) {
        visible = visibleArea
        update()
    }

    private fun update() {
        val s = surface ?: return
        val area = visible ?: return
        val data = carArrivals()
        val d = s.carContext.resources.displayMetrics.density
        val width = minOf(340 * d, area.width() * 0.45f).toInt()
        val card = data?.let { (name, items) -> timelineCard(name, items, width, d) }
        // Kleine Anzeige: lieber keine Zeitleiste, als die Route zu verdrängen (wie iOS)
        if (card == null || width < 200 * d || card.height > area.height() * 0.35f) {
            widget?.let { s.mapSurface.removeWidget(it) }
            widget = null
            return
        }
        // Ganz unten an den Rand, links an der freien Kartenfläche (rechts der Führungskarte) – wie CarPlay (02.12.)
        val position = WidgetPosition.Builder()
            .setHorizontalAlignment(WidgetPosition.Horizontal.LEFT)
            .setVerticalAlignment(WidgetPosition.Vertical.BOTTOM)
            .setOffsetX(area.left + 10 * d)
            .setOffsetY(-8 * d)
            .build()
        val w = widget
        if (w == null) {
            widget = BitmapWidget(card, position).also { s.mapSurface.addWidget(it) }
        } else {
            w.updateBitmap(card)
            w.setPosition(position)
        }
    }
}
