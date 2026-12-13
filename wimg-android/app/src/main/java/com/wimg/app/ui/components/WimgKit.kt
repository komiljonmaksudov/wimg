package com.wimg.app.ui.components

import com.wimg.app.tour.tourTarget
import androidx.compose.ui.draw.blur
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.runtime.key
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.layout.layout
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.animation.fadeIn
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.animation.togetherWith
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Sync
import androidx.compose.material.icons.outlined.Undo
import androidx.compose.material.icons.outlined.UnfoldMore
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.scale
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.wimg.app.i18n.L
import com.wimg.app.ui.theme.StatusBarState
import com.wimg.app.ui.theme.Wimg
import com.wimg.app.ui.theme.WimgDimens
import com.wimg.app.ui.theme.WimgMotion
import com.wimg.app.ui.theme.WimgShape
import com.wimg.app.ui.theme.WimgType
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.Locale
import kotlin.math.abs

// ---------------------------------------------------------------------------
// Amounts: 1.234,56 €, minus is U+2212, income gets an explicit +, cents smaller.
// ---------------------------------------------------------------------------

const val MINUS = "−"

/** Splits an amount in euros into ("−1.234", ",56 €"). */
fun amountParts(euros: Double, showPlus: Boolean = true): Pair<String, String> {
    val cents = Math.round(abs(euros) * 100)
    val whole = String.format(Locale.GERMANY, "%,d", cents / 100)
    val sign = when {
        cents == 0L -> ""
        euros < 0 -> MINUS
        showPlus -> "+"
        else -> ""
    }
    // No-break space before €: an amount never splits across lines in a sentence.
    return sign + whole to String.format(Locale.GERMANY, ",%02d\u00A0€", cents % 100)
}

/** Plain-text amount for places that can't style cents (titles, accessibility). */
fun amountText(euros: Double, showPlus: Boolean = true): String =
    amountParts(euros, showPlus).let { it.first + it.second }

@Composable
fun Amount(
    euros: Double,
    style: TextStyle,
    centsStyle: TextStyle,
    color: Color,
    modifier: Modifier = Modifier,
    showPlus: Boolean = true,
) {
    val (whole, cents) = amountParts(euros, showPlus)
    Text(
        buildAnnotatedString {
            append(whole)
            withStyle(SpanStyle(fontSize = centsStyle.fontSize, letterSpacing = centsStyle.letterSpacing)) { append(cents) }
        },
        style = style,
        color = color,
        maxLines = 1,
        modifier = modifier,
    )
}

/**
 * A big band number whose changed digits roll to the new value (odometer):
 * up when it grows, down when it shrinks, staggered right to left. It rolls
 * right after [rollKey] changed (a real data change, e.g. Changes.version), or
 * on every change with [rollAlways] (the Umsätze total following the scroll).
 * With animations off in Android, Compose skips the motion by itself.
 *
 * Cheap on purpose: one Text per character, moved by a graphics layer. The
 * earlier AnimatedContent per character was the most expensive thing on
 * Übersicht and Umsätze (measured), and lost the text baseline after a roll.
 */
@Composable
fun RollingAmount(
    euros: Double,
    style: TextStyle,
    centsStyle: TextStyle,
    color: Color,
    rollKey: Any?,
    modifier: Modifier = Modifier,
    showPlus: Boolean = true,
    rollAlways: Boolean = false,
) {
    val (whole, cents) = amountParts(euros, showPlus)
    val text = whole + cents
    // Armed for a short while after a data change; the new value arrives a
    // moment later, once the screen has reloaded.
    var armedUntil by remember { mutableStateOf(0L) }
    var firstKey by remember { mutableStateOf(true) }
    LaunchedEffect(rollKey) {
        if (firstKey) firstKey = false else armedUntil = System.currentTimeMillis() + 1_500
    }
    var shown by remember { mutableStateOf(euros) }
    var shownLen by remember { mutableStateOf(text.length) }
    var dir by remember { mutableStateOf(0) }
    var roll by remember { mutableStateOf(false) }
    var lastChange by remember { mutableStateOf(0L) }
    if (euros != shown) {
        // A new length (−754,21 → −1.754,21) moves the sign and the dots to
        // other slots: rolling those showed "−1−754" and stray dots. Values that
        // come faster than a roll lasts (scrolling) cut rolls off halfway and
        // looked restless. In both cases the new amount just appears.
        val now = System.currentTimeMillis()
        val tooFast = now - lastChange < 320
        roll = (rollAlways || now < armedUntil) && text.length == shownLen && !tooFast
        dir = if (euros > shown) 1 else -1
        shown = euros
        shownLen = text.length
        lastChange = now
    }
    val centsOnly = style.copy(fontSize = centsStyle.fontSize, letterSpacing = centsStyle.letterSpacing)
    val density = androidx.compose.ui.platform.LocalDensity.current
    // Each character is its own Text, so the style's (negative) letter spacing
    // between characters is applied here by hand: same look as Amount.
    val trackWhole = with(density) { style.letterSpacing.toPx() }
    val trackCents = with(density) { centsStyle.letterSpacing.toPx() }
    // Baselines from the font, so every character sits on the same line.
    val measurer = androidx.compose.ui.text.rememberTextMeasurer()
    val baseWhole = remember(style, density) { measurer.measure("0", style, maxLines = 1).firstBaseline.toInt() }
    val baseCents = remember(centsOnly, density) { measurer.measure("0", centsOnly, maxLines = 1).firstBaseline.toInt() }
    Row(
        modifier
            .clearAndSetSemantics { contentDescription = text }
            // Never squeeze single characters: measure at natural width and,
            // if that is too wide, shrink the whole number to fit.
            .layout { m, cs ->
                val p = m.measure(cs.copy(minWidth = 0, maxWidth = androidx.compose.ui.unit.Constraints.Infinity))
                val s = if (cs.hasBoundedWidth && p.width > cs.maxWidth) cs.maxWidth.toFloat() / p.width else 1f
                layout((p.width * s).toInt(), (p.height * s).toInt()) {
                    p.placeWithLayer(0, 0) {
                        scaleX = s; scaleY = s
                        transformOrigin = androidx.compose.ui.graphics.TransformOrigin(0f, 0f)
                    }
                }
            },
    ) {
        // Positions are counted from the right, so cents stay put when the
        // whole part gains or loses a digit.
        val n = text.length
        for (i in 0 until n) {
            val fromRight = n - 1 - i
            val isCents = i >= whole.length
            key(fromRight) {
                RollChar(
                    ch = text[i], style = if (isCents) centsOnly else style, color = color,
                    track = if (fromRight == 0) 0f else if (isCents) trackCents else trackWhole,
                    baseline = if (isCents) baseCents else baseWhole,
                    roll = roll, dir = dir, delayMs = fromRight * 18,
                )
            }
        }
    }
}

@Composable
private fun RowScope.RollChar(ch: Char, style: TextStyle, color: Color, track: Float, baseline: Int, roll: Boolean, dir: Int, delayMs: Int) {
    var cur by remember { mutableStateOf(ch) }
    var old by remember { mutableStateOf<Char?>(null) }
    var d by remember { mutableStateOf(1) }
    val p = remember { androidx.compose.animation.core.Animatable(1f) }
    if (ch != cur) {
        // Only a digit rolls into a digit; a sign, dot or comma just changes.
        old = if (roll && dir != 0 && cur.isDigit() && ch.isDigit()) cur else null
        d = dir
        cur = ch
    }
    LaunchedEffect(cur) {
        if (old == null) { p.snapTo(1f); return@LaunchedEffect }
        p.snapTo(0f)
        // A digit moving on screen: ease-in-out, so the roll reads as a roll;
        // the old digit fades faster than the new one arrives.
        p.animateTo(1f, tween(260, delayMs, WimgMotion.EaseInOut))
        old = null
    }
    Box(
        Modifier
            .alignByBaseline()
            .layout { m, cs ->
                val pl = m.measure(cs.copy(minWidth = 0, maxWidth = androidx.compose.ui.unit.Constraints.Infinity))
                layout((pl.width + track).toInt().coerceAtLeast(0), pl.height, mapOf(androidx.compose.ui.layout.FirstBaseline to baseline)) { pl.place(0, 0) }
            }
            .clipToBounds(),
    ) {
        old?.let { o ->
            Text(o.toString(), style = style, color = color, maxLines = 1, modifier = Modifier.graphicsLayer {
                val v = p.value
                translationY = -d * size.height * v
                alpha = (1f - v * 2f).coerceAtLeast(0f)
            })
        }
        Text(cur.toString(), style = style, color = color, maxLines = 1, modifier = Modifier.graphicsLayer {
            if (old != null) {
                val v = p.value
                translationY = d * size.height * (1f - v)
                alpha = ((v - 0.25f) / 0.75f).coerceIn(0f, 1f)
            }
        })
    }
}

// ---------------------------------------------------------------------------
// Press feedback: scale 0.97 on press-down, 120 ms EaseOut.
// ---------------------------------------------------------------------------

@Composable
fun Modifier.pressable(enabled: Boolean = true, role: Role = Role.Button, label: String? = null, onClick: () -> Unit): Modifier {
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    val s = animateFloatAsState(if (pressed) WimgMotion.PRESS_SCALE else 1f, WimgMotion.press(), label = "press")
    // Must come before clip/background at the call site so the whole control
    // (fill included) scales. Placed after them, only the content shrank and the
    // fill showed as a dark rim around a light patch ("black corners").
    return this
        .graphicsLayer { scaleX = s.value; scaleY = s.value }
        .clickable(interactionSource = source, indication = null, enabled = enabled, role = role, onClickLabel = label, onClick = onClick)
}

// ---------------------------------------------------------------------------
// Band + sheet: the one number that matters on dark, the list on light.
// ---------------------------------------------------------------------------

/**
 * A screen in the redesign: dark band at the top (under the status bar), light
 * sheet with 20 dp top corners below it. Marks the status bar as "over band" so
 * its icons turn light while this screen is shown.
 */
/**
 * Evening light over the band (0..1): set by the squirrel's "Tag ohne Ausgaben"
 * moment on Übersicht and reset when it leaves. A blue-night tint over the band's
 * background only; text and sheet keep their colours.
 */
/**
 * Test tools (Settings › "Leiste testen", forced squirrel moments, forced
 * Rückblick opener): debug builds and wimg Test (com.wimg.app.tester), never the
 * real app from Play.
 */
fun devTools(context: android.content.Context): Boolean =
    (context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0 ||
        context.packageName.endsWith(".tester")

object BandDusk {
    var amount by androidx.compose.runtime.mutableFloatStateOf(0f)
}

private val DuskTint = Color(0xFF0E1A33)

@Composable
fun BandScreen(
    band: @Composable ColumnScope.() -> Unit,
    modifier: Modifier = Modifier,
    sheet: @Composable ColumnScope.() -> Unit,
) {
    DisposableEffect(Unit) {
        StatusBarState.enter()
        onDispose { StatusBarState.leave() }
    }
    val c = Wimg.colors
    Column(
        modifier.fillMaxSize().background(c.band)
            .drawBehind { BandDusk.amount.takeIf { it > 0f }?.let { drawRect(DuskTint.copy(alpha = 0.6f * it)) } },
    ) {
        Column(
            Modifier.fillMaxWidth().statusBarsPadding().padding(start = 20.dp, end = 20.dp, top = 16.dp, bottom = 22.dp),
            content = band,
        )
        Column(
            Modifier.fillMaxSize().clip(WimgShape.sheetTop).background(c.sheet),
            content = sheet,
        )
    }
}

/** "Over" line (13, bandSub) + title, for list screens. */
/** Band for multi-step flows: "Flow · Schritt n von m", a segmented progress line, the step title. */
@Composable
fun StepBand(over: String, step: Int, of: Int, title: String) {
    val c = Wimg.colors
    Text(L("%s · Schritt %d von %d", over, step, of), style = WimgType.bandOver, color = c.bandSub)
    Row(Modifier.fillMaxWidth().padding(top = 10.dp, bottom = 14.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        for (i in 1..of) Box(Modifier.weight(1f).height(4.dp).clip(CircleShape).background(if (i <= step) Color.White else Color.White.copy(alpha = 0.18f)))
    }
    Text(title, style = WimgType.title.copy(fontSize = WimgType.title.fontSize * 1.15f), color = Color.White)
}

@Composable
fun BandTitle(over: String?, title: String) {
    val c = Wimg.colors
    if (over != null) Text(over, style = WimgType.bandOver, color = c.bandSub)
    Text(title, style = WimgType.title, color = Color.White)
}

// ---------------------------------------------------------------------------
// Groups and rows: lists, not cards.
// ---------------------------------------------------------------------------

@Composable
fun GroupLabel(text: String, modifier: Modifier = Modifier) {
    Text(text, style = WimgType.label, color = Wimg.colors.text2, modifier = modifier.padding(start = 4.dp, top = 18.dp, bottom = 8.dp))
}

@Composable
fun WimgGroup(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val c = Wimg.colors
    Column(
        modifier
            .fillMaxWidth()
            .clip(WimgShape.group)
            .background(c.card)
            .border(1.dp, c.line, WimgShape.group),
        content = content,
    )
}

@Composable
fun RowDivider() {
    HorizontalDivider(Modifier.padding(start = WimgDimens.rowInsetDivider), thickness = 1.dp, color = Wimg.colors.line)
}

/** Square-ish icon tile in rows: 36 dp, 12 dp corners, category colour at 10–13 %. */
@Composable
fun IconTile(icon: ImageVector, tint: Color, modifier: Modifier = Modifier) {
    val bg = tint.copy(alpha = if (Wimg.colors.isDark) 0.13f else 0.10f)
    Box(modifier.size(36.dp).clip(WimgShape.iconTile).background(bg), contentAlignment = Alignment.Center) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(19.dp))
    }
}

@Composable
fun WimgRow(
    title: String,
    modifier: Modifier = Modifier,
    desc: String? = null,
    leading: (@Composable () -> Unit)? = null,
    trailing: (@Composable RowScope.() -> Unit)? = null,
    chevron: Boolean = false,
    onClick: (() -> Unit)? = null,
) {
    val c = Wimg.colors
    Row(
        modifier
            .fillMaxWidth()
            .heightIn(min = if (desc != null) 60.dp else WimgDimens.rowMinHeight)
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (leading != null) {
            leading()
            Spacer(Modifier.width(12.dp))
        }
        Column(Modifier.weight(1f)) {
            Text(title, style = WimgType.rowTitle, color = c.text, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (desc != null) Text(desc, style = WimgType.desc, color = c.text2, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        if (trailing != null) {
            Spacer(Modifier.width(12.dp))
            trailing()
        }
        if (chevron) {
            Spacer(Modifier.width(6.dp))
            Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, contentDescription = null, tint = c.text3, modifier = Modifier.size(20.dp))
        }
    }
}

// ---------------------------------------------------------------------------
// Toggle: soft rectangle, accent when on.
// ---------------------------------------------------------------------------

@Composable
fun WimgToggle(checked: Boolean, onCheckedChange: (Boolean) -> Unit, modifier: Modifier = Modifier, label: String? = null) {
    val c = Wimg.colors
    val x by animateFloatAsState(if (checked) 1f else 0f, tween(180, easing = WimgMotion.EaseInOut), label = "toggle")
    val track = if (checked) c.accent else c.trackOff
    Box(
        modifier
            .size(WimgDimens.toggleWidth, WimgDimens.toggleHeight)
            .clip(WimgShape.toggleTrack)
            .background(track)
            .clickable(role = Role.Switch, onClickLabel = label) { onCheckedChange(!checked) }
            .padding(3.dp),
    ) {
        Box(
            Modifier
                .padding(start = (22 * x).dp)
                .size(WimgDimens.toggleKnob)
                .shadow(1.dp, WimgShape.toggleKnob)
                .clip(WimgShape.toggleKnob)
                .background(Color.White),
        )
    }
}

// ---------------------------------------------------------------------------
// Quiet line: icon + one sentence in text2 instead of a dialog.
// ---------------------------------------------------------------------------

@Composable
fun QuietLine(text: String, modifier: Modifier = Modifier, icon: ImageVector = Icons.Outlined.Info, color: Color = Wimg.colors.text2) {
    Row(modifier.fillMaxWidth().padding(horizontal = 6.dp, vertical = 10.dp)) {
        Icon(icon, contentDescription = null, tint = color, modifier = Modifier.size(17.dp).padding(top = 1.dp))
        Spacer(Modifier.width(8.dp))
        Text(text, style = WimgType.desc.copy(lineHeight = WimgType.desc.lineHeight), color = color)
    }
}

// ---------------------------------------------------------------------------
// Dock: status rows that sit on top of the floating bar. One at a time; newest wins.
// ---------------------------------------------------------------------------

enum class DockKind { Sync, Error, Undo, Prompt, Info }

data class DockRow(
    val kind: DockKind,
    val title: String,
    val sub: String? = null,
    val action: String? = null,
    val onAction: (() -> Unit)? = null,
    /** 0..1 for a running fetch/transfer; null when the seam isn't a progress bar. */
    val progress: Float? = null,
    /** Auto-dismiss after this many ms (undo uses the 6 s countdown seam). */
    val timeoutMs: Int? = null,
    val id: Long = System.nanoTime(),
    /** A second, quieter answer left of [action] ("Nein" before "Ja"). */
    val action2: String? = null,
    val onAction2: (() -> Unit)? = null,
    /** Replaces the kind's icon in the circle. */
    val icon: androidx.compose.ui.graphics.vector.ImageVector? = null,
)

/**
 * An error goes to the floating bar, once each time it appears, never as a
 * box under the fields: the bar is where the page's actions and answers are.
 */
@Composable
fun DockError(error: String?, title: String? = null) {
    LaunchedEffect(error) { if (error != null) { if (title != null) Dock.error(title, error) else Dock.error(error) } }
}

object Dock {
    var row by mutableStateOf<DockRow?>(null)
        private set

    fun show(r: DockRow) { row = r }
    fun dismiss(id: Long? = null) { if (id == null || row?.id == id) row = null }

    fun undo(title: String, sub: String? = null, onUndo: () -> Unit) =
        // In a tour the undo waits for the step that asks for it.
        show(DockRow(DockKind.Undo, title, sub, action = "Rückgängig", onAction = onUndo, timeoutMs = if (com.wimg.app.tour.Practice.active) 600_000 else WimgMotion.UNDO_COUNTDOWN_MS))

    fun info(title: String, sub: String? = null) =
        show(DockRow(DockKind.Info, title, sub, timeoutMs = 4_000))

    fun error(title: String, sub: String? = null, action: String? = null, onAction: (() -> Unit)? = null) =
        show(DockRow(DockKind.Error, title, sub, action, onAction, timeoutMs = 8_000))
}

@Composable
private fun DockedRowContent(r: DockRow) {
    val c = Wimg.colors
    val (circleBg, circleFg, icon) = when (r.kind) {
        DockKind.Sync -> Triple(c.syncBg, c.sync, Icons.Outlined.Sync)
        DockKind.Error -> Triple(c.dangerBg, c.danger, Icons.Outlined.ErrorOutline)
        DockKind.Undo -> Triple(c.neutralTint, c.text, Icons.Outlined.Undo)
        DockKind.Prompt -> Triple(c.accentSoft, c.accent, Icons.Outlined.Info)
        DockKind.Info -> Triple(c.neutralTint, c.pos, Icons.Outlined.Check)
    }
    // Countdown or progress along the seam.
    val seam = remember(r.id) { Animatable(if (r.kind == DockKind.Undo) 1f else 0f) }
    LaunchedEffect(r.id) {
        if (r.timeoutMs != null) {
            // The seam is only the picture of the countdown; the timeout runs on
            // the clock. With "remove animations" on, animations finish at once,
            // and an undo row tied to one would vanish before anyone could tap it.
            if (r.kind == DockKind.Undo) launch { seam.animateTo(0f, tween(r.timeoutMs, easing = LinearEasing)) }
            delay(r.timeoutMs.toLong())
            Dock.dismiss(r.id)
        }
    }
    LaunchedEffect(r.progress) { r.progress?.let { seam.animateTo(it, tween(400, easing = LinearEasing)) } }
    val seamColor = when (r.kind) {
        DockKind.Sync -> c.sync
        DockKind.Error -> c.danger
        DockKind.Undo -> c.ink
        else -> Color.Transparent
    }
    val seamFraction = when {
        r.kind == DockKind.Error -> 1f
        r.kind == DockKind.Undo || r.progress != null -> seam.value
        else -> 0f
    }

    Column {
        Box(Modifier.fillMaxWidth().padding(top = 6.dp), contentAlignment = Alignment.Center) {
            Box(Modifier.size(32.dp, 4.dp).clip(CircleShape).background(c.line))
        }
        // Two answers ("Gerade keins", "Anderes Einkommen") don't fit beside a
        // question: they go on their own line under it, right-aligned.
        val twoAnswers = r.action2 != null && r.onAction2 != null
        val answers: @Composable () -> Unit = {
            if (r.action2 != null && r.onAction2 != null) {
                Spacer(Modifier.width(4.dp))
                Box(
                    Modifier.height(40.dp).pressable { r.onAction2.invoke(); Dock.dismiss(r.id) }.clip(WimgShape.dockAction).padding(horizontal = 10.dp),
                    contentAlignment = Alignment.Center,
                ) { Text(L(r.action2), style = WimgType.chip, color = c.text2, maxLines = 1, softWrap = false) }
            }
            if (r.action != null && r.onAction != null) {
                Spacer(Modifier.width(if (r.action2 != null) 0.dp else 8.dp))
                // A quiet text action in the row's own colour: the bar below already
                // holds the filled buttons, a second filled style would compete.
                Box(
                    Modifier
                        .then(if (r.kind == DockKind.Undo) Modifier.tourTarget("dock.undo") else Modifier)
                        .height(40.dp)
                        .pressable { r.onAction.invoke(); Dock.dismiss(r.id) }
                        .clip(WimgShape.dockAction)
                        .padding(horizontal = 10.dp),
                    contentAlignment = Alignment.Center,
                ) { Text(L(r.action), style = WimgType.chip, color = if (r.kind == DockKind.Error) c.danger else c.accent, maxLines = 1, softWrap = false) }
            }
        }
        Row(
            Modifier.fillMaxWidth().padding(start = 12.dp, end = 10.dp, top = 6.dp, bottom = if (twoAnswers) 0.dp else 10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(Modifier.size(36.dp).clip(CircleShape).background(circleBg), contentAlignment = Alignment.Center) {
                Icon(r.icon ?: icon, contentDescription = null, tint = circleFg, modifier = Modifier.size(19.dp))
            }
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                // A question must be readable in full ("Gehalt ist da: Rückblick fertig").
                Text(r.title, style = WimgType.chip, color = c.text, maxLines = if (r.kind == DockKind.Prompt) 2 else 1, overflow = TextOverflow.Ellipsis)
                // Errors say what to do: up to 3 lines instead of one cut-off line.
                if (r.sub != null) Text(r.sub, style = WimgType.caption, color = c.text2, maxLines = if (r.kind == DockKind.Error || twoAnswers) 3 else 1, overflow = TextOverflow.Ellipsis)
            }
            if (!twoAnswers) answers()
        }
        if (twoAnswers) Row(
            Modifier.fillMaxWidth().padding(end = 10.dp, bottom = 6.dp),
            horizontalArrangement = Arrangement.End,
            verticalAlignment = Alignment.CenterVertically,
        ) { answers() }
        Box(Modifier.fillMaxWidth().height(WimgDimens.dockSeam).background(c.line)) {
            Box(Modifier.fillMaxHeight().fillMaxWidth(seamFraction).background(seamColor))
        }
    }
}

// ---------------------------------------------------------------------------
// Floating bar: where you are on the left, what you can do on the right.
// ---------------------------------------------------------------------------

data class Place(val route: String, val label: String, val icon: ImageVector, val gapBefore: Boolean = false)

@Composable
fun BarChip(
    label: String,
    modifier: Modifier = Modifier,
    icon: ImageVector? = null,
    unfold: Boolean = false,
    active: Boolean = false,
    contentDescription: String? = null,
    ring: Float? = null,
    onClick: () -> Unit,
) {
    val c = Wimg.colors
    if (ring != null) {
        Box(
            modifier
                .size(WimgDimens.touchTarget)
                .pressable(label = contentDescription, onClick = onClick)
                .clip(WimgShape.button)
                .background(if (active) c.ink else c.neutralTint)
                .then(if (contentDescription != null) Modifier.semantics { this.contentDescription = contentDescription } else Modifier),
            contentAlignment = Alignment.Center,
        ) {
            PeriodRing(ring, label, if (active) c.inkText else c.text, if (active) c.inkText.copy(alpha = 0.25f) else c.line)
        }
        return
    }
    Row(
        modifier
            .height(WimgDimens.touchTarget)
            .pressable(label = contentDescription, onClick = onClick)
            .clip(WimgShape.button)
            .background(if (active) c.ink else c.neutralTint)
            .then(if (contentDescription != null) Modifier.semantics { this.contentDescription = contentDescription } else Modifier)
            .padding(horizontal = if (label.isEmpty()) 16.dp else 13.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        val fg = if (active) c.inkText else c.text
        val density = androidx.compose.ui.platform.LocalDensity.current
        // A new place or period: icon + label crossfade while the chip (and so the
        // bar) moves to its new width, as one motion. Duration follows how far the
        // width moves (Δ/500 s, 150-270 ms), ease-out; interruptible.
        androidx.compose.animation.AnimatedContent(
            targetState = label to icon,
            transitionSpec = {
                // Switching places happens dozens of times a day: a plain, quick
                // crossfade, no rise and no blur.
                fadeIn(tween(140, easing = WimgMotion.EaseOut))
                    .togetherWith(fadeOut(tween(100, easing = WimgMotion.EaseOut)))
                    .using(androidx.compose.animation.SizeTransform(clip = false) { from, to ->
                        val dp = with(density) { kotlin.math.abs(to.width - from.width).toDp().value }
                        tween((dp * 2f).toInt().coerceIn(150, 270), easing = WimgMotion.EaseOut)
                    })
            },
            contentAlignment = Alignment.CenterStart,
            modifier = Modifier.weight(1f, fill = false),
            label = "chipLabel",
        ) { (l, i) ->
            // A label that doesn't fit is left out, never cut to "…": with an icon
            // the chip shows just the icon (dark while active says enough). The
            // English place names are longer and squeezed the period to "…".
            androidx.compose.foundation.layout.BoxWithConstraints {
                val measurer = androidx.compose.ui.text.rememberTextMeasurer()
                val textW = if (l.isEmpty()) 0.dp else with(density) { measurer.measure(l, WimgType.chip, maxLines = 1, softWrap = false).size.width.toDp() }
                val fits = i == null || textW + 18.dp + 7.dp <= maxWidth
                val shown = if (fits) l else ""
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(7.dp),
                ) {
                    if (i != null) Icon(i, contentDescription = null, tint = fg, modifier = Modifier.size(if (shown.isEmpty()) 20.dp else 18.dp))
                    if (shown.isNotEmpty()) Text(shown, style = WimgType.chip, color = fg, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                }
            }
        }
        if (unfold) Icon(Icons.Outlined.UnfoldMore, contentDescription = null, tint = if (active) c.inkText else c.text2, modifier = Modifier.size(15.dp))
    }
}

@Composable
fun BarIcon(icon: ImageVector, label: String, modifier: Modifier = Modifier, accent: Boolean = false, onClick: () -> Unit) {
    val c = Wimg.colors
    Box(
        modifier
            .size(WimgDimens.touchTarget)
            .pressable(label = label, onClick = onClick)
            .clip(WimgShape.button)
            .background(if (accent) c.accent else Color.Transparent),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, contentDescription = label, tint = if (accent) c.onAccent else c.text, modifier = Modifier.size(21.dp))
    }
}

/**
 * The floating bar with its docked row. Content-width, 20 dp above the bottom
 * edge; a docked row sits on top of it on the same surface, and the bar widens
 * to 358 dp while one is shown.
 */
@Composable
fun FloatingBar(
    modifier: Modifier = Modifier,
    /** Separator between "where" and "what"; off when there is nothing on the right. */
    divider: Boolean = true,
    /** Full width (358 dp), for detail bars whose main action fills the space. */
    fill: Boolean = false,
    /** Fill (with [fill]) the whole screen width less the gutters, not 358 dp: the search bar. */
    full: Boolean = false,
    /** Identity of what the bar shows (place bar, back bar, action bar): a new key crossfades. */
    contentKey: Any = Unit,
    left: @Composable RowScope.() -> Unit,
    right: @Composable RowScope.() -> Unit,
) {
    val c = Wimg.colors
    val docked = Dock.row
    val wide = docked != null || fill
    val density = androidx.compose.ui.platform.LocalDensity.current
    val maxW = (androidx.compose.ui.platform.LocalConfiguration.current.screenWidthDp - 32).dp
    val dockW = minOf(WimgDimens.barDockedWidth, maxW)
    val wideW = if (full && fill) maxW else dockW

    // One model for every change: only the bar's surface changes width. Content
    // is laid out at its final size straight away, centred, and crossfades over
    // the old content; while the surface is still narrower its edges are clipped,
    // nothing is ever squeezed (no "N…" while shrinking).
    var natural by remember { mutableStateOf<Dp?>(null) }
    val target = if (wide) wideW else natural?.coerceAtMost(maxW)
    val width = remember { androidx.compose.animation.core.Animatable(0f) }
    var placed by remember { mutableStateOf(false) }
    var lastKey by remember { mutableStateOf(contentKey) }
    var lastWide by remember { mutableStateOf(wide) }
    var glideUntil by remember { mutableStateOf(0L) }
    LaunchedEffect(target, contentKey, wide) {
        val t = target ?: return@LaunchedEffect
        val structural = contentKey != lastKey || wide != lastWide
        lastKey = contentKey; lastWide = wide
        val now = System.nanoTime()
        if (structural) glideUntil = now + 320_000_000L
        when {
            !placed -> { width.snapTo(t.value); placed = true }
            // A new kind of content, docking, or a re-measure during that glide:
            // glide (Δ/500 s, 150-270 ms, ease-out; continues from where it is).
            structural || now < glideUntil -> {
                val d = kotlin.math.abs(t.value - width.value)
                width.animateTo(t.value, tween((d * 2f).toInt().coerceIn(150, 270), easing = WimgMotion.EaseOut))
            }
            // Same content changing its own size (a chip label animating): follow it.
            else -> width.snapTo(t.value)
        }
    }

    if (placed) androidx.compose.runtime.SideEffect { BarMetrics.width = width.value.dp }
    Column(
        modifier
            .then(if (placed) Modifier.width(width.value.dp) else Modifier.wrapContentWidth())
            .shadow(14.dp, WimgShape.bar, ambientColor = Color.Black.copy(alpha = 0.18f), spotColor = Color.Black.copy(alpha = 0.18f))
            .clip(WimgShape.bar)
            .background(c.card)
            .border(1.dp, c.line, WimgShape.bar),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        // Keep the last row while it animates out.
        var last by remember { mutableStateOf(docked) }
        if (docked != null) last = docked
        AnimatedVisibility(
            visible = docked != null,
            // Height grows from the bar upwards (EaseOut), the content fades in and
            // rises 6 dp a beat later; undocking is quicker and all at once.
            enter = expandVertically(WimgMotion.dock(80f), expandFrom = Alignment.Bottom) +
                fadeIn(tween(WimgMotion.DOCK_CONTENT_MS, WimgMotion.DOCK_CONTENT_DELAY_MS, WimgMotion.EaseOut)) +
                slideInVertically(tween(WimgMotion.DOCK_CONTENT_MS, WimgMotion.DOCK_CONTENT_DELAY_MS, WimgMotion.EaseOut)) { with(density) { WimgMotion.DOCK_CONTENT_RISE.roundToPx() } },
            exit = shrinkVertically(WimgMotion.undock(), shrinkTowards = Alignment.Bottom) + fadeOut(tween(120, easing = WimgMotion.EaseOut)),
            // Always docked width, centred: while the surface narrows on undock the
            // row is clipped at both edges instead of widening the bar.
            modifier = Modifier.wrapContentWidth(Alignment.CenterHorizontally, unbounded = true).width(dockW),
        ) {
            // One row replacing another ("Anmelden" → "Umsätze laden" → result)
            // crossfades and resizes instead of cutting.
            androidx.compose.animation.AnimatedContent(
                targetState = last,
                contentKey = { it?.kind to it?.title },
                transitionSpec = {
                    (fadeIn(tween(WimgMotion.DOCK_CONTENT_MS, WimgMotion.DOCK_CONTENT_DELAY_MS, WimgMotion.EaseOut)) +
                        slideInVertically(tween(WimgMotion.DOCK_CONTENT_MS, WimgMotion.DOCK_CONTENT_DELAY_MS, WimgMotion.EaseOut)) { with(density) { WimgMotion.DOCK_CONTENT_RISE.roundToPx() } })
                        .togetherWith(fadeOut(tween(120, easing = WimgMotion.EaseOut)))
                        .using(androidx.compose.animation.SizeTransform(clip = false) { _, _ -> WimgMotion.dock(40f) })
                },
                label = "dockRow",
            ) { r -> if (r != null) DockedRowContent(r) }
        }
        // Hand-made crossfade: the new content shows at once underneath, the old
        // content fades out over it (no empty or half see-through bar between).
        // Keys are state (they change only when the kind of bar changes); the
        // content per key is a plain map, refreshed every composition without
        // triggering another one.
        val contents = remember { HashMap<Any, BarContent>() }
        contents[contentKey] = BarContent(contentKey, divider, left, right)
        val keys = remember { mutableStateListOf(contentKey) }
        if (keys.last() != contentKey) {
            keys.remove(contentKey)
            keys.add(contentKey)
            while (keys.size > 2) contents.remove(keys.removeAt(0))
        }
        Box(contentAlignment = Alignment.Center, modifier = Modifier.wrapContentWidth(Alignment.CenterHorizontally, unbounded = true)) {
            // The new content is there at full strength at once, underneath; only
            // the old content fades out on top of it. Fading both (new in, old
            // out) left the bar half see-through for a few frames: everything,
            // the blue + most visibly, went pale after a back.
            keys.toList().asReversed().forEach { k ->
                val layer = contents[k] ?: return@forEach
                androidx.compose.runtime.key(k) {
                    val isTop = k == keys.last()
                    val alpha = remember { androidx.compose.animation.core.Animatable(1f) }
                    LaunchedEffect(isTop) {
                        if (isTop) alpha.snapTo(1f)
                        else { alpha.animateTo(0f, tween(90, easing = WimgMotion.EaseOut)); keys.remove(k); contents.remove(k) }
                    }
                    Row(
                        Modifier
                            .graphicsLayer { this.alpha = alpha.value }
                            .then(if (isTop) Modifier.onSizeChanged { if (!wide) natural = with(density) { it.width.toDp() } } else Modifier)
                            .then(if (wide) Modifier.width(wideW) else Modifier.widthIn(max = maxW))
                            .height(WimgDimens.barHeight)
                            .padding(WimgDimens.barPadding),
                        verticalAlignment = Alignment.CenterVertically,
                        // Wide (docked) place bar: "where" left, "what" right, pushed apart;
                        // the chips keep the room they need.
                        horizontalArrangement = if (wide && !fill) Arrangement.SpaceBetween else Arrangement.spacedBy(WimgDimens.barGap),
                    ) {
                        if (wide && !fill) {
                            Row(Modifier.weight(1f, fill = false), horizontalArrangement = Arrangement.spacedBy(WimgDimens.barGap), verticalAlignment = Alignment.CenterVertically) {
                                layer.left(this)
                            }
                            // The divider belongs to "what" (board 13): it stays beside the
                            // icons while the extra width opens up after "where".
                            Row(horizontalArrangement = Arrangement.spacedBy(WimgDimens.barGap), verticalAlignment = Alignment.CenterVertically) {
                                if (layer.divider) Box(Modifier.padding(horizontal = 4.dp).size(1.dp, 24.dp).background(c.line))
                                layer.right(this)
                            }
                        } else {
                            layer.left(this)
                            if (layer.divider) Box(Modifier.padding(horizontal = 4.dp).size(1.dp, 24.dp).background(c.line))
                            layer.right(this)
                        }
                    }
                }
            }
        }
    }
}

private class BarContent(val key: Any, val divider: Boolean, val left: @Composable RowScope.() -> Unit, val right: @Composable RowScope.() -> Unit)

/** The place switcher that opens from the bar's place chip. */
@Composable
fun PlaceMenu(places: List<Place>, current: String?, onPick: (Place) -> Unit, modifier: Modifier = Modifier) {
    val c = Wimg.colors
    Column(
        modifier
            .width(barMenuWidth())
            .shadow(18.dp, WimgShape.bar, ambientColor = Color.Black.copy(alpha = 0.2f), spotColor = Color.Black.copy(alpha = 0.2f))
            .clip(WimgShape.bar)
            .background(c.card)
            .border(1.dp, c.line, WimgShape.bar)
            .padding(8.dp),
    ) {
        places.forEach { p ->
            if (p.gapBefore) {
                Box(Modifier.padding(horizontal = 12.dp, vertical = 6.dp).fillMaxWidth().height(1.dp).background(c.line))
            }
            val selected = p.route == current
            Row(
                Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(12.dp))
                    .background(if (selected) c.neutralTint else Color.Transparent)
                    .clickable { onPick(p) }
                    .padding(horizontal = 12.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(p.icon, contentDescription = null, tint = c.text, modifier = Modifier.size(20.dp))
                Spacer(Modifier.width(12.dp))
                Text(L(p.label), style = WimgType.button.copy(fontWeight = if (selected) WimgType.button.fontWeight else androidx.compose.ui.text.font.FontWeight.SemiBold), color = c.text, modifier = Modifier.weight(1f))
                if (selected) Icon(Icons.Outlined.Check, contentDescription = null, tint = c.accent, modifier = Modifier.size(18.dp))
            }
        }
    }
}

/** The floating bar's current width, so menus above it can match it. */
object BarMetrics {
    var width by mutableStateOf(300.dp)
}

/** Menus above the bar are as wide as the bar (within reason). */
@Composable
fun barMenuWidth(): Dp = BarMetrics.width.coerceIn(260.dp, 420.dp)

/**
 * A short list of actions that opens from the bar (⋯, +): same width as the
 * bar under it and the same look as the place menu, so it reads as part of
 * the bar rather than a sheet. Pickers and filters use [BarPanel] instead.
 */
@Composable
fun BarMenu(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val c = Wimg.colors
    Column(
        modifier
            .width(barMenuWidth())
            .shadow(18.dp, WimgShape.bar, ambientColor = Color.Black.copy(alpha = 0.2f), spotColor = Color.Black.copy(alpha = 0.2f))
            .clip(WimgShape.bar)
            .background(c.card)
            .border(1.dp, c.line, WimgShape.bar)
            .padding(8.dp),
        content = content,
    )
}

/** One action in a [BarMenu]: icon, label, optional second line. */
@Composable
fun MenuRow(icon: ImageVector, label: String, desc: String? = null, danger: Boolean = false, onClick: () -> Unit) {
    val c = Wimg.colors
    val tint = if (danger) c.danger else c.text
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(onClick = onClick).padding(horizontal = 12.dp, vertical = if (desc != null) 10.dp else 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(label, style = WimgType.button.copy(fontWeight = androidx.compose.ui.text.font.FontWeight.SemiBold), color = tint, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (desc != null) Text(desc, style = WimgType.desc, color = c.text2, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

// Re-exported so screens don't need the icon imports for the common bar actions.
object BarIcons {
    val Search = Icons.Outlined.Search
    val Add = Icons.Outlined.Add
}

/** Space a list leaves at its end so the last row clears the floating bar. */
val BarClearance: Dp = WimgDimens.listBottomClearance

/** A page to open from places that have no NavController (e.g. a Dock action). */
object NavRequest {
    var route by mutableStateOf<String?>(null)
    /** Open [route] on top of the current page, so back returns there (a jump
     *  from content, e.g. a bank's "Umsätze"). Otherwise it replaces the
     *  history like a place switch (notifications, widgets). */
    var onTop = false
}

/** Space to leave under content: the bar, plus the docked row while one is shown. */
@Composable
fun barClearance(): Dp = BarClearance + if (Dock.row != null) 84.dp else 0.dp

// ---------------------------------------------------------------------------
// Per-screen bar contributions: a period/filter chip next to the place chip, and
// a panel that opens above the bar (month picker, filters). Set from a screen
// with BarContribution(...); cleared when the screen leaves.
// ---------------------------------------------------------------------------

data class BarChipSpec(
    val label: String,
    val active: Boolean,
    val onClick: () -> Unit,
    val icon: ImageVector? = null,
    /** Spoken label for an icon-only chip. */
    val contentDescription: String? = null,
    /** Draw a ring instead of text: share of the period still left, [label] inside. */
    val ring: Float? = null,
    /** "Zeig's mir": the tour target id of this chip. */
    val tourId: String? = null,
)

/** Period ring (design board "Zeitraum-Knopf", option A): what's left of the
 *  period as an arc, a short text (days left, or the month) inside. */
@Composable
fun PeriodRing(fraction: Float, text: String, color: Color, track: Color, modifier: Modifier = Modifier) {
    val sweep by androidx.compose.animation.core.animateFloatAsState(fraction.coerceIn(0f, 1f), tween(450, easing = WimgMotion.EaseOut), label = "ring")
    Box(modifier.size(34.dp), contentAlignment = Alignment.Center) {
        androidx.compose.foundation.Canvas(Modifier.fillMaxSize()) {
            val stroke = 3.dp.toPx()
            val inset = stroke / 2
            val arcSize = androidx.compose.ui.geometry.Size(size.width - stroke, size.height - stroke)
            val tl = androidx.compose.ui.geometry.Offset(inset, inset)
            drawArc(track, 0f, 360f, false, tl, arcSize, style = androidx.compose.ui.graphics.drawscope.Stroke(stroke))
            drawArc(color, -90f, 360f * sweep, false, tl, arcSize, style = androidx.compose.ui.graphics.drawscope.Stroke(stroke, cap = androidx.compose.ui.graphics.StrokeCap.Round))
        }
        Text(text, style = WimgType.chip.copy(fontSize = if (text.length > 2) 10.sp else 12.sp), color = color, maxLines = 1, softWrap = false)
    }
}

/** Detail screens replace the place bar with [←] [main action] [⋯]. */
data class DetailBarSpec(
    val onBack: () -> Unit,
    /** No main action: the back button carries [backLabel] ("← Wiederkehrend"). */
    val actionLabel: String?,
    val actionIcon: ImageVector?,
    val onAction: () -> Unit,
    val backLabel: String? = null,
    /** Main action is running: show a spinner on it, keep the label. */
    val actionBusy: Boolean = false,
    val onMore: (() -> Unit)? = null,
    /** A destructive main action ("Nicht wiederkehrend"): red outline, not filled. */
    val actionDanger: Boolean = false,
    /** One more icon before ⋯ (e.g. the pencil on a recurring pattern). */
    val extraIcon: ImageVector? = null,
    val extraLabel: String? = null,
    val onExtra: (() -> Unit)? = null,
)

/** What one screen puts into the bar. */
data class BarSpec(
    val chip: BarChipSpec? = null,
    val panel: (@Composable () -> Unit)? = null,
    val onPanelDismiss: () -> Unit = {},
    val detail: DetailBarSpec? = null,
    /** Route of the page that registered this, so the place chip matches the page shown. */
    val route: String? = null,
    /** What the place bar's "+" does on this page (default: CSV import). */
    val onAdd: (() -> Unit)? = null,
    val addLabel: String? = null,
    /** The page's own full-width bar content (search: back, field, filters); the bar morphs into it. */
    val search: (@Composable RowScope.() -> Unit)? = null,
)

/**
 * Bar contributions keyed by the screen (back-stack entry) that made them. During
 * a screen change the old and new screen are both composed for a moment; keying
 * by owner means neither can overwrite or clear the other's bar. The bar reads
 * only the entry that is current ([current]).
 */
object BarState {
    private val specs = androidx.compose.runtime.mutableStateMapOf<String, BarSpec>()

    /**
     * The page whose bar is shown: the one that most recently came on screen,
     * not the back stack's current entry. On back the back stack moves one
     * frame before the page below is drawn; following it showed a stand-in
     * (Übersicht's bar) for that frame. A page sets this when it registers,
     * so page and bar change in the same frame.
     */
    var currentOwner by mutableStateOf<String?>(null)
        private set

    private var lastShown: BarSpec = BarSpec()
    val current: BarSpec
        get() {
            val spec = currentOwner?.let { specs[it] }
            if (spec != null) lastShown = spec
            // The page that owned the bar just left and the next one hasn't
            // registered yet: keep the last bar, never its open panel.
            return spec ?: lastShown.copy(panel = null)
        }
    val detail: DetailBarSpec? get() = current.detail
    val chip: BarChipSpec? get() = current.chip
    val panel: (@Composable () -> Unit)? get() = current.panel
    fun onPanelDismiss() = current.onPanelDismiss()

    internal fun put(owner: String, spec: BarSpec) {
        if (owner !in specs) currentOwner = owner // came on screen
        specs[owner] = spec
    }
    internal fun remove(owner: String) { specs.remove(owner) }
}

@Composable
fun BarContribution(
    chip: BarChipSpec?,
    panel: (@Composable () -> Unit)?,
    onPanelDismiss: () -> Unit,
    detail: DetailBarSpec? = null,
    onAdd: (() -> Unit)? = null,
    addLabel: String? = null,
    search: (@Composable RowScope.() -> Unit)? = null,
) {
    val entry = androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner.current as? androidx.navigation.NavBackStackEntry
    val owner = entry?.id ?: "root"
    // Registered while the page composes (the bar composes after the NavHost in the
    // same pass), so a new page and its bar appear in the same frame.
    val spec = BarSpec(chip, panel, onPanelDismiss, detail, entry?.destination?.route, onAdd, addLabel, search)
    BarState.put(owner, spec)
    androidx.compose.runtime.SideEffect { BarState.put(owner, spec) }
    DisposableEffect(owner) { onDispose { BarState.remove(owner) } }
}

/** Card that floats above the bar for pickers, filters and confirms (24 dp corners). */
@Composable
fun BarPanel(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val c = Wimg.colors
    Column(
        modifier
            .padding(horizontal = 16.dp)
            .fillMaxWidth()
            .widthIn(max = 420.dp)
            .shadow(18.dp, RoundedCornerShape(24.dp), ambientColor = Color.Black.copy(alpha = 0.18f), spotColor = Color.Black.copy(alpha = 0.18f))
            .clip(RoundedCornerShape(24.dp))
            .background(c.card)
            .border(1.dp, c.line, RoundedCornerShape(24.dp))
            // A tap on the panel's empty parts stays here; without this it fell
            // through to the scrim behind, which closes the panel.
            .pointerInput(Unit) { detectTapGestures { } }
            .padding(start = 16.dp, end = 16.dp, top = 18.dp, bottom = 16.dp),
        content = content,
    )
}

/**
 * Round 50 dp button for panels and pages. [Primary] (black) is every "yes"
 * that keeps things, [Danger] (red) every one that removes or ends something,
 * [Outline] the way out ("Abbrechen"). [Accent] only for a page's one start
 * button ("Sync aktivieren").
 */
enum class ButtonKind { Primary, Danger, Outline, Accent }

@Composable
fun WimgButton(label: String, modifier: Modifier = Modifier, kind: ButtonKind = ButtonKind.Primary, onClick: () -> Unit) {
    val c = Wimg.colors
    val (bg, fg) = when (kind) {
        ButtonKind.Primary -> c.ink to c.inkText
        ButtonKind.Danger -> c.danger to Color.White
        ButtonKind.Accent -> c.accent to c.onAccent
        ButtonKind.Outline -> Color.Transparent to c.text
    }
    Box(
        modifier.height(50.dp).pressable(onClick = onClick).clip(CircleShape).background(bg)
            .then(if (kind == ButtonKind.Outline) Modifier.border(1.dp, c.line, CircleShape) else Modifier)
            .padding(horizontal = 12.dp),
        contentAlignment = Alignment.Center,
    ) { Text(label, style = WimgType.button, color = fg, maxLines = 1, overflow = TextOverflow.Ellipsis) }
}

/** "Abbrechen" and the answer, same width, the answer on the right. */
@Composable
fun PanelButtons(confirm: String, onCancel: () -> Unit, onConfirm: () -> Unit, danger: Boolean = false, modifier: Modifier = Modifier) {
    Row(modifier.padding(top = 16.dp).fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        WimgButton(L("Abbrechen"), Modifier.weight(1f), ButtonKind.Outline, onCancel)
        WimgButton(confirm, Modifier.weight(1f), if (danger) ButtonKind.Danger else ButtonKind.Primary, onConfirm)
    }
}

/**
 * Every "are you sure": a title, at most two lines of text, optional rows
 * ([content]) and [PanelButtons]. Only for what can't be undone; what can is
 * done at once with [Dock.undo].
 */
@Composable
fun ConfirmPanel(
    title: String,
    body: String?,
    confirm: String,
    onCancel: () -> Unit,
    onConfirm: () -> Unit,
    danger: Boolean = false,
    content: @Composable ColumnScope.() -> Unit = {},
) {
    val c = Wimg.colors
    BarPanel {
        Text(title, style = WimgType.sheetTitle, color = c.text, maxLines = 2, overflow = TextOverflow.Ellipsis)
        if (body != null) Text(body, style = WimgType.body, color = c.text2, modifier = Modifier.padding(top = 8.dp))
        content()
        PanelButtons(confirm, onCancel, onConfirm, danger)
    }
}

/** A group whose row removes or ends something: red edge, no arrow. */
@Composable
fun DangerGroup(content: @Composable ColumnScope.() -> Unit) {
    val c = Wimg.colors
    Column(
        Modifier.fillMaxWidth().clip(WimgShape.group).background(c.card).border(1.dp, c.danger.copy(alpha = 0.35f), WimgShape.group),
        content = content,
    )
}

/** Wide accent button in a detail bar ("Kategorie wählen"). */
@Composable
fun BarAction(label: String, icon: ImageVector?, modifier: Modifier = Modifier, busy: Boolean = false, danger: Boolean = false, onClick: () -> Unit) {
    val c = Wimg.colors
    val fg = if (danger) c.danger else c.onAccent
    val measurer = androidx.compose.ui.text.rememberTextMeasurer()
    val density = androidx.compose.ui.platform.LocalDensity.current
    androidx.compose.foundation.layout.BoxWithConstraints(
        modifier
            .height(WimgDimens.touchTarget)
            .pressable(onClick = onClick)
            .clip(WimgShape.button)
            .then(if (danger) Modifier.border(1.5.dp, c.danger, WimgShape.button) else Modifier.background(c.accent))
            .padding(horizontal = 16.dp),
        contentAlignment = Alignment.Center,
    ) {
        // Always one centred line. When space is short the icon goes first, then
        // the label shortens with "…" (it never wraps and slides to the left).
        val textW = with(density) { measurer.measure(label, WimgType.button, maxLines = 1, softWrap = false).size.width.toDp() }
        val showIcon = (busy || icon != null) && textW + 27.dp <= maxWidth
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            // The label stays put while busy so the button keeps its width; only the
            // icon turns into a small spinner.
            if (showIcon) {
                if (busy) androidx.compose.material3.CircularProgressIndicator(Modifier.size(17.dp), color = fg, strokeWidth = 2.dp)
                else Icon(icon!!, contentDescription = null, tint = fg, modifier = Modifier.size(19.dp))
            }
            Text(label, style = WimgType.button, color = fg, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** Square back button for detail bars. */
@Composable
fun BarBack(onClick: () -> Unit) {
    val c = Wimg.colors
    Box(
        Modifier.size(WimgDimens.touchTarget).pressable(label = L("Zurück"), onClick = onClick).clip(WimgShape.button).background(c.neutralTint),
        contentAlignment = Alignment.Center,
    ) {
        Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = L("Zurück"), tint = c.text, modifier = Modifier.size(21.dp))
    }
}
