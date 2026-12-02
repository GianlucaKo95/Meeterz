package de.koeven.meeterz.car

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Typeface
import androidx.car.app.CarContext
import androidx.car.app.Screen
import androidx.car.app.model.Action
import androidx.car.app.model.CarIcon
import androidx.car.app.model.Pane
import androidx.car.app.model.PaneTemplate
import androidx.car.app.model.Row
import androidx.car.app.model.Template
import androidx.compose.ui.graphics.toArgb
import androidx.core.graphics.drawable.IconCompat
import de.koeven.meeterz.AppState
import de.koeven.meeterz.ev.ChargePlanner
import de.koeven.meeterz.nav.NavigationController
import de.koeven.meeterz.social.Passengers
import de.koeven.meeterz.tr
import de.koeven.meeterz.ui.FriendPalette
import de.koeven.meeterz.ui.MeeterzColors
import de.koeven.meeterz.ui.TimelineItem
import java.text.DateFormat
import java.util.Date

/** Wer fährt zum selben Ziel wie ich bzw. ist schon dort (für die Zeitleiste im Auto) – null ohne Führung oder ohne jemanden */
fun carArrivals(): Pair<String, List<TimelineItem>>? {
    val g = NavigationController.guidance.value ?: return null
    val d = g.destination
    val live = AppState.hub.positions.value
    val routes = AppState.routes.routes.value
    val riding = Passengers.riding
    val friends = AppState.friends.value.filter { it.isAccepted && it.friendId !in riding && !AppState.routes.withdrew(it.friendId, d.lat, d.lng) }.mapNotNull { f ->
        val p = live[f.friendId]
        val here = p != null && ChargePlanner.distance(p.lat, p.lng, d.lat, d.lng) < 150
        val eta = routes[f.friendId]?.takeIf { ChargePlanner.distance(it.destLat, it.destLng, d.lat, d.lng) < 300 }?.eta?.epochSecond
        if (!here && eta == null) null else TimelineItem(f.friendId, f.firstName, FriendPalette.routeColor(f.friendId), eta, here)
    }
    if (friends.isEmpty()) return null
    val me = TimelineItem("me", tr("Du"), MeeterzColors.mint, System.currentTimeMillis() / 1000 + g.remainingSeconds.toLong(), false)
    return d.name to (friends + me)
}

/**
 * Zeitleiste gezeichnet wie ArrivalTimeline auf dem Handy (Android Auto erlaubt keine eigenen Ansichten): rechts das Ziel
 * („da“, Zielflagge), links die späteste Ankunft (darunter Stufen 30/10 min); Namen abwechselnd über und unter der Linie.
 * Maße in dp wie auf dem Handy, `d` = Pixel je dp. Gibt die Höhe in Pixeln zurück; mit `canvas == null` wird nur gemessen.
 */
fun drawTimeline(canvas: Canvas?, items: List<TimelineItem>, left: Float, top: Float, width: Float, d: Float): Float {
    val labelWidth = 72 * d
    val axis = 38 * d
    val inset = 6 * d
    val flag = 16 * d
    val now = System.currentTimeMillis() / 1000
    val longest = (items.mapNotNull { it.eta }.maxOrNull() ?: now) - now
    val span = (if (longest > 30 * 60) longest else if (longest >= 10 * 60) 30 * 60L else 10 * 60L).toFloat()
    val placed = items.map { item ->
        val f = if (item.here) 1f else item.eta?.let { 1f - ((it - now) / span).coerceIn(0f, 1f) } ?: 0f
        item to (inset + (width - flag - inset * 2) * f)
    }.sortedBy { it.second }
    val last = floatArrayOf(Float.NEGATIVE_INFINITY, Float.NEGATIVE_INFINITY)
    val rows = placed.map { (_, x) ->
        val row = when {
            x - last[0] >= labelWidth -> 0
            x - last[1] >= labelWidth -> 1
            else -> if (last[0] < last[1]) 0 else 1
        }
        last[row] = x
        row
    }
    val height = (if (rows.any { it == 1 }) 80 else 48) * d
    val c = canvas ?: return height
    val y0 = top + axis
    c.drawRoundRect(left, y0 - d, left + width - flag, y0 + d, d, d, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFF3A4547.toInt() })
    // Zielflagge am Linienende: Stange und 3×2 Karos
    val fx = left + width - flag + 3 * d
    val white = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFFB8C2C4.toInt() }
    c.drawRect(fx, y0 - 7 * d, fx + 1.2f * d, y0 + 7 * d, white)
    for (r in 0..1) for (k in 0..2) if ((r + k) % 2 == 0) c.drawRect(fx + 1.2f * d + k * 3 * d, y0 - 7 * d + r * 3 * d,
        fx + 1.2f * d + (k + 1) * 3 * d, y0 - 7 * d + (r + 1) * 3 * d, white)
    val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFF111719.toInt() }
    val dot = Paint(Paint.ANTI_ALIAS_FLAG)
    val name = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.WHITE; textSize = 12 * d
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD); textAlign = Paint.Align.CENTER }
    val time = Paint(Paint.ANTI_ALIAS_FLAG).apply { textSize = 12 * d; textAlign = Paint.Align.CENTER; fontFeatureSettings = "tnum" }
    val fmt = DateFormat.getTimeInstance(DateFormat.SHORT)
    placed.forEachIndexed { i, (item, x) ->
        c.drawCircle(left + x, y0, 6 * d, ring)
        dot.color = item.color.toArgb()
        c.drawCircle(left + x, y0, 4 * d, dot)
        val lx = left + x.coerceIn(labelWidth / 2, width - labelWidth / 2)
        val rowTop = top + if (rows[i] == 0) 0f else axis + 8 * d
        c.drawText(item.name, lx, rowTop + 13 * d, name)
        time.color = item.color.toArgb()   // Zeit bzw. „da“ in der Farbe der Person (wie Handy/iOS)
        c.drawText(if (item.here) tr("da") else item.eta?.let { fmt.format(Date(it * 1000)) } ?: "–", lx, rowTop + 29 * d, time)
    }
    return height
}

fun timelineBitmap(items: List<TimelineItem>, width: Int = 900): Bitmap {
    val d = width / 300f
    val h = drawTimeline(null, items, 0f, 0f, width.toFloat(), d)
    return Bitmap.createBitmap(width, h.toInt() + 1, Bitmap.Config.ARGB_8888).also { drawTimeline(Canvas(it), items, 0f, 0f, width.toFloat(), d) }
}

/** Einblendung auf der Navigationskarte (wie CarPlayTimeline): Zielname, darunter die Zeitleiste, dunkle Karte */
fun timelineCard(destination: String, items: List<TimelineItem>, width: Int, d: Float): Bitmap {
    val pad = 12 * d
    val inner = width - 2 * pad
    val h = 8 * d + 16 * d + drawTimeline(null, items, 0f, 0f, inner, d) + 8 * d
    val bmp = Bitmap.createBitmap(width, h.toInt() + 1, Bitmap.Config.ARGB_8888)
    val c = Canvas(bmp)
    c.drawRoundRect(0f, 0f, width.toFloat(), h, 16 * d, 16 * d, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFF111719.toInt() })
    val title = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xB3FFFFFF.toInt(); textSize = 12 * d
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD) }
    val text = android.text.TextUtils.ellipsize(destination, android.text.TextPaint(title), inner, android.text.TextUtils.TruncateAt.END).toString()
    c.drawText(text, pad, 8 * d + 12 * d, title)
    drawTimeline(c, items, pad, 8 * d + 16 * d, inner, d)
    return bmp
}

/** „Wer ist wann da“ im Auto: Zeitleiste als Bild, darunter die Ankunftszeiten als Liste */
class CarArrivalsScreen(carContext: CarContext) : Screen(carContext) {
    override fun onGetTemplate(): Template {
        val data = carArrivals()
        val pane = Pane.Builder()
        if (data == null) {
            pane.addRow(Row.Builder().setTitle(tr("Gerade fährt niemand mit dir im Konvoi.")).build())
        } else {
            val (_, items) = data
            if (carContext.carAppApiLevel >= 4) pane.setImage(CarIcon.Builder(IconCompat.createWithBitmap(timelineBitmap(items))).build())
            val fmt = DateFormat.getTimeInstance(DateFormat.SHORT)
            items.sortedWith(compareBy({ if (it.here) 0 else 1 }, { it.eta ?: Long.MAX_VALUE })).take(4).forEach { i ->
                pane.addRow(Row.Builder().setTitle(i.name).addText(if (i.here) tr("da") else i.eta?.let { tr("an %@", fmt.format(Date(it * 1000))) } ?: "–").build())
            }
        }
        return PaneTemplate.Builder(pane.build()).setTitle(data?.first ?: tr("Wer ist wann da")).setHeaderAction(Action.BACK).build()
    }
}
