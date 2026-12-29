package de.koeven.meeterz.ui

import de.koeven.meeterz.tr
import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import com.mapbox.navigation.core.lifecycle.MapboxNavigationApp
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.background
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.Place
import androidx.compose.material.icons.filled.DirectionsCar
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import de.koeven.meeterz.AppState
import de.koeven.meeterz.auth.AuthRepository
import de.koeven.meeterz.data.Profile
import de.koeven.meeterz.live.LocationSharingService
import de.koeven.meeterz.nav.NavigationController
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    companion object {
        /** App öffnen und Route zu diesem Ort zeigen (Losfahr-Erinnerung, Widget „Nächstes Ziel“) */
        fun planIntent(c: Context, name: String, lat: Double, lng: Double) = android.content.Intent(c, MainActivity::class.java)
            .setFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK or android.content.Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .putExtra("plan_name", name).putExtra("plan_lat", lat).putExtra("plan_lng", lng)
    }

    private fun handle(intent: android.content.Intent?) {
        // Einladung, App schon installiert: meeterz://invite?von=…
        de.koeven.meeterz.data.Invite.handle(intent?.data)?.let { h ->
            intent?.data = null
            AppState.scope.launch { de.koeven.meeterz.data.Invite.accept(h) }
            return
        }
        intent?.getStringExtra("action")?.let { action ->
            intent.removeExtra("action")
            AppState.scope.launch {
                when (action) {
                    "share" -> AppState.shareLocation(AppState.sharingMode)
                    "pause" -> AppState.setSharing(false)
                    "incognito" -> AppState.startIncognito(3600)
                }
            }
            return
        }
        intent?.getStringExtra("friend_id")?.let { id ->
            intent.removeExtra("friend_id")
            val f = AppState.friends.value.firstOrNull { it.friendId == id }
            val p = AppState.hub.positions.value[id]
            if (f != null && p != null) AppState.openPlace.value = NavigationController.Destination(f.displayName, p.lat, p.lng)
            return
        }
        val name = intent?.getStringExtra("plan_name") ?: return
        AppState.openMode.value = intent.getStringExtra("plan_mode")?.let { k -> de.koeven.meeterz.nav.TravelMode.entries.firstOrNull { it.key == k } }
        intent.removeExtra("plan_mode")
        AppState.openPlace.value = NavigationController.Destination(name, intent.getDoubleExtra("plan_lat", 0.0), intent.getDoubleExtra("plan_lng", 0.0))
        intent.removeExtra("plan_name")
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        handle(intent)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handle(intent)
        UiPreferences.init(this)
        MapboxNavigationApp.attach(this)
        lifecycle.addObserver(object : androidx.lifecycle.DefaultLifecycleObserver {
            override fun onStart(owner: androidx.lifecycle.LifecycleOwner) {
                AppState.foreground = true
                AppState.scope.launch { AppState.refreshFriends(); AppState.messages.refresh(); AppState.meetups.refresh() }   // im Hintergrund nur alle 5 Min.
            }
            override fun onStop(owner: androidx.lifecycle.LifecycleOwner) { AppState.foreground = false }
        })
        setContent {
            MeeterzTheme {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) { Root() }
            }
        }
    }
}

@Composable
private fun Root() {
    val state by AppState.auth.state.collectAsState()
    when (val s = state) {
        AuthRepository.State.Loading -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        AuthRepository.State.SignedOut -> LoginScreen()
        is AuthRepository.State.NeedsProfile -> OnboardingScreen(s.userId, s.suggestedName)
        is AuthRepository.State.Ready -> {
            LaunchedEffect(s.profile.id) { AppState.startSession(s.profile.id) }
            LocationPublisher(s.profile)
            MapScreen()
        }
    }
}

@Composable
private fun LoginScreen() {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val error by AppState.auth.error.collectAsState()
    Column(
        Modifier.fillMaxSize().padding(32.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        // Echtes Logo, darunter drei kurze Nutzenzeilen (wie iOS, 02.12.)
        androidx.compose.material3.Icon(androidx.compose.ui.res.painterResource(de.koeven.meeterz.R.drawable.logo_mark), null,
            Modifier.width(132.dp), tint = MaterialTheme.colorScheme.primary)
        Text(tr("Meeterz"), style = MaterialTheme.typography.headlineLarge)
        Column(Modifier.padding(vertical = 16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Benefit(androidx.compose.material.icons.Icons.Default.Groups, tr("Freunde live auf der Karte sehen"))
            Benefit(androidx.compose.material.icons.Icons.Default.Place, tr("Unterwegs treffen – Meeterz findet den Punkt"))
            Benefit(androidx.compose.material.icons.Icons.Default.DirectionsCar, tr("Im Konvoi fahren, auch mit Android Auto"))
        }
        Button(onClick = { scope.launch { AppState.auth.signInWithGoogle(context) } }, Modifier.fillMaxWidth()) {
            Text(tr("Mit Google anmelden"))
        }
        // Für das Prüf-Konto (Store-Review) und bestehende E-Mail-Konten, wie iOS
        var emailLogin by remember { mutableStateOf(false) }
        androidx.compose.material3.TextButton(onClick = { emailLogin = true }) { Text(tr("Mit E-Mail anmelden")) }
        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        if (emailLogin) {
            var email by remember { mutableStateOf("") }
            var password by remember { mutableStateOf("") }
            var busy by remember { mutableStateOf(false) }
            androidx.compose.material3.AlertDialog(
                onDismissRequest = { emailLogin = false },
                title = { Text(tr("Mit E-Mail anmelden")) },
                text = {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        androidx.compose.material3.OutlinedTextField(email, { email = it }, label = { Text(tr("E-Mail")) }, singleLine = true,
                            keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(keyboardType = androidx.compose.ui.text.input.KeyboardType.Email))
                        androidx.compose.material3.OutlinedTextField(password, { password = it }, label = { Text(tr("Passwort")) }, singleLine = true,
                            visualTransformation = androidx.compose.ui.text.input.PasswordVisualTransformation(),
                            keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(keyboardType = androidx.compose.ui.text.input.KeyboardType.Password))
                        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                    }
                },
                confirmButton = {
                    androidx.compose.material3.TextButton(enabled = !busy && email.isNotBlank() && password.length >= 6, onClick = {
                        scope.launch { busy = true; AppState.auth.signInWithEmail(email, password); busy = false }
                    }) { Text(tr("Anmelden")) }
                },
                dismissButton = { androidx.compose.material3.TextButton(onClick = { emailLogin = false }) { Text(tr("Abbrechen")) } },
            )
        }
    }
}

@Composable
private fun Benefit(icon: androidx.compose.ui.graphics.vector.ImageVector, text: String) {
    androidx.compose.foundation.layout.Row(verticalAlignment = Alignment.CenterVertically) {
        androidx.compose.foundation.layout.Box(Modifier.size(40.dp).background(MaterialTheme.colorScheme.surfaceVariant, androidx.compose.foundation.shape.CircleShape),
            contentAlignment = Alignment.Center) {
            androidx.compose.material3.Icon(icon, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(20.dp))
        }
        Text(text, Modifier.padding(start = 12.dp), style = MaterialTheme.typography.bodyLarge)
    }
}

@Composable
private fun OnboardingScreen(userId: String, suggestedName: String?) {
    val scope = rememberCoroutineScope()
    var name by remember { mutableStateOf(suggestedName ?: "") }
    var handle by remember { mutableStateOf("") }
    val error by AppState.auth.error.collectAsState()
    // Wie iOS (RootView): „Wie sollen dich deine Freunde sehen?“, Anzeigename, Benutzername mit Regeln, „Los geht's“
    val handleValid = Regex("^[a-z0-9_]{3,20}$").matches(handle.lowercase())
    Column(Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding().padding(24.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
        Text(tr("Wie sollen dich\ndeine Freunde sehen?"), style = MaterialTheme.typography.headlineMedium, modifier = Modifier.padding(top = 40.dp))
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(tr("Anzeigename"), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            OutlinedTextField(name, { name = it }, placeholder = { Text(tr("z. B. Luca")) }, singleLine = true, modifier = Modifier.fillMaxWidth())
        }
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(tr("Benutzername"), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            OutlinedTextField(handle, { handle = it }, placeholder = { Text("@benutzername") }, singleLine = true, modifier = Modifier.fillMaxWidth())
            Text(tr("Darüber finden dich Freunde. 3–20 Zeichen: a–z, 0–9, _"), style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        error?.let { Text(if (it.contains("duplicate")) tr("Dieser Benutzername ist schon vergeben.") else it,
            color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall) }
        androidx.compose.foundation.layout.Spacer(Modifier.weight(1f))
        Button(
            onClick = { scope.launch { AppState.auth.createProfile(userId, handle, name) } },
            enabled = name.isNotBlank() && handleValid,
            modifier = Modifier.fillMaxWidth(),
        ) { Text(tr("Los geht's")) }
    }
}

/** Nach der Erlaubnis den Dienst starten, der den Standort auch im Hintergrund sendet */
@Composable
private fun LocationPublisher(profile: Profile) {
    val context = LocalContext.current
    var granted by remember { mutableStateOf(hasLocation(context)) }
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        granted = result[Manifest.permission.ACCESS_FINE_LOCATION] == true || result[Manifest.permission.ACCESS_COARSE_LOCATION] == true
    }
    LaunchedEffect(Unit) {
        if (!granted) {
            val wanted = mutableListOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
            if (Build.VERSION.SDK_INT >= 33) wanted += Manifest.permission.POST_NOTIFICATIONS
            launcher.launch(wanted.toTypedArray())
        }
    }
    LaunchedEffect(granted, profile.id) {
        if (granted) LocationSharingService.start(context)
    }
}

private fun hasLocation(context: Context) =
    ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED ||
        ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED
