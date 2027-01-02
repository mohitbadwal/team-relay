package io.teamrelay.phone

import android.provider.Settings
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@Composable
fun ItemScreen(item: Item, relay: Relay, allow: () -> Unit, reply: () -> Unit, stop: () -> Unit, canConfirm: Boolean, confirming: Boolean, problem: String, settings: () -> Unit) {
    var agentInstead by rememberSaveable(item.id) { mutableStateOf(false) } // A message that the agent may answer after all.
    val scroll = rememberScrollState(); val scope = rememberCoroutineScope(); val name = item.person.name; val pet = item.person.pet
    val asking = item.state == State.Asks || item.state == State.Later
    var textEnd by remember(item.whole, item.seen) { mutableIntStateOf(Int.MAX_VALUE) } // Of all that there is to know before choosing.
    var readSeen by rememberSaveable(item.id) { mutableStateOf<String?>(null) }; val read = readSeen == item.seen // Compared, because a restored value does not notice new keys.
    val seen by remember(item.whole, item.seen) { derivedStateOf { textEnd != Int.MAX_VALUE && scroll.viewportSize > 0 && scroll.value + scroll.viewportSize >= textEnd } }
    LaunchedEffect(seen, item.whole, item.seen) { if (seen && item.whole) readSeen = item.seen }
    val haptic = LocalHapticFeedback.current; var before by remember { mutableStateOf(item.state) }
    LaunchedEffect(item.state) { if (before == State.Sending && item.state == State.Working) haptic.performHapticFeedback(HapticFeedbackType.Confirm); before = item.state; if (!asking) scroll.animateScrollTo(0) }

    val large = LocalDensity.current.fontScale > 1.3f
    Column(Modifier.fillMaxSize().background(look.page)) {
        Column(Modifier.weight(1f)) {
            Top(item, relay, scroll.value > with(LocalDensity.current) { 120.dp.toPx() }, asking)
            Column(Modifier.fillMaxWidth().weight(1f).verticalScroll(scroll)) {
                Header(item, relay, asking, agentInstead)
                Column(Modifier.padding(20.dp, 20.dp, 20.dp, 28.dp)) {
                    if (asking) {
                        val end = Modifier.onGloballyPositioned { textEnd = it.positionInParent().y.toInt() + it.parentLayoutCoordinates!!.positionInParent().y.toInt() + it.size.height }
                        if (item.screen) Words("Open Team Relay on your Mac to see it. A phone can’t show it yet.", Type.body) else Quote(item.text, pet)
                        if (!item.whole && item.loading) { Spacer(Modifier.height(20.dp)); Words("Loading the rest…", Type.second, look.second) }
                        else if (!item.whole) { Spacer(Modifier.height(20.dp)); Words("This is only the start of the request", Type.button); Words("The rest could not be loaded, so you can’t allow it yet.", Type.second, look.second); Spacer(Modifier.height(12.dp)); SideButton("Try again") { relay.again(item.id) } }
                        if (item.facts.isNotEmpty()) { Spacer(Modifier.height(24.dp)); Facts(item.facts) }
                        if (large && !(item.message && !agentInstead)) { Spacer(Modifier.height(24.dp)); Access(item) } // With large text the bottom has no room for it.
                        key(item.whole, item.seen) { Spacer(end.height(1.dp)) } // A new one says again where it is.
                    } else Progress(item, relay)
                }
            }
        }
        // Everything that decides is down here, in reach of a thumb.
        val bottom = Modifier.fillMaxWidth().clip(RoundedCornerShape(topStart = 28.dp, topEnd = 28.dp)).background(look.raised).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)).padding(20.dp, 18.dp, 20.dp, 12.dp)
        if (asking) Column(bottom) { Choice(item, relay, read, item.message && !agentInstead, canConfirm, confirming, problem, textEnd != Int.MAX_VALUE, settings, { scope.launch { scroll.animateScrollTo(scroll.value + scroll.viewportSize * 4 / 5) } }, allow, reply) { agentInstead = true } }
        else if (item.state == State.Unsure) Column(bottom) { MainButton("Check again", enabled = relay.away == null) { relay.check() } }
        else if (item.stops && (item.state == State.Working || item.state == State.Stopping || item.state == State.Queued)) Column(bottom) {
            var ready by remember { mutableStateOf(false) }; LaunchedEffect(Unit) { delay(1000); ready = true } // Not by a second tap on Allow.
            SideButton(if (item.state == State.Stopping) "Stopping…" else "Stop", Modifier.fillMaxWidth(), 56.dp, ready && item.state != State.Stopping && relay.away == null, stop)
        }
    }
}

@Composable
private fun Top(item: Item, relay: Relay, small: Boolean, asking: Boolean) = Row(Modifier.fillMaxWidth().background(look.tint(whose(item, relay))).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal)).height(56.dp).padding(horizontal = 6.dp), verticalAlignment = Alignment.CenterVertically) {
    SignButton(Sign.Back, "Back") { relay.open = null }
    AnimatedContent(small, Modifier.weight(1f), label = "title") { if (it) Row(verticalAlignment = Alignment.CenterVertically) { PetView(item.person.pet, Modifier.size(34.dp), head = true); Spacer(Modifier.width(10.dp)); Words(item.title, Type.button, lines = 1) } else Spacer(Modifier.fillMaxWidth()) }
    if (item.answer.isNotEmpty()) { val context = LocalContext.current; SignButton(Sign.Share, "Share the answer") { context.startActivity(android.content.Intent.createChooser(android.content.Intent(android.content.Intent.ACTION_SEND).setType("text/plain").putExtra(android.content.Intent.EXTRA_TEXT, item.answer), null)) } }
    if (asking) {
        var menu by remember { mutableStateOf(false) }
        Box {
            SignButton(Sign.Clock, "Remind me") { menu = true }
            DropdownMenu(menu, { menu = false }, containerColor = look.raised, shape = RoundedCornerShape(18.dp)) {
                Words("Remind me in", Type.label, look.second, Modifier.padding(16.dp, 8.dp))
                for ((name, minutes) in listOf("15 minutes" to 15L, "1 hour" to 60L, "3 hours" to 180L)) DropdownMenuItem({ Text(name, style = Type.body) }, {
                    menu = false; relay.later(item, minutes) })
            }
        }
    }
}

@Composable
private fun Header(item: Item, relay: Relay, asking: Boolean, agentInstead: Boolean) = Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(bottomStart = 28.dp, bottomEnd = 28.dp)).background(look.tint(whose(item, relay))).padding(20.dp, 4.dp, 20.dp, 0.dp).animateContentSize()) {
    val name = item.person.name; val sent = item.state == State.Waiting || item.state == State.Answered
    // It walks in with the note, once, and is never waited for.
    val context = LocalContext.current; val still = remember { Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f }
    var came by rememberSaveable(item.id) { mutableStateOf(still) }; val way = remember { Animatable(if (came) 0f else 1f) }
    LaunchedEffect(Unit) { way.animateTo(0f, tween(350, easing = FastOutSlowInEasing)); came = true }
    val pet = @Composable { PetView(whose(item, relay), Modifier.width(76.dp).graphicsLayer { translationX = way.value * 160.dp.toPx(); rotationZ = kotlin.math.sin(way.value * 18f) * 5f }, if (asking) Holding.Note else if (sent && item.state == State.Answered) Holding.Answer else Holding.Nothing) }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
        Column(Modifier.weight(1f).padding(bottom = 20.dp, end = 8.dp)) {
            Words(item.title, Type.title, modifier = Modifier.semantics { heading() }); Spacer(Modifier.height(8.dp))
            Words(when {
                item.state == State.Answered -> "$name’s agent answered"; item.state == State.Waiting -> item.note.ifEmpty { "Waiting for $name to allow it" }; item.screen -> "From $name"
                item.message && !agentInstead -> "$name sent this to you"; else -> "$name ${if (asking) "wants to ask" else "asked"} your agent"
            }, Type.second.copy(fontWeight = FontWeight.Medium))
            Words(item.age, Type.second, look.second)
        }
        pet()
    }
}

@Composable
private fun ColumnScope.Choice(item: Item, relay: Relay, read: Boolean, message: Boolean, canConfirm: Boolean, confirming: Boolean, problem: String, measured: Boolean, settings: () -> Unit, more: () -> Unit, allow: () -> Unit, reply: () -> Unit, agent: () -> Unit) {
    val name = item.person.name; val here = relay.away == null; val large = LocalDensity.current.fontScale > 1.3f
    if (item.screen) { SideButton("Decline", Modifier.fillMaxWidth(), 56.dp, here) { relay.decline(item.id) }; if (!here) { Spacer(Modifier.height(8.dp)); Words("You can choose when your Mac is back.", Type.second, look.second) }; return }
    if (message) {
        MainButton("Reply", enabled = here, press = reply)
    } else {
        if (large) Words((if (item.changes) "Can change files" else "Only reads files") + ", ${item.folder.substringAfterLast('/')}", Type.second, if (item.changes) look.amber else look.second)
        else Access(item)
        Spacer(Modifier.height(12.dp))
        // Allow appears only once the end of the text was on the screen, and not under a tap that was meant to scroll.
        var ready by remember { mutableStateOf(read) }; LaunchedEffect(read) { if (read) { delay(600); ready = true } else ready = false }
        if (!read && measured && item.whole) MainButton("Read the rest", sign = Sign.Down, press = more) else MainButton("Allow once", sign = Sign.Finger, enabled = read && ready && here && canConfirm && item.whole && !confirming, press = allow)
        if (!canConfirm) { Spacer(Modifier.height(8.dp)); Row(verticalAlignment = Alignment.CenterVertically) { Words("Set a screen lock to allow requests from this phone.", Type.second, look.second, Modifier.weight(1f)); Spacer(Modifier.width(12.dp)); SideButton("Open settings", press = settings) } }
        if (problem.isNotEmpty()) { Spacer(Modifier.height(8.dp)); Words(problem, Type.second, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
    }
    if (!here) { Spacer(Modifier.height(8.dp)); Words("You can choose when your Mac is back.", Type.second, look.second) }
    Spacer(Modifier.height(12.dp))
    val second = if (message) "Let my agent answer" else "Reply myself"
    if (large) Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { SideButton(second, Modifier.fillMaxWidth(), enabled = here) { if (message) agent() else reply() }; SideButton("Decline", Modifier.fillMaxWidth(), enabled = here) { relay.decline(item.id) } }
    else Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) { SideButton("Decline", Modifier.weight(if (message) .7f else 1f), enabled = here) { relay.decline(item.id) }; SideButton(second, Modifier.weight(if (message) 1.3f else 1f), enabled = here) { if (message) agent() else reply() } }
}

@Composable
private fun Progress(item: Item, relay: Relay) {
    val name = item.person.name; val sent = item.state == State.Waiting || item.state == State.Answered
    Column(Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite }) {
        when (item.state) {
            State.Sending -> Words("Sending your choice…", Type.card)
            State.Unsure -> { Words("We don’t know yet if it started", Type.card); Spacer(Modifier.height(6.dp)); Words("The connection dropped. We’re asking your Mac. It can only start once.", Type.body, look.second) }
            State.Working, State.Stopping -> if (relay.away != null) Words("Can’t reach your Mac. Your agent may still be working.", Type.card) else Words("${item.agent} is working on it", Type.card)
            State.Done -> Words("$name received this", Type.card)
            State.Stopped -> { Words("You stopped it", Type.card); Words("What it already did stays done.", Type.body, look.second) }
            State.Replied -> Words("You wrote to $name", Type.card)
            State.Declined -> Words("You declined this", Type.card)
            State.Gone -> { Words(item.note, Type.card); if (item.error.isNotEmpty()) { Spacer(Modifier.height(6.dp)); Words(item.error, Type.body, look.second) } }
            State.Queued -> Words(item.note, Type.card)
            State.Waiting -> Words("You see the answer here as soon as it comes.", Type.body, look.second)
            else -> {}
        }
        if (item.state == State.Done && item.took.isNotEmpty()) Words("${if (item.once) "You allowed it once." else "An approval you saved allowed it."} ${item.agent} ran for ${item.took}.", Type.second, look.second, Modifier.padding(top = 4.dp))
    }
    if (item.state == State.Working && relay.away == null) Elapsed(item)
    if (item.state == State.Working || item.state == State.Stopping || item.state == State.Stopped) Steps(item.steps, item.state == State.Working)
    if (item.loading && item.answer.isEmpty()) Words("Loading the answer…", Type.body, look.second, Modifier.padding(top = if (sent) 0.dp else 20.dp))
    if (item.missing) { Words("The answer could not be loaded.", Type.body, look.second, Modifier.padding(top = if (sent) 0.dp else 20.dp, bottom = 12.dp)); SideButton("Try again", enabled = relay.away == null) { relay.again(item.id) } }
    if (item.answer.isNotEmpty()) { Spacer(Modifier.height(if (sent) 0.dp else 20.dp)); Answer(item.answer) }
    if (item.text.isNotEmpty() && item.text != item.title) { Spacer(Modifier.height(20.dp)); More(if (sent) "What you asked" else "The request") { Quote(item.text, item.person.pet); if (item.facts.isNotEmpty()) { Spacer(Modifier.height(20.dp)); Facts(item.facts) } } }
    val next = relay.next(item.id)
    if (!sent && next != null && item.state !in setOf(State.Sending, State.Unsure)) {
        Spacer(Modifier.height(12.dp))
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(look.raised).clickable { relay.show(next.id) }.padding(16.dp, 14.dp), verticalAlignment = Alignment.CenterVertically) {
            PetView(next.person.pet, Modifier.size(34.dp), head = true); Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f)) { Words("Next, from ${next.person.name}", Type.second, look.second); Words(next.title, Type.button, lines = 1) }
            SignView(Sign.Next, look.second)
        }
    }
}

@Composable
private fun Steps(steps: List<Step>, live: Boolean) {
    var all by rememberSaveable { mutableStateOf(false) }; val shown = if (all) steps else steps.takeLast(5)
    val pulse by rememberInfiniteTransition(label = "busy").animateFloat(1f, if (live) .25f else 1f, infiniteRepeatable(tween(900), RepeatMode.Reverse), label = "busy")
    Column(Modifier.padding(top = 16.dp).animateContentSize(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (steps.isEmpty()) Words("Starting…", Type.body, look.second)
        shown.forEachIndexed { at, step ->
            val last = live && at == shown.size - 1; val said = step.said
            Row { Box(Modifier.padding(top = 8.dp, end = 14.dp).size(8.dp).clip(RoundedCornerShape(4.dp)).graphicsLayer { alpha = if (last) pulse else 1f }.background(if (last) look.text else look.line)); Words(step.text, if (said) Type.body else Type.code, if (last) look.text else look.second, lines = if (said) 4 else 2) }
        }
        if (steps.size > 5) SideButton(if (all) "Show fewer steps" else "Show all ${steps.size} steps") { all = !all }
    }
}

@Composable
private fun More(name: String, content: @Composable ColumnScope.() -> Unit) {
    var open by rememberSaveable { mutableStateOf(false) }
    Column(Modifier.animateContentSize()) {
        val turn by animateFloatAsState(if (open) 90f else 0f, label = "turn")
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(role = Role.Button) { open = !open }.semantics { stateDescription = if (open) "Open" else "Closed" }.heightIn(min = 52.dp), verticalAlignment = Alignment.CenterVertically) {
            Words(name, Type.body, modifier = Modifier.weight(1f)); Box(Modifier.graphicsLayer { rotationZ = turn }) { SignView(Sign.Next, look.second) }
        }
        if (open) { Spacer(Modifier.height(8.dp)); content() }
    }
}

// Who brings it: a teammate's pet brings a request, and your own brings an answer.
private fun whose(item: Item, relay: Relay) = if (item.state == State.Answered || item.state == State.Waiting) relay.me.pet else item.person.pet

@Composable
private fun Access(item: Item, modifier: Modifier = Modifier) = Column(modifier, verticalArrangement = Arrangement.spacedBy(2.dp)) {
    Text(buildAnnotatedString { append("${item.agent} answers in "); withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(item.folder) }; append(".") }, style = Type.second, color = look.text)
    if (item.changes) Row { SignView(Sign.Warning, look.amber, 20.dp); Spacer(Modifier.width(6.dp)); Words("It can change files and run commands.", Type.second.copy(fontWeight = FontWeight.SemiBold), look.amber) }
    else Words("It can read files, not change them.", Type.second, look.second)
}

// Not announced by TalkBack, because it changes every second.
@Composable
private fun Elapsed(item: Item) {
    var now by remember { mutableLongStateOf(android.os.SystemClock.elapsedRealtime()) }
    LaunchedEffect(Unit) { while (true) { delay(1000); now = android.os.SystemClock.elapsedRealtime() } }
    val seconds = ((now - item.started) / 1000).coerceAtLeast(0)
    Words((if (seconds < 60) "$seconds s" else "${seconds / 60} min ${seconds % 60} s") + ", in ${item.folder}", Type.second, look.second, Modifier.padding(top = 4.dp))
}
