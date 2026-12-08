package de.koeven.meeterz.car

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import com.mapbox.maps.EdgeInsets
import com.mapbox.maps.MapboxExperimental
import com.mapbox.maps.extension.androidauto.MapboxCarMapObserver
import com.mapbox.maps.extension.androidauto.MapboxCarMapSurface
import com.mapbox.maps.renderer.widget.BitmapWidget
import com.mapbox.maps.renderer.widget.WidgetPosition
import com.mapbox.navigation.base.speed.model.SpeedUnit
import com.mapbox.navigation.core.lifecycle.MapboxNavigationApp
import com.mapbox.navigation.core.trip.session.LocationMatcherResult
import com.mapbox.navigation.core.trip.session.LocationObserver

/**
 * Tempolimit oben rechts auf der Auto-Karte (Gegenstück zum Schild in CarPlay und im CarPlay-Dashboard, 08.12.):
 * rot umrandet, beim Zuschnellfahren rot gefüllt (wie iOS: mehr als 3 km/h drüber). Android Auto erlaubt keine eigenen
 * Ansichten – darum als Bild-Widget auf der Kartenfläche; ohne bekanntes Limit keine Einblendung.
 */
@OptIn(MapboxExperimental::class)
class CarSpeedLimitWidget : MapboxCarMapObserver {
    private var surface: MapboxCarMapSurface? = null
    private var visible: Rect? = null
    private var widget: BitmapWidget? = null
    private var shown: Pair<Int, Boolean>? = null

    private val observer = object : LocationObserver {
        override fun onNewRawLocation(rawLocation: com.mapbox.common.location.Location) {}
        override fun onNewLocationMatcherResult(locationMatcherResult: LocationMatcherResult) {
            val info = locationMatcherResult.speedLimitInfo
            val limit = info.speed?.let { if (info.unit == SpeedUnit.MILES_PER_HOUR) (it * 1.609).toInt() else it }
            val speed = (locationMatcherResult.enhancedLocation.speed ?: 0.0) * 3.6
            update(limit?.takeIf { it > 0 }, speed)
        }
    }

    override fun onAttached(mapboxCarMapSurface: MapboxCarMapSurface) {
        surface = mapboxCarMapSurface
        MapboxNavigationApp.current()?.registerLocationObserver(observer)
    }

    override fun onDetached(mapboxCarMapSurface: MapboxCarMapSurface) {
        MapboxNavigationApp.current()?.unregisterLocationObserver(observer)
        widget?.let { mapboxCarMapSurface.mapSurface.removeWidget(it) }
        widget = null; shown = null; surface = null
    }

    override fun onVisibleAreaChanged(visibleArea: Rect, edgeInsets: EdgeInsets) {
        visible = visibleArea
        shown = null   // neu positionieren
    }

    private fun update(limit: Int?, speed: Double) {
        val s = surface ?: return
        val area = visible ?: return
        if (limit == null) {
            widget?.let { s.mapSurface.removeWidget(it) }
            widget = null; shown = null
            return
        }
        val speeding = speed > limit + 3
        if (shown == limit to speeding && widget != null) return
        shown = limit to speeding
        val d = s.carContext.resources.displayMetrics.density
        val bitmap = sign(limit, speeding, (48 * d).toInt())
        val position = WidgetPosition.Builder()
            .setHorizontalAlignment(WidgetPosition.Horizontal.RIGHT)
            .setVerticalAlignment(WidgetPosition.Vertical.TOP)
            .setOffsetX(-(s.surfaceContainer.width - area.right + 10 * d))
            .setOffsetY(area.top + 10 * d)
            .build()
        val w = widget
        if (w == null) widget = BitmapWidget(bitmap, position).also { s.mapSurface.addWidget(it) }
        else { w.updateBitmap(bitmap); w.setPosition(position) }
    }

    private fun sign(limit: Int, speeding: Boolean, size: Int): Bitmap {
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val c = Canvas(bitmap)
        val r = size / 2f
        val red = Color.rgb(230, 41, 41)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        paint.color = if (speeding) red else Color.WHITE
        c.drawCircle(r, r, r, paint)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = size * 0.11f
        paint.color = red
        c.drawCircle(r, r, r - paint.strokeWidth / 2, paint)
        paint.style = Paint.Style.FILL
        paint.color = if (speeding) Color.WHITE else Color.BLACK
        paint.textAlign = Paint.Align.CENTER
        paint.isFakeBoldText = true
        paint.textSize = size * (if (limit >= 100) 0.36f else 0.44f)
        c.drawText("$limit", r, r - (paint.descent() + paint.ascent()) / 2, paint)
        return bitmap
    }
}
