package de.koeven.meeterz.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.material3.Typography
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.sp
import de.koeven.meeterz.R

/** Farben wie Theme.swift: Mint als Akzent, Petrol als Grund, Bernstein für „unterwegs/da“ */
object MeeterzColors {
    val mint = Color(0xFF6FF3DA)
    val mintLight = Color(0xFF0B7F70)
    val petrol = Color(0xFF062A32)
    val amber = Color(0xFFFFC857)
}

/**
 * Vollständiges Farbschema wie Theme.swift: neutrale Rampe mit leichtem Petrol-Stich, Mint als einziger Akzent.
 * Alle Rollen gesetzt, damit nichts aus dem lila Material-Standard durchscheint.
 */
private val Dark = darkColorScheme(
    primary = MeeterzColors.mint, onPrimary = Color(0xFF062A32),
    primaryContainer = Color(0xFF1F282A), onPrimaryContainer = Color(0xFFECF1F1),
    secondary = Color(0xFF8D9A9C), onSecondary = Color(0xFF111719),
    secondaryContainer = Color(0xFF283234), onSecondaryContainer = Color(0xFFECF1F1),
    tertiary = MeeterzColors.amber, onTertiary = Color(0xFF111719),
    background = Color(0xFF111719), onBackground = Color(0xFFECF1F1),
    surface = Color(0xFF182022), onSurface = Color(0xFFECF1F1),
    surfaceVariant = Color(0xFF1F282A), onSurfaceVariant = Color(0xFF8D9A9C),
    surfaceContainerLowest = Color(0xFF111719), surfaceContainerLow = Color(0xFF151C1E), surfaceContainer = Color(0xFF182022),
    surfaceContainerHigh = Color(0xFF1F282A), surfaceContainerHighest = Color(0xFF263033),
    surfaceTint = Color.Transparent,
    outline = Color(0xFF3A4547), outlineVariant = Color(0xFF283234),
    error = Color(0xFFFF5A5F), onError = Color(0xFF111719),
)

private val Light = lightColorScheme(
    primary = MeeterzColors.mintLight, onPrimary = Color.White,
    primaryContainer = Color(0xFFE9EEEE), onPrimaryContainer = Color(0xFF121A1C),
    secondary = Color(0xFF5A6769), onSecondary = Color.White,
    secondaryContainer = Color(0xFFE2E8E8), onSecondaryContainer = Color(0xFF121A1C),
    tertiary = Color(0xFFA86B00), onTertiary = Color.White,
    background = Color(0xFFF3F5F5), onBackground = Color(0xFF121A1C),
    surface = Color.White, onSurface = Color(0xFF121A1C),
    surfaceVariant = Color(0xFFE9EEEE), onSurfaceVariant = Color(0xFF5A6769),
    surfaceContainerLowest = Color.White, surfaceContainerLow = Color(0xFFF7F9F9), surfaceContainer = Color(0xFFF3F5F5),
    surfaceContainerHigh = Color(0xFFEDF1F1), surfaceContainerHighest = Color(0xFFE6EBEB),
    surfaceTint = Color.Transparent,
    outline = Color(0xFFB9C3C4), outlineVariant = Color(0xFFDCE2E2),
    error = Color(0xFFD92D35), onError = Color.White,
)

@Composable
fun MeeterzTheme(content: @Composable () -> Unit) {
    val appearance by UiPreferences.appearance.collectAsState()
    val dark = when (appearance) {
        "dark" -> true
        "light" -> false
        else -> isSystemInDarkTheme()
    }
    MaterialTheme(colorScheme = if (dark) Dark else Light, typography = MeeterzType, content = content)
}

/**
 * Titel, Überschriften und Knöpfe abgerundet und halbfett wie auf iOS (SF Rounded, Theme.display/title);
 * Fließtext bleibt in der Systemschrift. Nunito (OFL, android/licenses) als Gegenstück zu SF Rounded.
 */
@OptIn(ExperimentalTextApi::class)
private val Rounded = FontFamily(
    Font(R.font.nunito, FontWeight.SemiBold, variationSettings = FontVariation.Settings(FontVariation.weight(600))),
    Font(R.font.nunito, FontWeight.Medium, variationSettings = FontVariation.Settings(FontVariation.weight(500))),
)

/**
 * Vier Stufen wie iOS (Theme.display/title, .subheadline, .footnote): Display 22 · Titel 17 · Text 15 · Klein 13; nur
 * Quellenangaben kleiner (labelSmall). sp wächst mit der Schriftgröße des Systems mit (02.12.).
 */
private val MeeterzType = Typography().run {
    fun TextStyle.rounded() = copy(fontFamily = Rounded, fontWeight = FontWeight.SemiBold)
    fun TextStyle.size(sp: Int, line: Int) = copy(fontSize = sp.sp, lineHeight = line.sp)
    copy(
        displaySmall = displaySmall.rounded(),
        headlineLarge = headlineLarge.rounded(), headlineMedium = headlineMedium.rounded(),
        headlineSmall = titleLarge.rounded().size(22, 28),
        titleLarge = titleLarge.rounded().size(22, 28), titleMedium = titleMedium.rounded().size(17, 22),
        titleSmall = titleSmall.rounded().size(15, 20),
        bodyLarge = bodyLarge.size(17, 22), bodyMedium = bodyMedium.size(15, 20), bodySmall = bodySmall.size(13, 18),
        labelLarge = labelLarge.rounded().size(15, 20), labelMedium = labelMedium.size(13, 18),
    )
}
