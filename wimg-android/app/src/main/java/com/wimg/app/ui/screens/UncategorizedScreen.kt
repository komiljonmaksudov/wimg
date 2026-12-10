package com.wimg.app.ui.screens

import com.wimg.app.tour.TourEvents
import com.wimg.app.tour.tourTarget
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.navigation.NavController
import com.wimg.app.bridge.LibWimg
import com.wimg.app.i18n.L
import com.wimg.app.i18n.__t
import com.wimg.app.models.UncatGroup
import com.wimg.app.models.WimgCategory
import com.wimg.app.ui.components.BarContribution
import com.wimg.app.ui.components.Changes
import com.wimg.app.ui.components.DetailBarSpec
import com.wimg.app.ui.components.Dock
import com.wimg.app.ui.components.GroupLabel
import com.wimg.app.ui.components.QuietLine
import com.wimg.app.ui.components.RowDivider
import com.wimg.app.ui.components.ScreenCache
import com.wimg.app.ui.components.WimgGroup
import com.wimg.app.ui.components.WimgRow
import com.wimg.app.ui.components.amountText
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** The period Übersicht showed when Unkategorisiert was tapped (null: all time). */
object UncatTarget {
    var period: TxPeriod? = null
}

internal fun uncatKey(account: String?, period: TxPeriod?) = "uncat:" + (account ?: "") + ":" + (period?.key ?: "")

/** Home loads the list with its own data (IO thread), so a tap on its row shows it at once. */
internal fun prefetchUncategorized(account: String?, period: TxPeriod?) {
    com.wimg.app.ui.components.ScreenCache.put(uncatKey(account, period), LibWimg.getUncategorized(account, period?.from, period?.to))
}

/** At most this many merchants; the rest are in "Alle Umsätze ohne Kategorie". */
private const val MAX_ROWS = 100

/**
 * Übersicht › Unkategorisiert: spending without a category, by merchant,
 * largest first. One category for a merchant sorts all its bookings and is
 * learned for new ones (wimg_set_category on the group's newest booking).
 */
@Composable
fun UncategorizedScreen(navController: NavController?, account: String?) {
    val scope = rememberCoroutineScope()
    val period = remember { UncatTarget.period }
    val cacheKey = uncatKey(account, period)
    var groups by remember { mutableStateOf(ScreenCache.get<List<UncatGroup>>(cacheKey)) }
    var open by remember { mutableStateOf<UncatGroup?>(null) }
    LaunchedEffect(Unit) { TourEvents.emit("nav.uncategorized") }
    LaunchedEffect(Changes.version, account) {
        groups = withContext(Dispatchers.IO) { LibWimg.getUncategorized(account, period?.from, period?.to) }.also { ScreenCache.put(cacheKey, it) }
    }

    BarContribution(
        null,
        open?.let { g ->
            {
                CategoryPanel(0) { cat ->
                    open = null
                    if (cat == 0) return@CategoryPanel
                    scope.launch {
                        val others = withContext(Dispatchers.IO) { LibWimg.setCategory(g.id, cat) }
                        Changes.bump()
                        TourEvents.emit("uncat.sorted")
                        val label = __t(WimgCategory.fromId(cat).label)
                        Dock.undo(__t("%s sortiert").format(g.title), if (others > 0) "$label · " + __t("+%d weitere").format(others) else label) {
                            LibWimg.undo()
                            Changes.bump()
                            TourEvents.emit("undo.done")
                        }
                    }
                }
            }
        },
        { open = null },
        DetailBarSpec(onBack = { navController?.popBackStack() }, actionLabel = null, actionIcon = null, onAction = {}, backLabel = L("Übersicht")),
    )

    SettingsPage(period?.label ?: L("Übersicht"), L("Unkategorisiert")) {
        val all = groups ?: return@SettingsPage
        Spacer(Modifier.height(4.dp))
        if (all.isEmpty()) {
            QuietLine(L("Alle Ausgaben haben eine Kategorie."))
            return@SettingsPage
        }
        val total = all.sumOf { it.total }
        GroupLabel((if (all.size == 1) L("1 Händler ohne Kategorie") else L("%d Händler ohne Kategorie", all.size)) + " · " + amountText(total, showPlus = false))
        WimgGroup {
            all.take(MAX_ROWS).forEachIndexed { i, g ->
                if (i > 0) RowDivider()
                WimgRow(
                    g.title,
                    desc = if (g.count == 1) L("1 Umsatz") else L("%d Umsätze", g.count),
                    trailing = { ValueText(amountText(g.total, showPlus = false)) },
                    modifier = if (i == 0) Modifier.tourTarget("uncat.row.0") else Modifier,
                    chevron = true,
                    onClick = { open = g; TourEvents.emit("uncat.picker.open") },
                )
            }
        }
        QuietLine(L("Eine Kategorie gilt für alle Umsätze dieses Händlers, auch für neue."))
        Spacer(Modifier.height(8.dp))
        WimgGroup {
            WimgRow(L("Alle Umsätze ohne Kategorie"), chevron = true, onClick = {
                TxTarget.category = 0
                TxTarget.period = period
                navController?.navigate("transactions")
            })
        }
    }
}
