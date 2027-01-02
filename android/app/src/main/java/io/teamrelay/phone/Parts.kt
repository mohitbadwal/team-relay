package io.teamrelay.phone

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

val look: Look @Composable get() = LocalLook.current

@Composable
fun Words(text: String, style: TextStyle = Type.body, color: Color = look.text, modifier: Modifier = Modifier, lines: Int = Int.MAX_VALUE, align: TextAlign? = null) =
    Text(text, modifier, color = color, style = style, maxLines = lines, overflow = TextOverflow.Ellipsis, textAlign = align)

@Composable
fun MainButton(text: String, modifier: Modifier = Modifier, sign: Sign? = null, enabled: Boolean = true, press: () -> Unit) =
    Button(press, modifier.fillMaxWidth().heightIn(min = 56.dp), enabled, RoundedCornerShape(16.dp),
        ButtonDefaults.buttonColors(look.text, look.page, look.line, look.second), contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp)) {
        if (sign != null) { SignView(sign, androidx.compose.material3.LocalContentColor.current); Spacer(Modifier.width(10.dp)) }
        Text(text, style = Type.button)
    }

@Composable
fun SideButton(text: String, modifier: Modifier = Modifier, tall: Dp = 48.dp, enabled: Boolean = true, press: () -> Unit) =
    OutlinedButton(press, modifier.heightIn(min = tall), enabled, RoundedCornerShape(16.dp), ButtonDefaults.outlinedButtonColors(contentColor = look.text, disabledContentColor = look.second),
        border = BorderStroke(1.dp, look.line), contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp)) { Text(text, style = Type.button, textAlign = TextAlign.Center) }

@Composable
fun SignButton(sign: Sign, name: String, modifier: Modifier = Modifier, enabled: Boolean = true, press: () -> Unit) =
    Box(modifier.size(48.dp).clip(CircleShape).clickable(enabled, role = Role.Button, onClick = press), Alignment.Center) { SignView(sign, if (enabled) look.text else look.line, name = name) }

@Composable
fun Heading(text: String) = Words(text, Type.label, look.second, Modifier.padding(top = 28.dp, bottom = 8.dp).semantics { heading() })

// One line about the connection or a pause. Calm, because it says what to do.
@Composable
fun Note(title: String, detail: String, action: String? = null, press: () -> Unit = {}) =
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(look.raised).padding(20.dp, 16.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) { Words(title, Type.button); Words(detail, Type.second, look.second) }
        if (action != null) { Spacer(Modifier.width(12.dp)); SideButton(action, press = press) }
    }

// What a person wrote, with their colour beside it.
@Composable
fun Quote(text: String, pet: Pet, modifier: Modifier = Modifier) {
    val bar = look.bar(pet)
    androidx.compose.foundation.text.selection.SelectionContainer(modifier.drawBehind { drawRoundRect(bar, size = Size(3.dp.toPx(), size.height), cornerRadius = CornerRadius(3.dp.toPx())) }.padding(start = 16.dp)) {
        Column(verticalArrangement = Arrangement.spacedBy(16.dp)) { for (part in text.split("\n\n")) Words(part) } // TalkBack reads one at a time.
    }
}

@Composable
fun Facts(facts: List<Pair<String, String>>) = Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    for ((name, value) in facts) Row { Words(name, Type.second, look.second, Modifier.widthIn(min = 92.dp)); Words(value, Type.second, modifier = Modifier.weight(1f)) }
}

// An agent's answer: paragraphs, `code` and fenced blocks. Links are not clickable.
@Composable
fun Answer(text: String) = androidx.compose.foundation.text.selection.SelectionContainer {
    Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
        text.split("```").forEachIndexed { at, part ->
            val words = part.trim('\n'); if (words.isBlank()) return@forEachIndexed
            if (at % 2 == 1) Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(look.raised)) {
                val context = androidx.compose.ui.platform.LocalContext.current
                Text(words, Modifier.horizontalScroll(rememberScrollState()).padding(16.dp, 16.dp, 72.dp, 16.dp), style = Type.code, color = look.text, softWrap = false)
                SignButton(Sign.Copy, "Copy the code", Modifier.align(Alignment.TopEnd).background(look.raised, CircleShape)) { context.getSystemService(android.content.ClipboardManager::class.java).setPrimaryClip(android.content.ClipData.newPlainText("Code", words)) } // Android says that it is copied.
            }
            else for (line in words.split("\n\n")) Text(buildAnnotatedString { line.split("`").forEachIndexed { i, bit -> if (i % 2 == 1) withStyle(SpanStyle(fontFamily = FontFamily.Monospace, fontSize = Type.code.fontSize, background = look.raised)) { append(bit) } else append(bit) } }, style = Type.body, color = look.text)
        }
    }
}
