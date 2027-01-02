package io.teamrelay.phone

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.Matrix
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Fill
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.vector.PathParser

// The same pets as in desktop/macos/Pets.swift, which has the drawing first.
data class Pet(val animal: String, val marking: String, val wears: String, val color: Int, val accent: Int)

enum class Holding { Nothing, Note, Answer }

private class Ink(val path: Path, val color: Color, val line: Float = 0f)

private fun drawing(pet: Pet, holding: Holding, asleep: Boolean, head: Boolean): List<Ink> {
    val inks = mutableListOf<Ink>()
    val hue = pet.color.toFloat()
    val coat = Color.hsl(hue, 0.52f, 0.62f); val dark = Color.hsl(hue, 0.45f, 0.44f); val light = Color.hsl(hue, 0.60f, 0.91f)
    val cloth = Color.hsl(pet.accent.toFloat(), 0.68f, 0.48f); val ink = Color(0xFF28242C)
    val frog = pet.animal == "frog"; val eyeY = if (frog) 21f else 46f; val eyeX = if (frog) 18f else 17f
    val left = 60 - eyeX; val right = 60 + eyeX
    fun path(d: String, color: Color, line: Float = 0f) { inks += Ink(PathParser().parsePathString(d).toPath(), color, line) }
    fun oval(x: Float, y: Float, rx: Float, ry: Float, color: Color, turn: Float = 0f, around: Offset = Offset(x, y), line: Float = 0f) {
        val oval = Path().apply { addOval(Rect(x - rx, y - ry, x + rx, y + ry)) }
        if (turn != 0f) oval.transform(Matrix().apply { translate(around.x, around.y); rotateZ(turn); translate(-around.x, -around.y) })
        inks += Ink(oval, color, line)
    }
    fun box(x: Float, y: Float, w: Float, h: Float, r: Float, color: Color, line: Float = 0f) { inks += Ink(Path().apply { addRoundRect(RoundRect(Rect(x, y, x + w, y + h), CornerRadius(r))) }, color, line) }
    fun ear(d: String) { path(d, coat); path(d, coat, 5f) }

    if (!head) when (pet.animal) {
        "cat" -> path("M82 98Q112 100 104 74", dark, 9f)
        "fox" -> { path("M80 100Q122 104 110 66Q92 74 80 100Z", coat); path("M110 66Q100 71 95 78Q106 80 113 82Q114 73 110 66Z", light) }
        "bunny" -> oval(88f, 100f, 9f, 9f, light)
        "owl" -> { oval(33f, 92f, 8f, 17f, dark, 14f); oval(87f, 92f, 8f, 17f, dark, -14f) }
    }
    val paw = if (pet.marking == "socks") light else coat
    if (!head) { oval(60f, 93f, 27f, 23f, coat); oval(60f, 98f, 16f, 15f, light); oval(46f, 114f, 11f, 6f, paw); oval(74f, 114f, 11f, 6f, paw) }
    when (pet.animal) {
        "cat" -> { ear("M31 34L33 10L52 24Z"); ear("M89 34L87 10L68 24Z"); path("M36 27L37 17L45 24ZM84 27L83 17L75 24Z", light) }
        "fox" -> { ear("M28 36L25 4L52 24Z"); ear("M92 36L95 4L68 24Z"); path("M27 14L25 4L35 11ZM93 14L95 4L85 11Z", ink) }
        "bunny" -> for ((color, rx, ry) in listOf(Triple(coat, 9f, 25f), Triple(light, 4f, 17f))) { oval(45f, 8f, rx, ry, color, -8f, Offset(45f, 20f)); oval(75f, 8f, rx, ry, color, 10f, Offset(75f, 20f)) }
        "bear" -> for ((color, r) in listOf(coat to 12f, light to 6f)) { oval(33f, 22f, r, r, color); oval(87f, 22f, r, r, color) }
        "owl" -> { ear("M30 32L24 12L50 20Z"); ear("M90 32L96 12L70 20Z") }
        else -> { oval(42f, 21f, 13f, 13f, coat); oval(78f, 21f, 13f, 13f, coat) }
    }
    oval(60f, 46f, 36f, 31f, coat)
    when (pet.marking) {
        "patch" -> oval(right, if (frog) 58f else 46f, 13f, 14f, dark.copy(alpha = .75f))
        "stripes" -> path("M60 18V29M50 20L52 29M70 20L68 29", dark, 4.5f)
        "spots" -> { val spot = dark.copy(alpha = .8f); oval(60f, 24f, 4f, 4f, spot); oval(73f, 28f, 3f, 3f, spot); oval(32f, 58f, 3.4f, 3.4f, spot); oval(86f, 62f, 3.4f, 3.4f, spot) }
    }
    for (x in listOf(left, right)) {
        if (asleep) { path("M${x - 6} ${eyeY}Q$x ${eyeY + 5} ${x + 6} $eyeY", ink, 3f); continue }
        if (pet.animal == "owl") oval(x, eyeY, 12f, 12f, Color.White)
        oval(x, eyeY, 5f, 6.2f, ink); oval(x + 1.8f, eyeY - 2.2f, 1.8f, 1.8f, Color.White)
    }
    when {
        pet.animal == "owl" -> path("M55 53H65L60 62Z", Color(0xFFE9A23B))
        frog -> path("M42 54Q60 68 78 54", ink, 2.8f)
        else -> { oval(60f, 59f, 14f, 10f, light); path("M56 55H64L60 59Z", ink); path("M54 62Q57 65 60 61Q63 65 66 62", ink, 2f) }
    }
    if (!head || pet.wears !in setOf("scarf", "bow", "bandana")) when (pet.wears) {
        "scarf" -> { path("M37 73Q60 86 83 73L82 82Q60 94 38 82Z", cloth); path("M69 83L80 82L79 102L69 101Z", cloth) }
        "bow" -> { val bow = "M60 80L45 72V89ZM60 80L75 72V89Z"; path(bow, cloth); path(bow, cloth, 3f); oval(60f, 80f, 4.5f, 4.5f, light) }
        "cap" -> { path("M36 23Q38 1 61 2Q83 3 84 23Z", cloth); path("M60 19H99Q98 26 90 26H60Z", cloth) }
        "glasses" -> { oval(left, eyeY, 13.5f, 13.5f, cloth, line = 3.6f); oval(right, eyeY, 13.5f, 13.5f, cloth, line = 3.6f); path("M${left + 13} ${eyeY}H${right - 13}", cloth, 3.6f) }
        "flower" -> { for (turn in 0 until 360 step 72) oval(83f, 18.5f, 5.2f, 5.2f, cloth, turn.toFloat(), Offset(83f, 25f)); oval(83f, 25f, 4f, 4f, Color(0xFFFFD65A)) }
        "bandana" -> { path("M38 74Q60 84 82 74L60 101Z", cloth); oval(54f, 84f, 2f, 2f, light); oval(65f, 83f, 2f, 2f, light); oval(60f, 92f, 2f, 2f, light) }
        else -> { path("M27 47Q25 9 60 9Q95 9 93 47", cloth, 6f); box(19f, 38f, 13f, 23f, 6f, cloth); box(88f, 38f, 13f, 23f, 6f, cloth) }
    }
    if (holding != Holding.Nothing) {
        box(43f, 86f, 34f, 23f, 3f, Color.White); box(43f, 86f, 34f, 23f, 3f, Color(0xFFC9C4BB), 1f)
        if (holding == Holding.Answer) path("M53 97L58 103L68 92", Color(0xFF2B9A57), 4f) else path("M49 93H71M49 98H71M49 103H63", Color(0xFF8D8A86), 2f)
        oval(41f, 99f, 6f, 6f, paw); oval(79f, 99f, 6f, 6f, paw)
    }
    return inks
}

private fun DrawScope.draw(inks: List<Ink>, head: Boolean) {
    // The whole pet is 120 by 140 and starts above zero, because of the ears.
    val wide = if (head) 104f else 120f; val scale = size.width / wide
    withTransform({ scale(scale, scale, Offset.Zero); translate(if (head) -8f else 0f, if (head) 22f else 20f) }) {
        for (ink in inks) drawPath(ink.path, ink.color, style = if (ink.line == 0f) Fill else Stroke(ink.line, cap = StrokeCap.Round, join = StrokeJoin.Round))
    }
}

// Silent for TalkBack: the name is always written beside it.
@Composable
fun PetView(pet: Pet, modifier: Modifier = Modifier, holding: Holding = Holding.Nothing, asleep: Boolean = false, head: Boolean = false) {
    val inks = remember(pet, holding, asleep, head) { drawing(pet, holding, asleep, head) }
    Canvas(modifier.aspectRatio(if (head) 1f else 120f / 140f)) { draw(inks, head) }
}

fun petHead(pet: Pet, side: Int): android.graphics.Bitmap {
    val image = androidx.compose.ui.graphics.ImageBitmap(side, side)
    androidx.compose.ui.graphics.drawscope.CanvasDrawScope().draw(androidx.compose.ui.unit.Density(1f), androidx.compose.ui.unit.LayoutDirection.Ltr,
        androidx.compose.ui.graphics.Canvas(image), androidx.compose.ui.geometry.Size(side.toFloat(), side.toFloat())) { draw(drawing(pet, Holding.Nothing, false, true), true) }
    return image.asAndroidBitmap()
}
