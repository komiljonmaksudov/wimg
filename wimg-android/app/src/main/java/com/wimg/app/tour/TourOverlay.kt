package com.wimg.app.tour

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.graphics.ClipOp
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import com.wimg.app.i18n.L
import com.wimg.app.ui.theme.Wimg
import com.wimg.app.ui.theme.WimgType

/**
 * Where the tip goes (y of its top edge, px): below the target if it fits
 * above the bottom bar, else above it, else at the top. Never over the target's
 * row, never over the bar. No target on screen: at the top.
 */
fun placeTip(target: Rect?, screenH: Float, tipH: Float, top: Float, barH: Float, gap: Float): Float {
    if (target == null) return top
    val below = target.bottom + gap
    if (below + tipH <= screenH - barH) return below
    val above = target.top - gap - tipH
    if (above >= top) return above
    return top
}

/**
 * The tour on top of the real screens. Touches go through to the app (the dim
 * is only drawn); the tip's buttons are the only thing it handles itself.
 */
@Composable
fun TourOverlay(onReset: () -> Unit, onFinish: () -> Unit) {
    val t = TourState.tour ?: return
    val n = t.steps.size
    val s = TourState.step
    if (s < 0) {
        LaunchedEffect(Unit) { onFinish() }
        return
    }
    if (s >= n) {
        EndCard(t.end, onFinish)
        return
    }
    val c = Wimg.colors
    val step = t.steps[s]
    val density = LocalDensity.current
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val screenH = with(density) { maxHeight.toPx() }
        val screenW = with(density) { maxWidth.toPx() }
        // A target scrolled off screen counts as gone: no dim, the tip asks to go back.
        val rect = TourState.bounds[step.target]?.takeIf { it.bottom > 0 && it.top < screenH && it.right > 0 && it.left < screenW }
        val pad = with(density) { 8.dp.toPx() }
        if (rect != null) {
            val hole = Rect(rect.left - pad, rect.top - pad, rect.right + pad, rect.bottom + pad)
            val radius = with(density) { 16.dp.toPx() }
            val ring = c.accent
            Canvas(Modifier.fillMaxSize()) {
                val path = Path().apply { addRoundRect(RoundRect(hole, CornerRadius(radius))) }
                clipPath(path, clipOp = ClipOp.Difference) { drawRect(Color.Black.copy(alpha = 0.55f)) }
                drawRoundRect(ring, topLeft = Offset(hole.left, hole.top), size = hole.size, cornerRadius = CornerRadius(radius), style = Stroke(2.dp.toPx()))
            }
            // Only the marked spot answers: four blocks around the hole swallow every
            // other tap, so a user can't wander off the tour (system back still works).
            // A target that isn't on screen has no blocks, so the user can get back to it.
            val l = hole.left.coerceAtLeast(0f)
            val r = hole.right.coerceAtMost(screenW)
            val tp = hole.top.coerceAtLeast(0f)
            val b = hole.bottom.coerceAtMost(screenH)
            Blocker(0f, 0f, screenW, tp)
            Blocker(0f, b, screenW, screenH - b)
            Blocker(0f, tp, l, b - tp)
            Blocker(r, tp, screenW - r, b - tp)
        }
        var tipH by remember { mutableIntStateOf(0) }
        val top = with(density) { 56.dp.toPx() }
        val bar = with(density) { 110.dp.toPx() }
        val y = placeTip(rect?.let { Rect(it.left - pad, it.top - pad, it.right + pad, it.bottom + pad) }, screenH, tipH.toFloat(), top, bar, with(density) { 12.dp.toPx() })
        Column(
            Modifier
                .offset { IntOffset(0, y.toInt()) }
                .padding(horizontal = 16.dp)
                .fillMaxWidth()
                .onSizeChanged { tipH = it.height }
                .background(c.card, RoundedCornerShape(18.dp))
                .border(1.dp, c.line, RoundedCornerShape(18.dp))
                .padding(16.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("${s + 1} / $n", style = WimgType.chip, color = c.text2)
                Spacer(Modifier.width(10.dp))
                Text(L(step.title), style = WimgType.rowTitle, color = c.text, modifier = Modifier.weight(1f))
            }
            Spacer(Modifier.height(6.dp))
            Text(
                if (rect == null) L("Geh zurück, bis du die markierte Stelle wieder siehst.") + "\n" + L(step.text) else L(step.text),
                style = WimgType.body, color = c.text,
            )
            Spacer(Modifier.height(12.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(18.dp)) {
                Text(L("Neu starten"), style = WimgType.chip, color = c.accent, modifier = Modifier.clickable { onReset() })
                Text(L("Überspringen"), style = WimgType.chip, color = c.text2, modifier = Modifier.clickable { TourState.send("skip") })
            }
        }
    }
}

@Composable
private fun EndCard(end: TourEndDef, onDone: () -> Unit) {
    val c = Wimg.colors
    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.55f)).clickable(enabled = false) {}, contentAlignment = Alignment.Center) {
        Column(
            Modifier
                .padding(24.dp)
                .fillMaxWidth()
                .background(c.card, RoundedCornerShape(22.dp))
                .padding(20.dp),
        ) {
            Text(L(end.title), style = WimgType.sheetTitle, color = c.text)
            Spacer(Modifier.height(8.dp))
            Text(L(end.text), style = WimgType.body, color = c.text)
            Spacer(Modifier.height(10.dp))
            Text(L("Zu finden: %s", L(end.where)), style = WimgType.desc, color = c.text2)
            Spacer(Modifier.height(18.dp))
            Box(
                Modifier.fillMaxWidth().height(50.dp).background(c.ink, RoundedCornerShape(25.dp)).clickable { onDone() },
                contentAlignment = Alignment.Center,
            ) { Text(L("Fertig"), style = WimgType.rowTitle, color = c.inkText) }
        }
    }
}

/** A rectangle (px) that takes every touch and does nothing with it. */
@Composable
private fun Blocker(x: Float, y: Float, w: Float, h: Float) {
    if (w <= 0f || h <= 0f) return
    val d = LocalDensity.current
    Box(
        Modifier
            .offset { IntOffset(x.toInt(), y.toInt()) }
            .size(with(d) { w.toDp() }, with(d) { h.toDp() })
            .pointerInput(Unit) {
                awaitPointerEventScope {
                    while (true) awaitPointerEvent().changes.forEach { it.consume() }
                }
            },
    )
}
