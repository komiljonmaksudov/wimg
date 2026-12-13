package com.wimg.app.tour

import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import com.wimg.app.bridge.LibWimg
import com.wimg.app.bridge.WimgJni
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
data class TourStepDef(val target: String, val title: String, val text: String, val gesture: String = "tap", val event: String)

@Serializable
data class TourEndDef(val title: String, val text: String, val where: String)

@Serializable
data class TourDef(
    val id: String,
    val title: String,
    val desc: String = "",
    /** Extra search words (Suche finds the tour by them). */
    val words: String = "",
    val seconds: Int = 0,
    val steps: List<TourStepDef>,
    val end: TourEndDef,
)

private val tourJson = Json { ignoreUnknownKeys = true }

/** The tours built into libwimg (for the "Zeig's mir" list; works in any process). */
fun tourList(): List<TourDef> =
    runCatching { LibWimg.native { WimgJni.nativeTourList() } }.getOrNull()
        ?.let { runCatching { tourJson.decodeFromString<List<TourDef>>(it) }.getOrNull() }
        .orEmpty()

/** The running tour, in the practice process only. Step logic is libwimg's (wimg_tour_step). */
object TourState {
    var tour by mutableStateOf<TourDef?>(null)
        private set

    /** 0-based; = steps when done; -1 when skipped. */
    var step by mutableIntStateOf(0)
        private set

    /** Where each target is on screen right now (missing = not on screen). */
    val bounds = mutableStateMapOf<String, Rect>()

    fun start(id: String) {
        val raw = runCatching { LibWimg.native { WimgJni.nativeTourGet(id) } }.getOrNull() ?: return
        tour = runCatching { tourJson.decodeFromString<TourDef>(raw) }.getOrNull()
        step = 0
    }

    fun send(event: String) {
        if (!Practice.active) return
        val id = tour?.id ?: return
        step = LibWimg.native { WimgJni.nativeTourStep(id, step, event) }
    }
}

/** What the real screens report ("booking sorted", "undo done"). Nothing outside practice. */
object TourEvents {
    fun emit(name: String) {
        if (Practice.active) TourState.send(name)
    }
}

/** Marks a tour target: reports where it is while on screen. Nothing outside practice. */
fun Modifier.tourTarget(id: String): Modifier =
    if (!Practice.active) this
    else composed {
        DisposableEffect(id) { onDispose { TourState.bounds.remove(id) } }
        onGloballyPositioned { TourState.bounds[id] = it.boundsInRoot() }
    }

private const val OFFERED_KEY = "wimg_tours_offered"

/**
 * Once per tour, on Übersicht: "Neu: Zeig's mir" in the bar, with "Zeig's mir"
 * and "Später". Either answer ends the offer for good; the tour stays in
 * Einstellungen › Zeig's mir. Not in practice, not over another bar row.
 * Returns true when it showed one.
 */
suspend fun offerTour(context: android.content.Context): Boolean {
    if (Practice.active || com.wimg.app.ui.components.Dock.row != null) return false
    val prefs = context.getSharedPreferences("wimg", 0)
    val offered = prefs.getStringSet(OFFERED_KEY, emptySet()).orEmpty()
    // libwimg off the main thread: a running fetch may hold its lock.
    val list = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { tourList() }
    if (com.wimg.app.ui.components.Dock.row != null) return false
    val t = list.firstOrNull { it.id !in offered } ?: return false
    fun done() = prefs.edit().putStringSet(OFFERED_KEY, offered + t.id).apply()
    com.wimg.app.ui.components.Dock.show(
        com.wimg.app.ui.components.DockRow(
            com.wimg.app.ui.components.DockKind.Prompt,
            com.wimg.app.i18n.__t("Neu: Zeig's mir"),
            com.wimg.app.i18n.__t(t.title),
            action = "Zeig's mir", onAction = { done(); PracticeActivity.start(context, t.id) },
            action2 = "Später", onAction2 = { done() },
        ),
    )
    return true
}
