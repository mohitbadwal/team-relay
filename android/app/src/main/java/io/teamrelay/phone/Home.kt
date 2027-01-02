package io.teamrelay.phone

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

@Composable
fun Home(relay: Relay, quiet: (() -> Unit)?, askPause: () -> Unit, settings: () -> Unit) {
    val asks = relay.items.filter { it.state == State.Asks }
    val working = relay.items.filter { it.state in setOf(State.Queued, State.Sending, State.Unsure, State.Working, State.Stopping) }
    val later = relay.items.filter { it.state == State.Later }
    val waiting = relay.items.filter { it.state == State.Waiting }
    val earlier = relay.items.filter { it.state in setOf(State.Done, State.Stopped, State.Answered, State.Replied, State.Declined, State.Gone) && it.id != relay.undo }
    LazyColumn(Modifier.fillMaxSize().background(look.page), contentPadding = WindowInsets.safeDrawing.add(WindowInsets(20.dp, 4.dp, 20.dp, 24.dp)).asPaddingValues()) {
        item("top") {
            Row(Modifier.fillMaxWidth().heightIn(min = 72.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Words(relay.mac, Type.card, lines = 1)
                    Words(if (relay.away != null) relay.away?.since?.let { "Last seen $it" } ?: "Not connected" else if (!relay.known) "Connecting…" else if (relay.paused != null) "Paused" else "Connected", Type.second, look.second)
                }
                if (relay.paused == null) SignButton(Sign.Pause, "Pause requests", enabled = relay.away == null && relay.known, press = askPause)
                Box(Modifier.size(52.dp).clip(CircleShape).clickable(role = Role.Button) { settings() }.semantics { contentDescription = "Settings" }, Alignment.Center) { PetView(relay.me.pet, Modifier.size(40.dp), head = true, asleep = relay.away != null || relay.paused != null) }
            }
        }
        relay.away?.let { item("away") { Spacer(Modifier.height(8.dp)); Note(it.title, it.detail) } }
        if (quiet != null && relay.away == null) item("quiet") { Spacer(Modifier.height(8.dp)); Note("Hear about requests when your phone is locked", "Android needs your OK to keep the connection.", "Allow", quiet) }
        relay.paused?.let { until -> item("paused") { Spacer(Modifier.height(8.dp)); Note("Paused $until", "Teammates can’t send you requests. You can still ask them.", "Resume") { relay.resume() } } }
        if (asks.isEmpty() && working.isEmpty() && later.isEmpty()) item("empty") {
            Column(Modifier.fillMaxWidth().padding(vertical = 48.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                PetView(relay.me.pet, Modifier.width(120.dp), asleep = relay.away != null || relay.paused != null)
                Spacer(Modifier.height(20.dp)); if (relay.known) Words(if (relay.paused != null) "You take no requests now" else "Nothing needs you", Type.card); if (relay.known && relay.paused == null) { Spacer(Modifier.height(4.dp)); Words("Requests from teammates appear here.", Type.second, look.second) }
            }
        }
        if (asks.isNotEmpty()) {
            item("needs") { Heading("Needs you") }
            items(asks, { it.id }) { Ask(it, Modifier.animateItem()) { relay.show(it.id) } }
        }
        fun rows(name: String, list: List<Item>) { if (list.isNotEmpty()) { item(name) { Heading(name) }; items(list, { it.id }) { Row(it, relay, Modifier.animateItem()) } } }
        rows("Working now", working); rows("Later", later); rows("Waiting", waiting); rows("Earlier", earlier)
    }
}

// Their pet stands on the edge of the card with the note.
@Composable
private fun Ask(item: Item, modifier: Modifier, press: () -> Unit) = Box(modifier.fillMaxWidth().padding(bottom = 12.dp)) {
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(24.dp)).background(look.tint(item.person.pet)).clickable(onClick = press).padding(20.dp)) {
        Words(item.title, Type.card, lines = 3, modifier = Modifier.padding(end = 76.dp))
        Spacer(Modifier.height(10.dp))
        Words(listOf(if (item.message && !item.screen) "Message from ${item.person.name}" else item.person.name, item.project, item.age).filter { it.isNotEmpty() }.joinToString(", "), Type.second, look.second, Modifier.padding(end = 76.dp))
    }
    PetView(item.person.pet, Modifier.align(Alignment.BottomEnd).offset(x = (-16).dp).width(76.dp), Holding.Note)
}

@Composable
private fun Row(item: Item, relay: Relay, modifier: Modifier) = Row(modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).clickable { relay.show(item.id) }.heightIn(min = 68.dp).padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
    PetView(item.person.pet, Modifier.size(34.dp), head = true); Spacer(Modifier.width(14.dp))
    val name = item.person.name; val lines = if (LocalDensity.current.fontScale > 1.3f) 2 else 1
    Column(Modifier.weight(1f)) {
        Words(item.title, if (item.unread) Type.body.copy(fontWeight = FontWeight.SemiBold) else Type.body, lines = lines)
        if (item.state == State.Working && item.steps.isNotEmpty()) Words(item.steps.last().text, Type.code.copy(fontSize = Type.label.fontSize), look.second, lines = 1)
        else Words(when (item.state) {
            State.Working -> "Your agent is working for $name"; State.Sending, State.Unsure -> "Checking if it started"; State.Stopping -> "Stopping"; State.Later -> "Reminds you ${item.remind}, $name still waits"
            State.Waiting -> item.note.ifEmpty { "For $name to allow it" }; State.Queued -> item.note; State.Answered -> "$name’s agent answered, ${item.age}"; State.Replied -> "You replied to $name"; State.Declined -> "You declined"; State.Stopped -> "You stopped it"
            State.Gone -> item.note
            else -> "Your agent answered $name, ${item.age}"
        }, Type.second, look.second, lines = lines)
    }
    if (item.unread) Box(Modifier.padding(start = 12.dp).size(10.dp).background(look.text, CircleShape).semantics { contentDescription = "New" })
}
