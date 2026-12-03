package de.koeven.meeterz.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.height
import androidx.compose.material.icons.filled.Flag
import androidx.compose.material.icons.filled.SportsScore
import androidx.compose.material.icons.filled.Schedule
import de.koeven.meeterz.tr
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import de.koeven.meeterz.AppState
import de.koeven.meeterz.data.FairMeetupFinder
import de.koeven.meeterz.data.GroupMember
import de.koeven.meeterz.data.Meetup
import de.koeven.meeterz.data.MeetupCandidate
import de.koeven.meeterz.ev.ChargePlanner
import androidx.compose.runtime.SideEffect
import de.koeven.meeterz.nav.NavigationController
import de.koeven.meeterz.nav.PlaceSearch
import androidx.compose.material.icons.filled.Search
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Calendar
import java.util.Date

private fun clock(seconds: Long) = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(seconds * 1000))

/** „Heute 18:30“ / „Morgen 9:00“ / „Fr., 14.11. 18:30“ (wie Meetup.timeText auf iOS) */
fun meetupTime(seconds: Long): String {
    val day = Calendar.getInstance().apply { timeInMillis = seconds * 1000 }
    val today = Calendar.getInstance()
    val diff = day.get(Calendar.DAY_OF_YEAR) - today.get(Calendar.DAY_OF_YEAR) +
        365 * (day.get(Calendar.YEAR) - today.get(Calendar.YEAR))
    val prefix = when (diff) {
        0 -> tr("Heute")
        1 -> tr("Morgen")
        else -> java.text.SimpleDateFormat("EE, dd.MM.", java.util.Locale.getDefault()).format(Date(seconds * 1000))
    }
    return "$prefix ${clock(seconds)}"
}

/**
 * Karte über der Karte (wie SocialCards auf iOS): eingehende Einladung, angenommenes Treffen, wartender Vorschlag
 * oder eine Gelegenheit („kreuzt deinen Weg“) – immer nur die wichtigste.
 */
@Composable
fun SocialCard(modifier: Modifier = Modifier, hideAccepted: Boolean = false, onPlan: (MeetupCandidate) -> Unit) {
    val meetups by AppState.meetups.meetups.collectAsState()
    val candidates by AppState.meetups.candidates.collectAsState()
    val friends by AppState.friends.collectAsState()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val guidance by NavigationController.guidance.collectAsState()
    val incoming = meetups.firstOrNull { it.incoming && it.isPending }
    // Schon dort (z. B. Treffen bei mir): kein „Hinfahren“-Fenster – „Wer ist wann da“ darunter reicht (wie iOS)
    val accepted = if (hideAccepted) null else meetups.firstOrNull { it.isAccepted }
        ?.takeUnless { m -> AppState.lastLocation?.let { ChargePlanner.distance(it.latitude, it.longitude, m.lat, m.lng) < 150 } == true }
    val waiting = meetups.firstOrNull { !it.incoming && it.isPending }
    val candidate = candidates.let { AppState.meetups.visibleCandidates() }.firstOrNull { c -> friends.any { it.friendId == c.friendId } }
    if (incoming == null && accepted == null && waiting == null && candidate == null) return

    Surface(modifier.fillMaxWidth().padding(12.dp), shape = RoundedCornerShape(20.dp), shadowElevation = 6.dp) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            when {
                incoming != null -> {
                    Text(if (incoming.isGroup) tr("%@ lädt %lld Freunde ein", incoming.otherName, maxOf(2, (incoming.groupSize ?: 3) - 1))
                        else tr("%@ möchte sich treffen", incoming.otherName),
                        color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.labelMedium)
                    Text(incoming.placeName, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
                    incoming.meetAtSeconds?.let {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Icon(Icons.Default.Schedule, null, Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                            Text(meetupTime(it), fontWeight = FontWeight.SemiBold)
                        }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        OutlinedButton(onClick = { scope.launch { AppState.meetups.respond(incoming, false) } }, Modifier.weight(1f)) { Text(tr("Ablehnen")) }
                        Button(onClick = {
                            scope.launch {
                                AppState.meetups.respond(incoming, true)
                                // Treffen später: nicht gleich als Ziel – die Losfahr-Erinnerung meldet sich rechtzeitig
                                val soon = (incoming.meetAtSeconds ?: 0) - System.currentTimeMillis() / 1000 < 45 * 60
                                if (soon) NavigationController.addStop(context, incoming.placeName, incoming.lat, incoming.lng)
                            }
                        }, Modifier.weight(1f)) { Text(tr("Annehmen")) }
                    }
                }
                accepted != null -> {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(tr("Treffen mit %@", if (accepted.incoming) accepted.withText else accepted.otherName),
                                color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.labelMedium)
                            Text(accepted.placeName, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                            accepted.meetAtSeconds?.let { Text(meetupTime(it), style = MaterialTheme.typography.bodySmall) }
                        }
                        TextButton(onClick = { scope.launch { AppState.meetups.cancel(accepted) } }) { Text(tr("Absagen")) }
                    }
                    Button(onClick = { scope.launch { NavigationController.addStop(context, accepted.placeName, accepted.lat, accepted.lng) } },
                        Modifier.fillMaxWidth()) { Text(if (guidance != null) tr("Als Zwischenstopp") else tr("Hinfahren")) }
                }
                waiting != null -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                    Column(Modifier.weight(1f)) {
                        Text(tr("Warte auf %@", waiting.otherName), fontWeight = FontWeight.SemiBold)
                        Text(waiting.placeName, style = MaterialTheme.typography.bodySmall)
                    }
                    TextButton(onClick = { scope.launch { AppState.meetups.cancel(waiting) } }) { Text(tr("Zurückziehen")) }
                }
                candidate != null -> {
                    val f = friends.first { it.friendId == candidate.friendId }
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        Avatar(f.friendId, f.displayName)
                        Column(Modifier.weight(1f)) {
                            Text(tr("%@ kreuzt deinen Weg", f.displayName), fontWeight = FontWeight.SemiBold)
                            val minutes = (maxOf(candidate.myEtaSeconds, candidate.friendEtaSeconds) - System.currentTimeMillis() / 1000) / 60
                            Text(tr("In %@ Min. seid ihr nah beieinander", maxOf(1, minutes)), style = MaterialTheme.typography.bodySmall)
                        }
                        IconButton(onClick = { AppState.meetups.dismiss(candidate) }) { Icon(Icons.Default.Close, tr("Ausblenden")) }
                    }
                    Button(onClick = { onPlan(candidate) }, Modifier.fillMaxWidth()) { Text(tr("Treffen planen")) }
                }
            }
        }
    }
}

/** Treffen planen, wenn sich Wege kreuzen (wie MeetupPlanningSheet auf iOS) */
@Composable
fun CandidatePlanDialog(candidate: MeetupCandidate, onClose: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val friend = AppState.friends.value.firstOrNull { it.friendId == candidate.friendId }
    val friendName = friend?.displayName ?: tr("Freund")
    // Raststätte nur, wenn beide mit dem Auto fahren (wie iOS onRouteAllowed)
    val myMode = if (NavigationController.guidance.value != null) NavigationController.activeMode else de.koeven.meeterz.nav.TravelMode.saved
    val categories = PlaceSearch.Category.available(allByCar = de.koeven.meeterz.nav.TravelMode.canMeetOnRoute(myMode,
        de.koeven.meeterz.nav.TravelMode.of(candidate.friendMode)))
    var category by remember { mutableStateOf(categories[1]) }
    var places by remember { mutableStateOf<List<PlaceSearch.Place>>(emptyList()) }
    val spot = PlaceSearch.Place(tr("Treffpunkt auf der Route"), null, candidate.lat, candidate.lng)
    var selected by remember { mutableStateOf<PlaceSearch.Place?>(null) }
    var sending by remember { mutableStateOf(false) }
    LaunchedEffect(category) { places = PlaceSearch.places(category, candidate.lat, candidate.lng) }

    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(tr("Treffen mit %@", friendName)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(tr("Du %@", clock(candidate.myEtaSeconds)) + " · " + (friend?.firstName ?: friendName) + " " +
                    clock(candidate.friendEtaSeconds) + " · " + tr("%@ Abstand", km(candidate.distanceM)),
                    style = MaterialTheme.typography.bodySmall)
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (c in categories) FilterChip(selected = c == category, onClick = { category = c }, label = { Text(c.title) })
                }
                LazyColumn(Modifier.fillMaxWidth().padding(top = 4.dp)) {
                    items(listOf(spot) + places) { p ->
                        Row(Modifier.fillMaxWidth().clickable { selected = p }.padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                            androidx.compose.material3.RadioButton(selected = p == selected, onClick = { selected = p })
                            Column {
                                Text(p.name, fontWeight = FontWeight.SemiBold)
                                p.address?.let { Text(it, style = MaterialTheme.typography.bodySmall, maxLines = 1) }
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(enabled = selected != null && !sending, onClick = {
                val p = selected ?: return@TextButton
                sending = true
                scope.launch {
                    if (AppState.meetups.propose(candidate.friendId, p.name, p.lat, p.lng)) {
                        Toast.makeText(context, tr("Vorschlag an %@ gesendet.", friendName), Toast.LENGTH_SHORT).show()
                        onClose()
                    }
                    sending = false
                }
            }) { Text(if (sending) tr("Wird gesendet …") else tr("Treffen vorschlagen")) }
        },
        dismissButton = { TextButton(onClick = onClose) { Text(tr("Abbrechen")) } },
    )
}

/** Freunde zu einem Ort einladen, optional mit Uhrzeit (wie InviteFriendsView auf iOS) */
@Composable
fun InviteFriendsDialog(placeName: String, address: String?, lat: Double, lng: Double, onClose: () -> Unit,
                        preselected: String? = null) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val friends = AppState.friends.value.filter { it.isAccepted }
    val selected = remember { mutableStateListOf<String>().apply { preselected?.let { add(it) } } }
    var sending by remember { mutableStateOf(false) }
    // Uhrzeit: jetzt oder in festen Schritten (Material-Zeitwahl wäre im Dialog unhandlich)
    val choices = listOf<Pair<String, Long?>>(tr("Jetzt") to null, tr("In 30 Min.") to 30 * 60L, tr("In 1 Std.") to 3600L,
        tr("In 2 Std.") to 7200L, tr("Morgen") to null)
    var choice by remember { mutableStateOf(0) }
    var tomorrowHour by remember { mutableStateOf(18) }
    fun meetAt(): Long? {
        val now = System.currentTimeMillis() / 1000
        return when (choice) {
            0 -> null
            4 -> Calendar.getInstance().apply {
                add(Calendar.DAY_OF_YEAR, 1); set(Calendar.HOUR_OF_DAY, tomorrowHour); set(Calendar.MINUTE, 0); set(Calendar.SECOND, 0)
            }.timeInMillis / 1000
            else -> {
                val t = now + choices[choice].second!!
                t - t % 900 + 900   // auf die nächste Viertelstunde
            }
        }
    }
    AlertDialog(
        onDismissRequest = onClose,
        title = { Column { Text(tr("Einladen nach")); Text(placeName, fontWeight = FontWeight.SemiBold) } },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                address?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                LazyColumn(Modifier.fillMaxWidth()) {
                    items(friends, key = { it.friendId }) { f ->
                        Row(Modifier.fillMaxWidth().clickable { if (f.friendId in selected) selected.remove(f.friendId) else selected.add(f.friendId) }
                            .padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            Avatar(f.friendId, f.displayName, 32.dp)
                            Text(f.displayName, Modifier.weight(1f))
                            Checkbox(f.friendId in selected, { on -> if (on) selected.add(f.friendId) else selected.remove(f.friendId) })
                        }
                    }
                }
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    choices.forEachIndexed { i, (label, _) -> FilterChip(selected = choice == i, onClick = { choice = i }, label = { Text(label) }) }
                }
                if (choice == 4) Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (h in listOf(8, 10, 12, 14, 16, 18, 19, 20)) FilterChip(selected = tomorrowHour == h, onClick = { tomorrowHour = h }, label = { Text("$h:00") })
                }
                meetAt()?.let { Text(tr("Treffen %@ – Meeterz erinnert alle rechtzeitig ans Losfahren.", meetupTime(it)), style = MaterialTheme.typography.bodySmall) }
            }
        },
        confirmButton = {
            TextButton(enabled = selected.isNotEmpty() && !sending, onClick = {
                sending = true
                scope.launch {
                    val at = meetAt()
                    val sent = selected.count { AppState.meetups.propose(it, placeName, lat, lng, at) }
                    sending = false
                    Toast.makeText(context, when (sent) { 0 -> tr("Einladung konnte nicht gesendet werden."); 1 -> tr("Einladung gesendet."); else -> tr("%lld Einladungen gesendet.", sent) },
                        Toast.LENGTH_SHORT).show()
                    if (sent > 0) onClose()
                }
            }) { Text(if (sending) tr("Wird gesendet …") else tr("Einladung senden")) }
        },
        dismissButton = { TextButton(onClick = onClose) { Text(tr("Abbrechen")) } },
    )
}

/** Gruppen-Treffen mit fairem Treffpunkt (wie GroupMeetupView auf iOS) */
@Composable
fun GroupMeetupScreen(onClose: () -> Unit) {
    BackHandler(onBack = onClose)
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val live by AppState.hub.positions.collectAsState()
    val friends = AppState.friends.value.filter { it.isAccepted }
    val visible = friends.filter { f -> live[f.friendId] != null || f.lat != null }
    val selected = remember { mutableStateListOf<String>() }
    // Fortbewegungsart je Person (wie iOS GroupMeetupView): Rad/zu Fuß → keine Autobahn-Orte, eigene Fahrzeiten
    val modes = remember { mutableStateMapOf<String, de.koeven.meeterz.nav.TravelMode>() }
    var options by remember { mutableStateOf<List<FairMeetupFinder.Option>>(emptyList()) }
    var searching by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var sending by remember { mutableStateOf<String?>(null) }

    Surface(Modifier.fillMaxSize()) {
        Column(Modifier.statusBarsPadding()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Filled.ArrowBack, tr("Zurück")) }
                Text(tr("Gruppen-Treffen"), style = MaterialTheme.typography.titleLarge)
            }
            LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                item {
                    if (visible.isEmpty()) Text(tr("Gerade teilt niemand seinen Standort. Für einen fairen Treffpunkt braucht Meeterz die Standorte."),
                        style = MaterialTheme.typography.bodySmall)
                    Text(tr("Wer kommt mit?"), fontWeight = FontWeight.SemiBold)
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text(tr("Du"), Modifier.weight(1f))
                        ModeMenu(modes["me"] ?: de.koeven.meeterz.nav.TravelMode.saved) { modes["me"] = it; options = emptyList() }
                    }
                    Text(tr("Die Fortbewegungsart kannst du je Person ändern – zu Fuß oder mit dem Rad kommen nur Orte ohne Autobahn infrage."),
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                items(visible, key = { it.friendId }) { f ->
                    Row(Modifier.fillMaxWidth().clickable { if (f.friendId in selected) selected.remove(f.friendId) else selected.add(f.friendId) },
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Avatar(f.friendId, f.displayName, 36.dp)
                        Text(f.displayName, Modifier.weight(1f))
                        if (f.friendId in selected) ModeMenu(modes[f.friendId] ?: de.koeven.meeterz.nav.TravelMode.CAR) { modes[f.friendId] = it; options = emptyList() }
                        Checkbox(f.friendId in selected, { on -> if (on) selected.add(f.friendId) else selected.remove(f.friendId) })
                    }
                }
                item {
                    Button(enabled = selected.isNotEmpty() && !searching, modifier = Modifier.fillMaxWidth(), onClick = {
                        searching = true; error = null
                        scope.launch {
                            val me = AppState.lastLocation
                            val people = buildList {
                                if (me != null) add(FairMeetupFinder.Participant("me", "Du", me.latitude, me.longitude,
                                    modes["me"] ?: de.koeven.meeterz.nav.TravelMode.saved))
                                for (id in selected) {
                                    val f = friends.first { it.friendId == id }
                                    val p = live[id]
                                    add(FairMeetupFinder.Participant(id, f.displayName, p?.lat ?: f.lat!!, p?.lng ?: f.lng!!,
                                        modes[id] ?: de.koeven.meeterz.nav.TravelMode.CAR))
                                }
                            }
                            runCatching { FairMeetupFinder.find(people) }
                                .onSuccess { options = it }.onFailure { error = it.message; options = emptyList() }
                            searching = false
                        }
                    }) { Text(if (searching) tr("Suche …") else tr("Fairen Treffpunkt finden")) }
                    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                }
                if (options.isNotEmpty()) item {
                    HorizontalDivider()
                    Text(tr("Vorschläge – fair für alle"), fontWeight = FontWeight.SemiBold)
                    Text(tr("Sortiert nach der längsten Anfahrt: Niemand soll viel weiter fahren als die anderen."), style = MaterialTheme.typography.bodySmall)
                }
                items(options, key = { it.place.name + it.place.lat }) { o ->
                    Column(Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(12.dp)).padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Row { Text(o.place.name, Modifier.weight(1f), fontWeight = FontWeight.SemiBold); Text(tr("max. %@ Min.", (o.longest / 60).toInt())) }
                        o.place.address?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                        Text(o.durations.entries.joinToString(" · ") { (id, s) ->
                            val name = if (id == "me") "Du" else friends.firstOrNull { it.friendId == id }?.firstName ?: "?"
                            tr("%@ %@ Min.", name, (s / 60).toInt())
                        }, style = MaterialTheme.typography.bodySmall)
                        Button(enabled = sending == null, modifier = Modifier.fillMaxWidth(), onClick = {
                            sending = o.place.name
                            scope.launch {
                                if (AppState.meetups.proposeGroup(selected.toList(), o.place.name, o.place.lat, o.place.lng)) {
                                    Toast.makeText(context, tr("Einladung an %@ Freunde gesendet.", selected.size), Toast.LENGTH_SHORT).show()
                                    onClose()
                                }
                                sending = null
                            }
                        }) { Text(if (sending == o.place.name) tr("Wird gesendet …") else tr("Alle hierher einladen")) }
                    }
                }
                item { Spacer(Modifier.size(24.dp)) }
            }
        }
    }
}

/** Alle Treffen mit Teilnehmern und Stand (wie MeetupsOverviewView auf iOS) */
@Composable
fun MeetupsOverviewScreen(onClose: () -> Unit) {
    BackHandler(onBack = onClose)
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val meetups by AppState.meetups.meetups.collectAsState()
    val live by AppState.hub.positions.collectAsState()
    var showGroup by remember { mutableStateOf(false) }
    if (showGroup) { GroupMeetupScreen(onClose = { showGroup = false }); return }
    // Gruppen zusammenfassen: ein Eintrag je Gruppe
    val entries = meetups.filter { it.isPending || it.isAccepted }.groupBy { it.groupId ?: it.id }.values.toList()

    Surface(Modifier.fillMaxSize()) {
        Column(Modifier.statusBarsPadding()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = onClose) { Icon(Icons.AutoMirrored.Filled.ArrowBack, tr("Zurück")) }
                Text(tr("Treffen"), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                TextButton(onClick = { showGroup = true }) { Text(tr("Gruppe planen")) }
            }
            LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (entries.isEmpty()) item {
                    Text(tr("Keine Treffen geplant. Lade Freunde über ein Ziel ein („Freunde einladen“) oder plane ein Gruppen-Treffen."),
                        style = MaterialTheme.typography.bodySmall)
                }
                items(entries, key = { it.first().groupId ?: it.first().id }) { rows ->
                    val m = rows.first()
                    var members by remember(m.groupId) { mutableStateOf<List<GroupMember>>(emptyList()) }
                    LaunchedEffect(m.groupId, meetups) { m.groupId?.let { members = AppState.meetups.groupMembers(it) } }
                    Column(Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(20.dp)).padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(m.placeName, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                        m.meetAtSeconds?.let { Text(meetupTime(it), fontWeight = FontWeight.SemiBold) }
                        val people: List<Triple<String, String, String>> = if (m.groupId != null && members.isNotEmpty())
                            members.map { Triple(it.userId, it.displayName, if (it.organizer) tr("lädt ein") else state(it.status)) }
                        else rows.map { Triple(it.otherId, it.otherName, state(it.status)) }
                        for ((id, name, st) in people) {
                            val eta = AppState.routes.routes.value[id]?.takeIf { ChargePlanner.distance(it.destLat, it.destLng, m.lat, m.lng) < 300 }
                            val here = live[id]?.let { m.distanceTo(it.lat, it.lng) < 100 } == true
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Avatar(id, name, 28.dp)
                                Text(name, Modifier.weight(1f))
                                Text(when {
                                    here -> tr("ist da")
                                    eta != null -> "an ${clock(eta.eta.epochSecond)}"
                                    else -> st
                                }, style = MaterialTheme.typography.bodySmall)
                            }
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            if (m.incoming && m.isPending) {
                                OutlinedButton(onClick = { scope.launch { AppState.meetups.respond(m, false) } }) { Text(tr("Ablehnen")) }
                                Button(onClick = { scope.launch { AppState.meetups.respond(m, true) } }) { Text(tr("Zusagen")) }
                            } else {
                                if (m.isAccepted) Button(onClick = {
                                    scope.launch { NavigationController.addStop(context, m.placeName, m.lat, m.lng) }; onClose()
                                }) { Text(tr("Hinfahren")) }
                                TextButton(onClick = { scope.launch { rows.forEach { AppState.meetups.cancel(it) } } }) {
                                    Text(if (m.incoming) tr("Absagen") else if (m.isPending) tr("Zurückziehen") else tr("Absagen"))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private fun state(status: String) = when (status) {
    "accepted" -> "kommt"
    "pending" -> tr("noch offen")
    "declined" -> tr("kommt nicht")
    else -> status
}

/**
 * „Wer ist wann da“ (wie MeetingPointCard auf iOS): Fahren Freunde zum selben Ziel (laufende Führung, sonst das
 * nächste zugesagte Treffen) oder sind schon dort, alle Ankunftszeiten nebeneinander – unterwegs mit „Bescheid geben“.
 */
@Composable
fun MeetingPointCard(modifier: Modifier = Modifier) {
    val guidance by NavigationController.guidance.collectAsState()
    val meetups by AppState.meetups.meetups.collectAsState()
    val live by AppState.hub.positions.collectAsState()
    val routes by AppState.routes.routes.collectAsState()
    val friends by AppState.friends.collectAsState()
    val version by de.koeven.meeterz.social.Passengers.version.collectAsState()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var menu by remember { mutableStateOf(false) }

    val g = guidance
    val target = g?.destination?.let { Triple(it.name, it.lat, it.lng) }
        ?: meetups.firstOrNull { it.isAccepted }?.let { Triple(it.placeName, it.lat, it.lng) } ?: return
    val (name, lat, lng) = target
    data class Arrival(val id: String, val name: String, val eta: Long?, val here: Boolean)
    // Treffen dort: „schon da“ zählt nur für Eingeladene – sonst stand z. B. wer zu Hause ist mit drin (wie iOS)
    val invited = meetups.firstOrNull { it.isAccepted && ChargePlanner.distance(it.lat, it.lng, lat, lng) < 150 }
        ?.let { AppState.meetups.partners(it).toSet() }
    val riding = if (version >= 0) de.koeven.meeterz.social.Passengers.riding else emptySet()
    val others = friends.filter { it.isAccepted && it.friendId !in riding && !AppState.routes.withdrew(it.friendId, lat, lng) }.mapNotNull { f ->
        val p = live[f.friendId]
        val here = p != null && ChargePlanner.distance(p.lat, p.lng, lat, lng) < 150 && invited?.contains(f.friendId) != false
        val eta = routes[f.friendId]?.takeIf { ChargePlanner.distance(it.destLat, it.destLng, lat, lng) < 300 }?.eta?.epochSecond
        if (!here && eta == null) null else Arrival(f.friendId, f.firstName, eta, here)
    }
    if (others.isEmpty()) return
    // Ich selbst: unterwegs mit Ankunftszeit, schon dort als „da“ (z. B. Treffen bei mir zu Hause; wie iOS)
    val meHere = AppState.lastLocation?.let { ChargePlanner.distance(it.latitude, it.longitude, lat, lng) < 150 } == true
    val me = g?.let { listOf(Arrival("me", tr("Du"), System.currentTimeMillis() / 1000 + it.remainingSeconds.toLong(), false)) }
        ?: if (meHere) listOf(Arrival("me", tr("Du"), null, true)) else emptyList()
    val all = (me + others).sortedWith(compareBy({ if (it.here) 0 else 1 }, { it.eta ?: Long.MAX_VALUE }))

    Surface(modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp), shape = RoundedCornerShape(20.dp), shadowElevation = 6.dp) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Flag, null, Modifier.size(16.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(name, Modifier.weight(1f).padding(start = 8.dp), fontWeight = FontWeight.SemiBold, maxLines = 1)
                if (g != null) androidx.compose.foundation.layout.Box {
                    TextButton(onClick = { menu = true }) { Text(tr("Bescheid geben")) }
                    androidx.compose.material3.DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                        // Konvoi: Meeterz sucht selbst einen Halt, den alle noch erreichen
                        if (de.koeven.meeterz.social.Convoy.members().isNotEmpty()) {
                            androidx.compose.material3.DropdownMenuItem(text = { Text(tr("Pause vorschlagen")) }, onClick = {
                                menu = false
                                scope.launch { de.koeven.meeterz.social.ConvoyPause.propose() }
                            })
                            HorizontalDivider()
                        }
                        val eta = System.currentTimeMillis() + (g.remainingSeconds * 1000).toLong()
                        for (text in de.koeven.meeterz.data.MessagesStore.quickReplies(eta)) {
                            androidx.compose.material3.DropdownMenuItem(text = { Text(text) }, onClick = {
                                menu = false
                                scope.launch {
                                    val n = AppState.messages.send(text, others.map { it.id })
                                    Toast.makeText(context, if (n > 0) tr("Gesendet: „%@“", text) else tr("Nachricht nicht gesendet"), Toast.LENGTH_SHORT).show()
                                }
                            })
                        }
                    }
                }
            }
            ArrivalTimeline(all.map { TimelineItem(it.id, it.name, if (it.id == "me") MeeterzColors.mint else FriendPalette.routeColor(it.id), it.eta, it.here) })
        }
    }
}

/** Wer ist schon am Ziel (Freunde als ID, ich als „me“) – Ziel wie MeetingPointCard; für den Ankunftsmoment (wie iOS) */
private fun hereIds(): Set<String> {
    val g = NavigationController.guidance.value
    val meetups = AppState.meetups.meetups.value
    val target = g?.destination?.let { it.lat to it.lng } ?: meetups.firstOrNull { it.isAccepted }?.let { it.lat to it.lng } ?: return emptySet()
    val (lat, lng) = target
    val invited = meetups.firstOrNull { it.isAccepted && ChargePlanner.distance(it.lat, it.lng, lat, lng) < 150 }
        ?.let { AppState.meetups.partners(it).toSet() }
    val riding = de.koeven.meeterz.social.Passengers.riding
    val live = AppState.hub.positions.value
    val ids = AppState.friends.value.filter { it.isAccepted && it.friendId !in riding && !AppState.routes.withdrew(it.friendId, lat, lng) }
        .filter { f -> live[f.friendId]?.let { p -> ChargePlanner.distance(p.lat, p.lng, lat, lng) < 150 } == true && invited?.contains(f.friendId) != false }
        .map { it.friendId }.toMutableSet()
    if (AppState.lastLocation?.let { ChargePlanner.distance(it.latitude, it.longitude, lat, lng) < 150 } == true) ids += "me"
    return ids
}

/**
 * Ankunftsmoment (wie iOS ArrivalMoment): Ich komme am Ziel an und Freunde sind schon da – oder ein Freund kommt dazu,
 * während ich dort bin. Kurz feiern: Vibration, Avatare, ein Satz; nach 6 s weg.
 */
@Composable
fun ArrivalMoment(modifier: Modifier = Modifier) {
    val live by AppState.hub.positions.collectAsState()
    val guidance by NavigationController.guidance.collectAsState()
    val friends by AppState.friends.collectAsState()
    val context = LocalContext.current
    var last by remember { mutableStateOf<Set<String>?>(null) }
    var moment by remember { mutableStateOf<Pair<String, List<String>>?>(null) }
    var tick by remember { mutableStateOf(0) }
    LaunchedEffect(Unit) { while (true) { kotlinx.coroutines.delay(5_000); tick++ } }   // eigener Standort ändert sich ohne Flow
    LaunchedEffect(live, guidance, tick) {
        val now = hereIds()
        val old = last
        last = now
        if (old == null || "me" !in now || now.size < 2) return@LaunchedEffect
        val arrived = if ("me" in old) now - old else now - "me"
        val names = arrived.sorted().mapNotNull { id -> friends.firstOrNull { it.friendId == id }?.firstName }
        if (names.isEmpty()) return@LaunchedEffect
        val list = if (names.size == 1) names[0] else names.dropLast(1).joinToString(", ") + " " + tr("und") + " " + names.last()
        val text = if ("me" in old) (if (names.size == 1) tr("%@ ist da", list) else tr("%@ sind da", list))
            else (if (names.size == 1) tr("%@ ist schon da", list) else tr("%@ sind schon da", list))
        (context.getSystemService(android.content.Context.VIBRATOR_SERVICE) as? android.os.Vibrator)
            ?.vibrate(android.os.VibrationEffect.createWaveform(longArrayOf(0, 40, 80, 60), -1))
        de.koeven.meeterz.Diag.log("Ankunftsmoment: $text")
        moment = text to arrived.sorted()
    }
    // Eigener Effekt: neue Positionen starten den oberen neu und hätten das Ausblenden abgebrochen
    LaunchedEffect(moment) { if (moment != null) { kotlinx.coroutines.delay(6_000); moment = null } }
    androidx.compose.animation.AnimatedVisibility(moment != null, modifier) {
        val (text, ids) = moment ?: return@AnimatedVisibility
        Surface(Modifier.padding(horizontal = 24.dp).clickable { moment = null }, shape = RoundedCornerShape(20.dp), shadowElevation = 6.dp,
            border = androidx.compose.foundation.BorderStroke(2.dp, MaterialTheme.colorScheme.tertiary)) {
            Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                Row(horizontalArrangement = Arrangement.spacedBy((-12).dp)) {
                    ids.take(3).forEach { id -> friends.firstOrNull { it.friendId == id }?.let { Avatar(id, it.displayName, 40.dp) } }
                }
                Column(Modifier.padding(start = 12.dp)) {
                    Text(text, style = MaterialTheme.typography.titleMedium)
                    val place = guidance?.destination?.name ?: AppState.meetups.meetups.value.firstOrNull { it.isAccepted }?.placeName
                    place?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1) }
                }
            }
        }
    }
}

data class TimelineItem(val id: String, val name: String, val color: androidx.compose.ui.graphics.Color, val eta: Long?, val here: Boolean)

/**
 * Zeitleiste „Wer ist wann da“ (wie ArrivalTimeline auf iOS): rechts das Ziel („da“), links die späteste Ankunft (darunter Stufen 30/10 min). Jeder ist ein
 * Punkt in seiner Farbe an seiner Ankunftszeit; Namen abwechselnd über und unter der Linie, damit nichts überdeckt.
 */
@Composable
fun ArrivalTimeline(items: List<TimelineItem>) {
    val labelWidth = 72.dp
    val axis = 38.dp
    // Zweite Beschriftungszeile unter der Linie nur, wenn Namen sich überdecken würden (wie iOS) – sonst leerer Streifen
    var twoRows by remember { mutableStateOf(false) }
    androidx.compose.foundation.layout.BoxWithConstraints(Modifier.fillMaxWidth().height(if (twoRows) 80.dp else 48.dp)) {
        val w = maxWidth
        val flag = 16.dp   // rechts Platz für die Zielflagge am Linienende (wie iOS)
        val laid = TimelineLayout.layout(items, w.value, labelWidth.value, flag.value)
        val placed = laid.map { it.item to it.x.dp }
        val rows = laid.map { it.row }
        SideEffect { twoRows = rows.any { it == 1 } }
        androidx.compose.foundation.layout.Box(Modifier.width(w - flag).height(2.dp).offset(y = axis - 1.dp)
            .background(MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(1.dp)))
        Icon(Icons.Default.SportsScore, null, Modifier.offset(x = w - flag + 1.dp, y = axis - 7.dp).size(14.dp),
            tint = MaterialTheme.colorScheme.onSurfaceVariant)
        placed.forEachIndexed { i, (item, x) ->
            androidx.compose.foundation.layout.Box(Modifier.offset(x = x - 6.dp, y = axis - 6.dp).size(12.dp)
                .background(MaterialTheme.colorScheme.surface, androidx.compose.foundation.shape.CircleShape).padding(2.dp)
                .background(item.color, androidx.compose.foundation.shape.CircleShape))
            val labelX = laid[i].labelCenter.dp - labelWidth / 2
            Column(Modifier.offset(x = labelX, y = if (rows[i] == 0) 0.dp else axis + 8.dp).width(labelWidth),
                horizontalAlignment = Alignment.CenterHorizontally) {
                Text(item.name, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, maxLines = 1)
                Text(if (item.here) tr("da") else item.eta?.let { clock(it) } ?: "–",
                    style = MaterialTheme.typography.labelMedium.copy(fontFeatureSettings = "tnum"),
                    color = item.color)  // Zeit bzw. „da“ in der Farbe der Person (wie iOS)
            }
        }
    }
}


/** Auswahl Auto/Rad/zu Fuß je Person (iOS: modeMenu) */
@Composable
private fun ModeMenu(mode: de.koeven.meeterz.nav.TravelMode, onChange: (de.koeven.meeterz.nav.TravelMode) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        TextButton(onClick = { open = true }) { Text(mode.title) }
        androidx.compose.material3.DropdownMenu(open, { open = false }) {
            for (m in de.koeven.meeterz.nav.TravelMode.entries) {
                androidx.compose.material3.DropdownMenuItem(text = { Text(m.title) }, onClick = { open = false; onChange(m) })
            }
        }
    }
}

/**
 * Ort wählen, um einen Freund dorthin einzuladen (iOS: SearchView beim Einladen aus dem Freundesprofil, 02.12.):
 * Suchfeld, darunter gespeicherte Orte, sonst die Treffer.
 */
@Composable
fun PlacePickerScreen(title: String, onBack: () -> Unit, onPick: (PlaceSearch.Place) -> Unit) {
    androidx.activity.compose.BackHandler(onBack = onBack)
    var query by remember { mutableStateOf("") }
    var results by remember { mutableStateOf<List<PlaceSearch.Place>>(emptyList()) }
    val favorites by AppState.favorites.items.collectAsState()
    LaunchedEffect(query) {
        if (query.isBlank()) { results = emptyList(); return@LaunchedEffect }
        kotlinx.coroutines.delay(300)   // erst suchen, wenn kurz nicht getippt wird
        val me = AppState.lastLocation
        results = PlaceSearch.search(query, me?.latitude, me?.longitude)
    }
    GroupedPage(title, onBack = onBack) {
        androidx.compose.material3.OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth().padding(horizontal = 16.dp),
            singleLine = true, placeholder = { Text(tr("Ort oder Adresse suchen")) },
            leadingIcon = { androidx.compose.material3.Icon(androidx.compose.material.icons.Icons.Default.Search, null) })
        val rows: List<Triple<String, String?, () -> Unit>> = if (query.isBlank())
            favorites.map { f -> Triple(f.label, f.address, { onPick(PlaceSearch.Place(f.label, f.address, f.lat, f.lng)) }) }
        else results.map { p -> Triple(p.name, p.address, { onPick(p) }) }
        if (rows.isNotEmpty()) Group(if (query.isBlank()) tr("Gespeicherte Orte") else null) {
            rows.forEachIndexed { i, (name, address, pick) ->
                if (i > 0) GroupDivider()
                Column(Modifier.fillMaxWidth().clickable(onClick = pick).padding(horizontal = 16.dp, vertical = 12.dp)) {
                    Text(name, style = MaterialTheme.typography.bodyLarge)
                    address?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
                }
            }
        }
    }
}

/**
 * Lage der Punkte und Namen auf der Zeitleiste (wie iOS ArrivalTimeline.layout) – gemeinsam für Handy und Android Auto.
 * Linkes Ende = längste Restfahrzeit, mindestens 20 min: wer weniger vor sich hat, wandert gleichmäßig aufs Ziel zu (vorher
 * Stufen 30/10 min, bei 10 min sprang der Punkt zurück). Wer schon da ist, zählt nicht mit. Namen in einer Zeile
 * nebeneinandergeschoben statt zweiter Zeile; nur wenn es gar nicht passt, weichen Überzählige unter die Linie aus (03.12.).
 */
object TimelineLayout {
    data class Placed(val item: TimelineItem, val x: Float, val labelCenter: Float, val row: Int)

    fun layout(items: List<TimelineItem>, width: Float, labelWidth: Float, flag: Float, inset: Float = 6f,
               now: Long = System.currentTimeMillis() / 1000): List<Placed> {
        val longest = (items.filter { !it.here }.mapNotNull { it.eta }.maxOrNull() ?: now) - now
        val span = maxOf(longest, 20 * 60L).toFloat()
        val xs = items.map { item ->
            val f = if (item.here) 1f else item.eta?.let { 1f - ((it - now) / span).coerceIn(0f, 1f) } ?: 0f
            item to (inset + (width - flag - inset * 2) * f)
        }.sortedBy { it.second }
        val half = labelWidth / 2
        val centers = xs.map { it.second.coerceIn(half, maxOf(half, width - half)) }.toMutableList()
        for (i in centers.size - 2 downTo 0) centers[i] = minOf(centers[i], centers[i + 1] - labelWidth)
        if (centers.isNotEmpty()) centers[0] = maxOf(centers[0], half)
        for (i in 1 until centers.size) centers[i] = maxOf(centers[i], centers[i - 1] + labelWidth)
        var right = Float.NEGATIVE_INFINITY
        return xs.mapIndexed { i, (item, x) ->
            if (centers[i] - half >= right - 0.5f && centers[i] + half <= width + 0.5f) {
                right = centers[i] + half
                Placed(item, x, centers[i], 0)
            } else Placed(item, x, x.coerceIn(half, maxOf(half, width - half)), 1)
        }
    }
}
