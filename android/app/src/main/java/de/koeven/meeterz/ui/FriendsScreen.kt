package de.koeven.meeterz.ui

import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Directions
import androidx.compose.material.icons.filled.Flag
import androidx.compose.material.icons.filled.Event
import androidx.compose.material.icons.automirrored.filled.Chat
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.heightIn
import androidx.compose.ui.draw.clip
import androidx.compose.material.icons.filled.PersonAdd
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Event
import de.koeven.meeterz.tr
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.PersonRemove
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material.icons.filled.LocationOn
import androidx.compose.material.icons.filled.LocationOff
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.DirectionsCar
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.Button
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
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
import de.koeven.meeterz.auth.AuthRepository
import de.koeven.meeterz.live.LocationSharingService
import kotlinx.coroutines.launch

/**
 * Freunde und Profil wie iOS (FriendsView): Titel „Hallo Luca“, Zahnrad zu den Einstellungen, Profilbild,
 * Freund hinzufügen, Anfragen, deine Freunde (Aktionen im Menü statt Wischgesten), Gesendet.
 */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
fun FriendsScreen(onClose: () -> Unit, onSettings: () -> Unit = {}, onMeetups: () -> Unit = {},
                  onTrips: () -> Unit = {}, onGroupMeetup: () -> Unit = {}, onFocus: (de.koeven.meeterz.data.FriendRow) -> Unit = {},
                  onNavigate: (name: String, lat: Double, lng: Double) -> Unit = { _, _, _ -> }) {
    // Antippen eines Freundes öffnet sein Profil (vorher nur ein Menü – wie iOS, 02.12.)
    var profileOf by remember { mutableStateOf<String?>(null) }
    profileOf?.let { id ->
        FriendProfileScreen(id, onBack = { profileOf = null }, onFocus = onFocus, onNavigate = onNavigate)
        return
    }
    BackHandler(onBack = onClose)
    val scope = rememberCoroutineScope()
    val auth by AppState.auth.state.collectAsState()
    val profile = (auth as? AuthRepository.State.Ready)?.profile
    val friends by AppState.friends.collectAsState()
    val error by AppState.friendError.collectAsState()
    val live by AppState.hub.positions.collectAsState()
    val routes by AppState.routes.routes.collectAsState()
    var handle by remember { mutableStateOf("") }
    var mutedVersion by remember { mutableStateOf(0) }
    val hiddenFrom by AppState.hiddenFrom.collectAsState()
    val hiddenForMe by de.koeven.meeterz.social.Passengers.hiddenForMe.collectAsState()
    val first = profile?.displayName?.split(" ")?.firstOrNull().orEmpty()

    var adding by remember { mutableStateOf(false) }
    val context = androidx.compose.ui.platform.LocalContext.current
    GroupedPage(if (first.isEmpty()) tr("Hallo") else tr("Hallo %@", first), onBack = onClose, trailing = {
        Row {
            // Freund hinzufügen als ＋ oben (vorher eigener Abschnitt über der Freundesliste – wie iOS, 02.12.)
            IconButton(onClick = { adding = true }) { Icon(Icons.Default.PersonAdd, tr("Freund hinzufügen"), tint = MaterialTheme.colorScheme.primary) }
            IconButton(onClick = onSettings) { Icon(Icons.Default.Settings, tr("Einstellungen"), tint = MaterialTheme.colorScheme.primary) }
        }
    }) {
        if (adding) androidx.compose.material3.AlertDialog(
            onDismissRequest = { adding = false; handle = "" },
            title = { Text(tr("Freund hinzufügen")) },
            text = {
                Column {
                    OutlinedTextField(handle, { handle = it }, singleLine = true, placeholder = { Text("@benutzername") })
                    profile?.let { Text(tr("Dein Benutzername: @%@", it.handle), Modifier.padding(top = 8.dp),
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
                }
            },
            confirmButton = {
                val clean = handle.replace("@", "")
                TextButton(enabled = clean.length >= 3, onClick = {
                    adding = false
                    scope.launch { if (AppState.sendFriendRequest(clean)) handle = "" }
                }) { Text(tr("Hinzufügen")) }
            },
            dismissButton = { TextButton(onClick = { adding = false; handle = "" }) { Text(tr("Abbrechen")) } },
        )
        // Kopfkarte: großes Foto (Antippen ändert es), Name, Benutzername, Einladen – vorher Abschnitt „Profilbild“ (wie iOS)
        profile?.let { p ->
            Group(footer = tr("Dein Foto sehen nur Freunde, deren Anfrage du angenommen hast. Ohne Foto erscheinen deine Initialen.")) {
                Column(Modifier.fillMaxWidth().padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    AvatarEditor(p, 88.dp)
                    Text(p.displayName, style = MaterialTheme.typography.titleLarge)
                    Text("@${p.handle}", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    androidx.compose.material3.FilledTonalButton(onClick = {
                        // Link statt Benutzername: Antippen → laden → anmelden → die Anfrage kommt von selbst (wie iOS)
                        val text = tr("Lass uns bei Meeterz sehen, wo wir gerade sind:") + " " + de.koeven.meeterz.data.Invite.link(p.handle)
                        context.startActivity(android.content.Intent.createChooser(android.content.Intent(android.content.Intent.ACTION_SEND)
                            .setType("text/plain").putExtra(android.content.Intent.EXTRA_TEXT, text), null))
                    }) {
                        Icon(Icons.Default.Share, null, Modifier.size(18.dp)); Text(tr("Freunde einladen"), Modifier.padding(start = 8.dp))
                    }
                }
            }
        }
        error?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall) }

        val incoming = friends.filter { !it.isAccepted && it.incoming }
        if (incoming.isNotEmpty()) Group(tr("Anfragen")) {
            incoming.forEachIndexed { i, row ->
                if (i > 0) GroupDivider()
                Row(Modifier.padding(start = 16.dp, end = 8.dp, top = 8.dp, bottom = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    FriendLabel(row, Modifier.weight(1f))
                    IconButton(onClick = { scope.launch { AppState.respond(row, false) } }) { Icon(Icons.Default.Close, tr("Ablehnen")) }
                    Button(onClick = { scope.launch { AppState.respond(row, true) } }) { Text(tr("Annehmen")) }
                }
            }
        }

        val accepted = friends.filter { it.isAccepted }
        Group(tr("Deine Freunde")) {
            if (accepted.isEmpty()) {
                Text(tr("Füge jemanden oben mit ＋ über den Benutzernamen hinzu – oder schick eine Einladung."), Modifier.padding(16.dp),
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            accepted.forEachIndexed { i, row ->
                if (i > 0) GroupDivider()
                var menu by remember { mutableStateOf(false) }
                val hidden = row.friendId in hiddenFrom
                val offMap = row.friendId in hiddenForMe
                val muted = mutedVersion >= 0 && de.koeven.meeterz.sound.SoundStore.isMuted(row.friendId)
                val status = when {
                    routes.containsKey(row.friendId) -> tr("unterwegs")
                    live[row.friendId] != null -> ago(live[row.friendId]!!.ageSeconds)
                    else -> tr("teilt nicht")
                }
                Box {
                    Row(Modifier.fillMaxWidth().combinedClickable(onClick = { profileOf = row.friendId }, onLongClick = { menu = true })
                        .padding(start = 16.dp, end = 8.dp, top = 8.dp, bottom = 8.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        // Schlank: eine Unterzeile („unterwegs · 12 km“) und rechts ein Symbol; Weiteres im Menü (wie iOS, 02.12.)
                        val pos = live[row.friendId]
                        val me = AppState.lastLocation
                        val distance = if (pos != null && me != null) distanceText(de.koeven.meeterz.ev.ChargePlanner.distance(me.latitude, me.longitude, pos.lat, pos.lng)) else null
                        FriendLabel(row, Modifier.weight(1f), listOfNotNull(status, distance).joinToString(" · "), hidden)
                        // Als runder Knopf erkennbar (vorher nacktes Symbol – wie iOS, 02.12.)
                        if (offMap) RowIconButton(Icons.Default.LocationOff, tr("Auf meiner Karte einblenden"), MaterialTheme.colorScheme.onSurfaceVariant) {
                            de.koeven.meeterz.social.Passengers.setHiddenForMe(row.friendId, false)
                        } else if (pos != null) RowIconButton(Icons.Default.LocationOn, tr("Auf Karte anzeigen"), MaterialTheme.colorScheme.primary) { onFocus(row) }
                        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    DropdownMenu(menu, { menu = false }) {
                        // Auf der Karte zeigen (vorher im „Unterwegs“-Fenster – wie iOS, 24.11.)
                        if (live[row.friendId] != null || row.lat != null) DropdownMenuItem(text = { Text(tr("Auf Karte anzeigen")) },
                            leadingIcon = { Icon(Icons.Default.LocationOn, null) },
                            onClick = { menu = false; onFocus(row) })
                        DropdownMenuItem(text = { Text(if (hidden) tr("Standort wieder zeigen") else tr("Standort vor %@ verbergen", row.displayName)) },
                            leadingIcon = { Icon(if (hidden) Icons.Default.Visibility else Icons.Default.VisibilityOff, null) },
                            onClick = { menu = false; scope.launch { AppState.setHidden(row.friendId, !hidden) } })
                        DropdownMenuItem(text = { Text(if (offMap) tr("Auf meiner Karte einblenden") else tr("Auf meiner Karte ausblenden")) },
                            leadingIcon = { Icon(if (offMap) Icons.Default.LocationOn else Icons.Default.LocationOff, null) },
                            onClick = { menu = false; de.koeven.meeterz.social.Passengers.setHiddenForMe(row.friendId, !offMap) })
                        DropdownMenuItem(text = { Text(if (muted) tr("%@ abspielen", row.displayName) else tr("Schnipsel stumm")) },
                            leadingIcon = { Icon(if (muted) Icons.AutoMirrored.Filled.VolumeUp else Icons.AutoMirrored.Filled.VolumeOff, null) },
                            onClick = { menu = false; de.koeven.meeterz.sound.SoundStore.setMuted(row.friendId, !muted); mutedVersion++ })
                        DropdownMenuItem(text = { Text(tr("Entfernen"), color = MaterialTheme.colorScheme.error) },
                            leadingIcon = { Icon(Icons.Default.PersonRemove, null, tint = MaterialTheme.colorScheme.error) },
                            onClick = { menu = false; scope.launch { AppState.removeFriend(row) } })
                    }
                }
            }
        }

        val outgoing = friends.filter { !it.isAccepted && !it.incoming }
        if (outgoing.isNotEmpty()) Group(tr("Gesendet")) {
            outgoing.forEachIndexed { i, row ->
                if (i > 0) GroupDivider()
                Row(Modifier.padding(start = 16.dp, end = 8.dp, top = 8.dp, bottom = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    FriendLabel(row, Modifier.weight(1f))
                    TextButton(onClick = { scope.launch { AppState.removeFriend(row) } }) {
                        Text(tr("Zurückziehen"), color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }

        // Treffen, Gruppen-Treffen und Fahrten – früher im „Unterwegs“-Fenster, jetzt am Ende des Profils (wie iOS, 24.11.)
        val meetups by AppState.meetups.meetups.collectAsState()
        val meetupCount = meetups.filter { it.isAccepted || it.isPending }.map { it.groupId ?: it.id }.toSet().size
        val convoy by de.koeven.meeterz.data.ConvoyFeed.key.collectAsState()
        val anyOnMap = accepted.any { live[it.friendId] != null }
        Group(tr("Treffen & Fahrten")) {
            if (meetupCount > 0) {
                NavRow(if (meetupCount == 1) tr("1 Treffen") else tr("%lld Treffen", meetupCount), icon = Icons.Default.Event, onClick = onMeetups)
                GroupDivider()
            }
            if (anyOnMap) {
                NavRow(tr("Gruppen-Treffen planen"), icon = Icons.Default.Groups, onClick = onGroupMeetup)
                GroupDivider()
            }
            NavRow(if (convoy != null) tr("Konvoi-Feed & Fahrten") else tr("Fahrten"),
                icon = if (convoy != null) Icons.Default.DirectionsCar else Icons.Default.History, onClick = onTrips)
        }
    }
}

/** Avatar mit Name und Unterzeile – sonst @Benutzername (iOS: FriendLabel) */
@Composable
private fun FriendLabel(row: de.koeven.meeterz.data.FriendRow, modifier: Modifier = Modifier, subtitle: String? = null, hidden: Boolean = false) {
    Row(modifier, verticalAlignment = Alignment.CenterVertically) {
        Avatar(row.friendId, row.displayName, 40.dp)
        Column(Modifier.padding(start = 12.dp)) {
            Text(row.displayName, style = MaterialTheme.typography.titleMedium)
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (hidden) Icon(Icons.Default.VisibilityOff, tr("Standort verborgen"), tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(end = 4.dp).size(14.dp))
                Text(subtitle ?: "@${row.handle}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

/** „live“ / „vor 5 Min.“ / „vor 2 Std.“ (wie iOS Format.age) */
internal fun ago(seconds: Double): String = when {
    seconds < 60 -> tr("live")
    seconds < 3600 -> tr("vor %lld Min.", (seconds / 60).toInt())
    else -> tr("vor %lld Std.", (seconds / 3600).toInt())
}

/** Runder Knopf in einer Listenzeile (wie iOS RowIconButton) */
@Composable
private fun RowIconButton(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, tint: androidx.compose.ui.graphics.Color, onClick: () -> Unit) {
    Box(Modifier.size(44.dp).clickable(onClick = onClick), contentAlignment = Alignment.Center) {
        Box(Modifier.size(40.dp).background(MaterialTheme.colorScheme.surfaceVariant, androidx.compose.foundation.shape.CircleShape),
            contentAlignment = Alignment.Center) { Icon(icon, label, tint = tint, modifier = Modifier.size(20.dp)) }
    }
}

/** Profil eines Freundes aus der Liste: Foto, Status, Ziel, Aktionen und Einstellungen zu ihm (wie iOS FriendProfileView) */
@Composable
private fun FriendProfileScreen(friendId: String, onBack: () -> Unit, onFocus: (de.koeven.meeterz.data.FriendRow) -> Unit,
                                onNavigate: (String, Double, Double) -> Unit) {
    BackHandler(onBack = onBack)
    val scope = rememberCoroutineScope()
    val context = androidx.compose.ui.platform.LocalContext.current
    val friends by AppState.friends.collectAsState()
    val live by AppState.hub.positions.collectAsState()
    val routes by AppState.routes.routes.collectAsState()
    val hiddenFrom by AppState.hiddenFrom.collectAsState()
    val hiddenForMe by de.koeven.meeterz.social.Passengers.hiddenForMe.collectAsState()
    val row = friends.firstOrNull { it.friendId == friendId && it.isAccepted } ?: return onBack()
    val pos = live[friendId]
    val route = routes[friendId]
    val me = AppState.lastLocation
    val distance = if (pos != null && me != null) distanceText(de.koeven.meeterz.ev.ChargePlanner.distance(me.latitude, me.longitude, pos.lat, pos.lng)) else null
    var replies by remember { mutableStateOf(false) }
    var confirmRemove by remember { mutableStateOf(false) }
    // Einladen: erst Ort wählen, dann die Einladung mit dem Freund vorausgewählt (wie iOS, 02.12.)
    var pickingPlace by remember { mutableStateOf(false) }
    var inviteTo by remember { mutableStateOf<de.koeven.meeterz.nav.PlaceSearch.Place?>(null) }
    if (pickingPlace) {
        PlacePickerScreen(tr("Zu einem Ort einladen"), onBack = { pickingPlace = false }) { p -> pickingPlace = false; inviteTo = p }
        return
    }
    inviteTo?.let { p -> InviteFriendsDialog(p.name, p.address, p.lat, p.lng, onClose = { inviteTo = null }, preselected = friendId) }
    GroupedPage(row.firstName, onBack = onBack) {
        Column(Modifier.fillMaxWidth().padding(vertical = 8.dp), horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Avatar(friendId, row.displayName, 96.dp)
            Text(row.displayName, style = MaterialTheme.typography.titleLarge)
            Text("@${row.handle}", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text(listOfNotNull(pos?.let { ago(it.ageSeconds) } ?: tr("teilt nicht"), distance, route?.let { tr("an %@", clockAt(it.eta)) }).joinToString(" · "),
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Row(Modifier.padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (pos != null) ProfileTile(tr("Hinfahren"), Icons.Default.Directions, true, Modifier.weight(1f)) { onNavigate(row.displayName, pos.lat, pos.lng) }
            Box(Modifier.weight(1f)) {
                ProfileTile(tr("Bescheid"), Icons.AutoMirrored.Filled.Chat, pos == null, Modifier.fillMaxWidth()) { replies = true }
                androidx.compose.material3.DropdownMenu(replies, { replies = false }) {
                    for (text in de.koeven.meeterz.data.MessagesStore.quickReplies(null)) {
                        androidx.compose.material3.DropdownMenuItem(text = { Text(text) }, onClick = {
                            replies = false
                            scope.launch {
                                val n = AppState.messages.send(text, listOf(friendId))
                                android.widget.Toast.makeText(context, if (n > 0) tr("Gesendet") else tr("Nachricht nicht gesendet"), android.widget.Toast.LENGTH_SHORT).show()
                            }
                        })
                    }
                }
            }
            if (pos != null) ProfileTile(if (route == null) tr("Karte") else tr("Route"), Icons.Default.LocationOn, false, Modifier.weight(1f)) { onFocus(row) }
            ProfileTile(tr("Einladen"), Icons.Default.Event, false, Modifier.weight(1f)) { pickingPlace = true }
        }
        route?.let { r ->
            Group {
                ValueRow(tr("Ziel"), r.destinationName ?: tr("Unterwegs"))
                GroupDivider()
                ValueRow(tr("Ankunft"), clockAt(r.eta))
                GroupDivider()
                NavRow(tr("Zum Ziel von %@ navigieren", row.displayName), icon = Icons.Default.Flag) {
                    onNavigate(r.destinationName ?: tr("Ziel von %@", row.displayName), r.destLat, r.destLng)
                }
            }
        }
        Group(footer = tr("„Auf meiner Karte zeigen“ betrifft nur dich. Ohne „Meinen Standort sehen lassen“ sieht %@ weder deinen Standort noch deine Route.", row.firstName)) {
            ToggleRow(tr("Auf meiner Karte zeigen"), friendId !in hiddenForMe) { de.koeven.meeterz.social.Passengers.setHiddenForMe(friendId, !it) }
            GroupDivider()
            ToggleRow(tr("Meinen Standort sehen lassen"), friendId !in hiddenFrom) { on -> scope.launch { AppState.setHidden(friendId, !on) } }
        }
        Group {
            NavRow(tr("Freund entfernen")) { confirmRemove = true }
        }
    }
    if (confirmRemove) androidx.compose.material3.AlertDialog(
        onDismissRequest = { confirmRemove = false },
        title = { Text(tr("%@ entfernen?", row.displayName)) },
        confirmButton = { TextButton(onClick = { confirmRemove = false; scope.launch { AppState.removeFriend(row) }; onBack() }) {
            Text(tr("Entfernen"), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { confirmRemove = false }) { Text(tr("Abbrechen")) } },
    )
}

/** Kachel wie im Freund-Fenster */
@Composable
private fun ProfileTile(label: String, icon: androidx.compose.ui.graphics.vector.ImageVector, primary: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val bg = if (primary) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surface
    val fg = if (primary) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurface
    Column(modifier.heightIn(min = 64.dp).clip(androidx.compose.foundation.shape.RoundedCornerShape(12.dp)).background(bg)
        .clickable(onClick = onClick).padding(vertical = 10.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
        Icon(icon, null, tint = fg, modifier = Modifier.size(22.dp))
        Text(label, color = fg, style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold, maxLines = 1,
            modifier = Modifier.padding(top = 4.dp))
    }
}
