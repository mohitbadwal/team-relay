package io.teamrelay.phone

import android.content.Context
import android.os.SystemClock
import android.widget.Toast
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.IOException
import java.time.Duration
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject

data class Person(val name: String, val pet: Pet)

enum class State { Asks, Later, Queued, Sending, Unsure, Working, Stopping, Done, Stopped, Declined, Replied, Waiting, Answered, Gone }

data class Item(
    val id: String, val person: Person, val title: String, val text: String, val age: String, val state: State = State.Asks,
    val message: Boolean = false, val project: String = "", val facts: List<Pair<String, String>> = emptyList(),
    val folder: String = "", val agent: String = "Claude Code", val changes: Boolean = true,
    val steps: List<Step> = emptyList(), val answer: String = "", val took: String = "", val unread: Boolean = false,
    val whole: Boolean = true, val loading: Boolean = false, val note: String = "", val remind: String = "", val started: Long = 0,
    val screen: Boolean = false, val error: String = "", val missing: Boolean = false, val once: Boolean = true, val stops: Boolean = false, val hash: String = "", val seen: String = "", // What the person saw, in the words that they sign to allow it.
)
data class Step(val text: String, val said: Boolean = false)

data class Away(val title: String, val detail: String, val since: String? = null)

// What a pairing shows.
data class Pairing(val number: String = "", val problem: String = "")

// The Mac is the source of all of it: the phone decides nothing by itself.
class Relay(private val context: Context, private val scope: CoroutineScope) {
    private val store = context.getSharedPreferences("phone", Context.MODE_PRIVATE)
    var me by mutableStateOf(Person("You", petFor("You")))
    val items = mutableStateListOf<Item>()
    var mac by mutableStateOf(store.getString("mac", null) ?: "Your Mac")
    var away by mutableStateOf<Away?>(null)
    var known by mutableStateOf(false) // The Mac said what there is.
    var paused by mutableStateOf<String?>(null)
    var paired by mutableStateOf(MacAddress.load(context) != null)
    var pairing by mutableStateOf<Pairing?>(null)
    var open by mutableStateOf<String?>(null)
    var undo by mutableStateOf<String?>(null) // A request that was just declined.
    var notify by mutableStateOf(store.getBoolean("notify", true)); private set
    val problems = mutableStateMapOf<String, String>() // Why an Allow did not go through.
    val drafts = mutableStateMapOf<String, String>()
    var visible = false; private set
    var demo = false

    private val reminders = store.getStringSet("reminders", emptySet())!!.mapNotNull { it.split(" ").takeIf { p -> p.size == 2 }?.let { (id, at) -> id to at.toLong() } }.toMap().toMutableMap()
    private val told = store.getStringSet("told", emptySet())!!.toMutableSet()
    private val choosing = mutableMapOf<String, State>() // Until the Mac shows what came of it.
    private val texts = mutableMapOf<String, String>() // Whole requests.
    private val answers = mutableMapOf<String, String>()
    private val allowing = mutableSetOf<String>() // Of those, where a lost connection leaves it open what came of it.
    private val loading = mutableSetOf<String>()
    private val declining = mutableMapOf<String, Job>()
    private var last: JSONObject? = null
    private var lastSeen: String? = null

    @Volatile private var link: MacLink? = null
    private val asked = ConcurrentHashMap<Long, CompletableDeferred<JSONObject>>()
    private val number = AtomicLong()
    private val wake = Channel<Unit>(Channel.CONFLATED)
    private var connection: Job? = null
    private var joining: Job? = null

    // --- The connection

    private val wanted get() = paired && !demo && (visible || notify)

    fun start() {
        if (!wanted || connection?.isActive == true) return
        val address = MacAddress.load(context) ?: return
        connection = scope.launch {
            var wait = 1L
            while (isActive && wanted) {
                val why = withContext(Dispatchers.IO) { runCatching { serve(address) { wait = 1 } }.exceptionOrNull() }
                lost(why)
                withTimeoutOrNull(wait * 1000) { wake.receive() }?.let { wait = 1 }
                wait = (wait * 2).coerceAtMost(if (visible) 8 else 60)
            }
        }
    }

    // Blocks as long as it lasts.
    private suspend fun serve(address: MacAddress, up: () -> Unit) {
        val link = MacLink(address); this.link = link
        link.use {
            if (!wanted) return
            var first = true
            while (true) {
                val message = link.read()
                if (message.has("removed")) { withContext(Dispatchers.Main) { forget("${mac} removed this phone.") }; return }
                message.optJSONObject("state")?.let { state -> up(); val fresh = first; first = false; withContext(Dispatchers.Main) { if (fresh) { choosing.clear(); failed.clear(); if (!visible) scope.launch { runCatching { ask("away") } } }; show(state) } }
                    ?: asked.remove(message.optLong("id"))?.complete(message)
            }
        }
    }

    private fun lost(why: Throwable?) {
        link = null
        for (id in asked.keys) asked.remove(id)?.completeExceptionally(IOException("The connection to your Mac ended."))
        if (!paired || demo) return
        away = if (why is MacAway) Away("Your Mac is asleep or offline", if (known) "New requests arrive when it wakes." else "New requests arrive when it wakes. If you removed this phone there, disconnect it here too.", lastSeen)
            else if (!online(context)) Away("This phone is offline", "It connects again by itself.", lastSeen)
            else Away("Can’t reach your Mac", "Trying again. Check that it is awake and connected.", lastSeen)
        for (id in choosing.keys.toList()) if (choosing[id] == State.Sending) { if (id in allowing) choosing[id] = State.Unsure else choosing.remove(id) }
        draw(); if (!visible && notify) Notices.retry(context)
    }

    // After the screen turns on or the network changed, the old connection may be dead without saying so.
    fun check() {
        start(); wake.trySend(Unit)
        val before = link ?: return
        scope.launch { if (runCatching { ask("ping", seconds = 5) }.isFailure && link === before) before.close() }
    }

    fun seen(now: Boolean) {
        visible = now
        if (now) { check(); draw(); LinkService.update(context, this) }
        else for (id in declining.keys.toList()) { declining[id]?.cancel(); declined(id) } // No Undo any more.
        if (link != null) scope.launch { runCatching { ask(if (now) "back" else "away") } }
        if (!now && !notify) scope.launch { delay(3000); if (!visible && !notify) { connection?.cancel(); withContext(Dispatchers.IO) { link?.close() } } }
    }

    private suspend fun ask(what: String, id: String = "", seconds: Long = 25, more: JSONObject.() -> Unit = {}): JSONObject {
        val link = link ?: throw IOException("Your Mac is not connected.")
        val n = number.incrementAndGet(); val answer = CompletableDeferred<JSONObject>(); asked[n] = answer
        try {
            withContext(Dispatchers.IO) { link.write(JSONObject().put("id", n).put("do", what).put("request_id", id).apply(more)) }
            val got = withTimeoutOrNull(seconds * 1000) { answer.await() } ?: throw IOException("Your Mac did not answer.")
            if (got.has("error")) throw Refused(got.getString("error").replaceFirstChar { it.uppercase() })
            return got
        } finally { asked.remove(n) }
    }
    private class Refused(message: String) : Exception(message)

    // --- Pairing

    fun connect(code: String) {
        val address = MacAddress.from(code)
        if (address == null) { pairing = Pairing(problem = "This is not a code from Team Relay on your Mac."); return }
        joining?.cancel(); demo = false; if (paired) forget(null) // Its key goes, so the old connection ends here.
        pairing = Pairing()
        joining = scope.launch {
            try {
                withContext(Dispatchers.IO) { 
                    pair(address, { ensureActive(); it.save(context) }) { link, number -> joiningLink = link; if (!isActive) link.close(); ensureActive(); scope.launch { if (joiningLink === link) pairing = Pairing(number) } }
                }
                pairing = null; paired = true; known = false; away = null; items.clear(); told.clear(); start()
            } catch (e: Exception) {
                if (!isActive || e is CancellationException) return@launch
                pairing = Pairing(problem = when { e is MacAway -> "This code no longer works. Show a new one on your Mac."; pairing?.number?.isNotEmpty() == true && e is IOException && e.message?.contains("ended") == true -> "It was cancelled on your Mac."; else -> e.message ?: "It did not work. Try again." })
            } finally { joiningLink = null }
        }
    }
    @Volatile private var joiningLink: MacLink? = null
    fun stopPairing() { joining?.cancel(); val link = joiningLink; scope.launch(Dispatchers.IO) { link?.close() }; pairing = null }

    fun disconnect() { scope.launch { runCatching { ask("leave", seconds = 3) }; forget(null) } }
    private fun forget(why: String?) {
        paired = false; known = false; connection?.cancel(); val old = link; scope.launch(Dispatchers.IO) { old?.close() }
        MacAddress.forget(context); store.edit().clear().apply()
        items.clear(); texts.clear(); answers.clear(); reminders.clear(); told.clear(); choosing.clear(); drafts.clear(); last = null; open = null; away = null; paused = null; lastSeen = null
        pairing = why?.let { Pairing(problem = it) }; LinkService.update(context, this); Notices.clear(context)
    }

    // --- What the Mac shows

    private fun show(changed: JSONObject) {
        // Only what changed came.
        val state = (last ?: JSONObject()).also { all -> for (part in changed.keys()) all.put(part, changed.get(part)) }; last = state; known = true; away = null; lastSeen = clock(Instant.now())
        mac = state.optString("mac").ifEmpty { "Your Mac" }; store.edit().putString("mac", mac).apply()
        state.optJSONObject("pet")?.let { me = Person("You", petOf(it)) }
        paused = state.optJSONObject("pause")?.let { pause -> time(pause, "until")?.let { "until ${clock(it)}" } ?: "until you resume" }
        draw(); tell(); LinkService.update(context, this)
    }

    // Draws the last state again with what the person chose since.
    fun draw() {
        if (demo) return
        val state = last ?: return
        val requests = state.optJSONArray("requests").objects().map { request(it) }
        val activity = (state.optJSONArray("working").objects() + state.optJSONArray("activity").objects()).map { entry(it) }.filter { entry -> requests.none { it.id == entry.id } }
        choosing.keys.retainAll { id -> requests.any { it.id == id } || choosing[id] == State.Stopping && activity.any { it.id == id && (it.state == State.Stopping) } }
        val now = (requests + activity).distinctBy { it.id }
        if (items.toList() != now) { items.clear(); items.addAll(now) }
        item(open)?.let { load(it) }
    }

    private val certificate get() = MacAddress.load(context)?.certificate ?: ""
    private fun person(name: String) = Person(name.ifEmpty { "A teammate" }, last?.optJSONObject("pets")?.optJSONObject(name)?.let { petOf(it) } ?: petFor(name))

    private fun request(r: JSONObject): Item {
        val notice = r.getJSONObject("notice"); val id = notice.getString("request_id"); val screen = r.optBoolean("screen")
        val preview = notice.optString("prompt_preview"); val hash = notice.optString("prompt_sha256"); val whole = listOfNotNull(texts[id], preview).firstOrNull { matches(it, hash) } // The text that Allow is for, and no earlier one.
        val runtime = r.optString("runtime"); val folder = r.optString("work_dir"); val access = r.optString("access"); val name = notice.optString("requester_display_name")
        val at = reminders[id]
        val state = if (r.optString("saved_approval") == "queued") State.Queued else choosing[id] ?: when {
            id in declining -> State.Declined
            at != null && at > System.currentTimeMillis() -> State.Later
            else -> State.Asks
        }
        val access2 = notice.optJSONArray("requested_access").objects().joinToString(", ") { it.optString("workspace_alias") + if (access == "read_only" || it.optString("mode") == "read_only") " (read)" else " (change)" }
        val more = listOf("Asks for" to access2, "Continues" to if (r.optBoolean("continues")) "An earlier conversation. Your agent knows what was said in it." else "").filter { it.second.isNotEmpty() }
        return Item(id, person(name), if (screen) "Wants to show you a screen" else notice.optString("title").ifEmpty { preview.lineSequence().first().take(120) }, whole ?: preview, age(time(notice, "created_at")), state,
            message = notice.optBoolean("requires_person"), project = project(notice), facts = facts(notice) + more, folder = short(folder), agent = agent(runtime), changes = access != "read_only",
            whole = screen || whole != null, hash = hash, loading = id in loading, missing = "request $id" in failed, remind = at?.let { "at ${clock(Instant.ofEpochMilli(it))}" } ?: "", screen = screen,
            note = if (state == State.Queued) "Starts by itself when your agent is free" else "",
            seen = allowText(certificate, id, r.optString("seen")))
    }

    private fun entry(e: JSONObject): Item {
        val id = e.getString("request_id"); val sent = e.optBoolean("sent"); val status = e.optString("status"); val error = e.optString("error")
        val started = time(e, "started_at"); val finished = time(e, "finished_at"); val name = e.optString(if (sent) "recipient" else "requester").ifEmpty { "A teammate" }
        val state = when (status) {
            "completed" -> if (sent) State.Answered else if (e.optBoolean("answered_by_person")) State.Replied else State.Done
            "rejected" -> if (sent) State.Gone else State.Declined
            "failed" -> if (!sent && error == "Stopped before it finished.") State.Stopped else State.Gone // As in sent.go.
            "cancelled", "expired" -> State.Gone
            "accepted" -> if (sent) State.Waiting else State.Queued
            else -> if (sent) State.Waiting else if (choosing[id] == State.Stopping) State.Stopping else State.Working
        }
        val note = when {
            state == State.Waiting && status == "running" -> "$name’s agent is working on it"
            state == State.Queued -> "Starts by itself when your agent is free"
            state != State.Gone -> ""
            status == "rejected" -> "$name declined"
            status == "cancelled" -> if (sent) "You cancelled it" else "$name cancelled it"
            status == "expired" -> if (sent) "$name did not answer in time" else "It expired before you answered"
            sent -> "$name’s agent could not finish"
            else -> "Your agent could not finish"
        }
        return Item(id, person(name), e.optString("title").ifEmpty { "A request" }, texts[id] ?: "", age(finished ?: started), state, project = project(e), facts = facts(e), folder = short(e.optString("work_dir")), agent = agent(e.optString("runtime")),
            steps = e.optJSONArray("steps").objects().map { Step(it.optString("text"), it.optBoolean("said")) }, answer = answers[id] ?: "", took = if (started != null && finished != null) length(Duration.between(started, finished)) else "", unread = e.optBoolean("unread"),
            loading = e.optBoolean("has_answer") && answers[id] == null && "answer $id" !in failed, missing = answers[id] == null && "answer $id" in failed, once = e.optString("approval") == "ask_always", stops = !sent, note = note, started = SystemClock.elapsedRealtime() - (started?.let { Duration.between(it, Instant.now()).toMillis() } ?: 0), error = error)
    }

    // The long texts come only for what is open.
    private fun load(item: Item) {
        val id = item.id; if (away != null || id in loading) return
        val asks = item.state == State.Asks || item.state == State.Later
        if (asks && !item.whole) fetch(id, "request") { got -> texts[id] = got.getJSONObject("value").getString("prompt").also { check(matches(it, item.hash)) } }
        else if (item.loading && item.answer.isEmpty()) fetch(id, "answer") { got -> answers[id] = got.optString("value") }
        if (item.unread && visible && !item.loading && !item.missing) scope.launch { runCatching { ask("read", id) } }
    }
    private val failed = mutableSetOf<String>()
    private fun fetch(id: String, what: String, keep: (JSONObject) -> Unit) {
        if ("$what $id" in failed) return
        loading += id
        scope.launch { if (runCatching { keep(ask(what, id)) }.isFailure) failed += "$what $id"; loading -= id; draw() }
        scope.launch { draw() }
    }
    fun again(id: String) { retry(id); draw() }
    private fun retry(id: String) { failed -= "request $id"; failed -= "answer $id" }

    fun item(id: String?) = items.firstOrNull { it.id == id }
    fun next(after: String) = items.firstOrNull { it.state == State.Asks && it.id != after }

    // --- What the person does

    private fun choose(id: String, state: State?) { if (state == null) choosing.remove(id) else choosing[id] = state; if (demo) { val at = items.indexOfFirst { it.id == id }; if (at >= 0 && state != null) items[at] = items[at].copy(state = state) }; draw() }
    private fun say(text: String?) = Toast.makeText(context, text ?: "It did not work. Try again.", Toast.LENGTH_LONG).show()

    // Shows `state` until the Mac says what came of it.
    private fun act(what: String, id: String, state: State?, more: JSONObject.() -> Unit = {}, failed: (String) -> Unit = { say(it) }, done: () -> Unit = {}) {
        if (demo) { choose(id, state); return }
        choose(id, state)
        scope.launch {
            try {
                ask(what, id, more = more); done()
                if (state != null) { delay(5000); if (choosing[id] == state) choose(id, null) }
            } catch (e: Refused) { choose(id, null); failed(e.message!!) }
            catch (e: IOException) { if (link == null && id in allowing) choose(id, State.Unsure) else { choose(id, null); failed(e.message ?: "") } }
            finally { if (choosing[id] != State.Unsure) allowing -= id }
        }
    }

    // Only for what the person read: a request that changed since has to be read again.
    fun allow(read: Item, signature: ByteArray) {
        problems.remove(read.id)
        if (item(read.id)?.let { it.seen == read.seen && (it.state == State.Asks || it.state == State.Later) } != true) { problems[read.id] = "This request changed. Read it again."; return }
        allowing += read.id; act("allow", read.id, State.Sending, { put("signature", android.util.Base64.encodeToString(signature, android.util.Base64.NO_WRAP)) }, { problems[read.id] = it }) { forgetReminder(read.id) }
    }
    fun stop(id: String) = act("stop", id, State.Stopping)
    fun reply(id: String, text: String) = act("reply", id, State.Sending, { put("text", text) }) { drafts.remove(id); forgetReminder(id) }
    fun pause(minutes: Int) { if (demo) paused = "until you resume" else act("pause", "", null, { put("minutes", minutes) }) }
    fun resume() { if (demo) paused = null else act("resume", "", null) }

    // Sent only after the time to undo, so an app that dies leaves the request open.
    fun decline(id: String) {
        open = null; undo = id
        declining[id] = scope.launch { delay(5000); declined(id) }; if (demo) choose(id, State.Declined) else draw()
    }
    private fun declined(id: String) { declining.remove(id); if (undo == id) undo = null; act("decline", id, State.Declined) { forgetReminder(id) } }
    fun show(id: String) { undo?.let { declining[it]?.cancel(); declined(it) }; open = id; retry(id); item(id)?.let { load(it) }; Notices.cancel(context, id) } // No Undo over the buttons of the next one.
    fun undoDecline() { val id = undo ?: return; declining.remove(id)?.cancel(); undo = null; if (demo) choose(id, State.Asks) else draw() }

    fun later(item: Item, minutes: Long) {
        val at = System.currentTimeMillis() + minutes * 60_000
        reminders[item.id] = at; keepReminders(); Notices.remind(context, item, at); Notices.cancel(context, item.id); open = null; draw()
    }
    private fun forgetReminder(id: String) { if (reminders.remove(id) != null) keepReminders(); Notices.cancel(context, id) }
    private fun keepReminders() = store.edit().putStringSet("reminders", reminders.map { (id, at) -> "$id $at" }.toSet()).apply()

    fun notify(on: Boolean) { notify = on; store.edit().putBoolean("notify", on).apply(); LinkService.update(context, this); start() }

    // Tells of each request and answer once, and not while the person looks at the app.
    private fun tell() {
        val waiting = items.filter { it.state == State.Asks || it.state == State.Answered && it.unread }
        for (item in waiting) if (told.add(item.id) && !visible && notify) Notices.tell(context, item)
        for (id in told.toList()) if (waiting.none { it.id == id }) Notices.cancel(context, id)
        told.retainAll { id -> items.any { it.id == id } }
        store.edit().putStringSet("told", told.toSet()).apply()
    }
}

fun matches(text: String, hash: String) = sha256(text.toByteArray()).hex().equals(hash, ignoreCase = true)

// The same text as in allowText in phone_view.go.
fun allowText(mac: String, id: String, seen: String) = listOf("team-relay allow once", mac, id, seen).joinToString("\n")

private fun JSONArray?.objects() = this?.let { list -> (0 until list.length()).mapNotNull { list.optJSONObject(it) } } ?: emptyList()
private fun time(value: JSONObject, name: String) = value.optString(name).takeIf { it.isNotEmpty() }?.let { runCatching { Instant.parse(it) }.getOrNull() }
private fun clock(at: Instant) = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withZone(ZoneId.systemDefault()).format(at)
private fun age(at: Instant?): String {
    val minutes = Duration.between(at ?: return "", Instant.now()).toMinutes(); val day = at.atZone(ZoneId.systemDefault()).toLocalDate(); val today = java.time.LocalDate.now()
    return when { minutes < 1 -> "just now"; minutes < 60 -> "$minutes min ago"; day == today -> if (minutes < 120) "1 hour ago" else "${minutes / 60} hours ago"; day == today.minusDays(1) -> "yesterday"; else -> DateTimeFormatter.ofPattern("d MMM").format(day) }
}
private fun length(time: Duration) = when (val s = time.seconds) { 1L -> "1 second"; in 0..59 -> "$s seconds"; in 60..119 -> "1 minute"; else -> "${s / 60} minutes" }
private fun short(folder: String) = folder.replace(Regex("^/Users/[^/]+"), "~")
private fun agent(runtime: String) = when (runtime) { "claude-code", "" -> "Claude Code"; "codex" -> "Codex"; else -> runtime }
private fun project(value: JSONObject) = value.optJSONObject("context")?.optString("project")?.substringAfterLast('/') ?: ""
private fun facts(value: JSONObject): List<Pair<String, String>> {
    val about = value.optJSONObject("context") ?: JSONObject()
    return listOf("Project" to about.optString("project"), "Branch" to about.optString("branch"), "About" to about.optString("about"), "Sent from" to about.optString("app"), "Files" to value.optJSONArray("attachments").objects().joinToString(", ") { it.optString("name") }).filter { it.second.isNotEmpty() }
}

private fun petOf(look: JSONObject) = Pet(look.optString("animal"), look.optString("marking"), look.optString("wears"), look.optInt("color"), look.optInt("accent"))
// Someone whose Team Relay has no pet yet, or who turned it off, still keeps one look here.
private fun petFor(name: String): Pet {
    val n = name.fold(7) { sum, c -> sum * 31 + c.code } and 0x7fffffff
    return Pet(listOf("cat", "fox", "bunny", "bear", "owl", "frog")[n % 6], "none", listOf("scarf", "bow", "cap", "glasses", "flower", "bandana")[n / 7 % 6], n / 11 % 360, n / 13 % 360)
}
