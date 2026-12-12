package com.wimg.app.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.wimg.app.i18n.L
import com.wimg.app.models.CsvColumns
import com.wimg.app.ui.components.BarPanel
import com.wimg.app.ui.components.GroupLabel
import com.wimg.app.ui.components.QuietLine
import com.wimg.app.ui.components.WimgGroup
import com.wimg.app.ui.components.WimgRow
import com.wimg.app.ui.theme.Wimg
import com.wimg.app.ui.theme.WimgShape
import com.wimg.app.ui.theme.WimgType

/** What a column can be. Name is optional (payer or payee, shown before the text). */
internal enum class ColumnRole(val label: String) { Date("Datum"), Amount("Betrag"), Text("Text"), Name("Name") }

/**
 * A CSV from a bank wimg has no parser for: the user says once which column is
 * what. libwimg saves it per header line, so the next file of that bank is
 * recognised by itself (`wimg_csv_save_mapping`).
 */
internal class ColumnsState(val fileName: String, val bytes: ByteArray, val cols: CsvColumns) {
    var date by mutableIntStateOf(cols.date)
    var amount by mutableIntStateOf(cols.amount)
    var text by mutableIntStateOf(cols.text)
    var name by mutableIntStateOf(cols.name)
    var account by mutableStateOf(cols.account)

    fun get(role: ColumnRole) = when (role) {
        ColumnRole.Date -> date
        ColumnRole.Amount -> amount
        ColumnRole.Text -> text
        ColumnRole.Name -> name
    }

    fun set(role: ColumnRole, i: Int) = when (role) {
        ColumnRole.Date -> date = i
        ColumnRole.Amount -> amount = i
        ColumnRole.Text -> text = i
        ColumnRole.Name -> name = i
    }

    /** "Buchungstag · 03.12.26": the column's name and its first value. */
    fun describe(i: Int): String {
        if (i < 0) return ""
        val head = cols.columns.getOrNull(i).orEmpty().ifBlank { "#${i + 1}" }
        val sample = cols.samples.firstOrNull()?.getOrNull(i).orEmpty()
        return if (sample.isBlank()) head else "$head · $sample"
    }
}

@Composable
internal fun ColumnsContent(s: ColumnsState, onPick: (ColumnRole) -> Unit) {
    val c = Wimg.colors
    Text(
        L("wimg kennt diese Datei noch nicht. Sag einmal, welche Spalte was ist; beim nächsten Mal erkennt wimg Dateien dieser Bank selbst."),
        style = WimgType.body, color = c.text2, modifier = Modifier.padding(top = 14.dp, start = 4.dp, end = 4.dp),
    )
    GroupLabel(L("Konto"))
    BasicTextField(
        value = s.account, onValueChange = { s.account = it.take(40) }, singleLine = true,
        textStyle = WimgType.body.copy(color = c.text),
        cursorBrush = SolidColor(c.accent),
        decorationBox = { inner ->
            Box {
                if (s.account.isEmpty()) Text(L("z. B. Sparkasse"), style = WimgType.body, color = c.text2)
                inner()
            }
        },
        modifier = Modifier.fillMaxWidth().clip(WimgShape.group).background(c.card).padding(horizontal = 16.dp, vertical = 16.dp),
    )
    QuietLine(L("Die Umsätze kommen in dieses Konto. Den Namen kannst du später ändern."))
    GroupLabel(L("Spalten"))
    WimgGroup {
        ColumnRole.entries.forEachIndexed { i, role ->
            if (i > 0) Box(Modifier.fillMaxWidth().height(1.dp).background(c.line))
            val col = s.get(role)
            WimgRow(
                title = L(role.label),
                desc = if (col < 0) L("Keine") else s.describe(col),
                chevron = true,
                onClick = { onPick(role) },
            )
        }
    }
}

/** Picker for one role: every column with its first value; Name can be none. */
@Composable
internal fun ColumnPickerPanel(s: ColumnsState, role: ColumnRole, onDone: () -> Unit) {
    val c = Wimg.colors
    BarPanel {
        Text(L(role.label), style = WimgType.sheetTitle, color = c.text, modifier = Modifier.padding(bottom = 8.dp))
        Column(Modifier.heightIn(max = 380.dp).verticalScroll(rememberScrollState())) {
            if (role == ColumnRole.Name) PickRow(L("Keine"), null, s.get(role) < 0) { s.set(role, -1); onDone() }
            s.cols.columns.indices.forEach { i ->
                val head = s.cols.columns[i].ifBlank { "#${i + 1}" }
                val sample = s.cols.samples.firstOrNull()?.getOrNull(i)
                PickRow(head, sample, s.get(role) == i) { s.set(role, i); onDone() }
            }
        }
    }
}

@Composable
private fun PickRow(title: String, sample: String?, selected: Boolean, onClick: () -> Unit) {
    val c = Wimg.colors
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(onClick = onClick).padding(horizontal = 8.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, style = WimgType.rowTitle, color = c.text, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!sample.isNullOrBlank()) Text(sample, style = WimgType.desc, color = c.text2, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Spacer(Modifier.width(8.dp))
        if (selected) Icon(Icons.Outlined.Check, contentDescription = null, tint = c.accent, modifier = Modifier.size(20.dp))
    }
}
