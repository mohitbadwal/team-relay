package io.teamrelay.phone

import android.content.Intent
import android.os.SystemClock

// Made-up requests to look at the screens, in debug builds only:
// am start -n io.teamrelay.phone/.MainActivity --es scene home
fun scene(relay: Relay, intent: Intent): Boolean {
    intent.getStringExtra("pair")?.let { relay.connect(it); return true } // In place of the camera.
    Sample.fill(relay, intent.getStringExtra("scene") ?: return false); return true
}

object Sample {
    val noor = Person("Noor", Pet("bear", "none", "glasses", 28, 215))
    val ravi = Person("Ravi", Pet("frog", "none", "bandana", 145, 275))
    val kim = Person("Kim", Pet("cat", "none", "flower", 58, 215))
    val asha = Person("Asha", Pet("bunny", "spots", "bow", 335, 200))
    val steps = listOf("I’ll look for the code that sends a request again.", "Grep \"retry\" internal/client", "Read internal/client/client.go", "go test ./internal/client -run Retry", "The client sends it again with the same key, so it runs once.").map { Step(it, it.endsWith(".")) }
    const val answer = "Yes, it is sent again, and it still runs only once.\n\n`sendWithRetry` in `internal/client/client.go` decides it. It tries up to three times when the connection drops before an answer.\n\n```\nkey := request.IdempotencyKey\nfor try := 0; try < 3; try++ {\n    resp, err := c.post(ctx, key, body)\n```\n\nThe server keeps the key, so a repeat gets the first result."
    private val long = "If the server drops the connection after I send, does my Mac send the request again?\n\nI looked at the client and could not tell. Please check the retry code and say which function decides it."
    val ask = Item("a", noor, "Does a dropped connection resend a request?", long, "2 min ago", project = "team-relay",
        facts = listOf("Project" to "github.com/mohitbadwal/team-relay", "Branch" to "main", "About" to "PR #33", "Sent from" to "Claude Code in Terminal", "Files" to "client.go"), folder = "~/Developer/work/team-relay")
    val tall = ask.copy(id = "l", title = "Move the release notes into the new layout", text = (1..7).joinToString("\n\n") { "$it. " + listOf("Take the notes of the last three releases and sort the changes by what people notice first.", "Keep the links to the pull requests. Where a link is missing, look it up and add it.", "Delete the old page when the new one is complete, and change every link that points to it.")[it % 3] }, age = "6 min ago")
    val message = Item("m", ravi, "Can you sign off the release?", "The build is ready and the checks are green. I need your OK before I publish it at 4.", "12 min ago", message = true, folder = "~/Developer/work/team-relay")
    val waiting = Item("w", noor, "Is the UAT login fixed?", "Is the UAT login fixed?", "20 min ago", State.Waiting)
    val answered = Item("r", noor, "Which git branch are you on?", "Which git branch are you on, and is it pushed?", "1 hour ago", State.Answered, unread = true, answer = "`feat/answer-while-working`, and it is pushed.\n\nThe last commit is from 10:12. Nothing is uncommitted.")
    val earlier = Item("e", asha, "Why is the export so slow?", "Why is the export so slow?", "Yesterday", State.Done, took = "4 minutes", answer = "It reads every row twice. Reading once cuts it from 40 seconds to 6.")
    val working get() = ask.copy(stops = true, state = State.Working, steps = steps.take(4), started = SystemClock.elapsedRealtime() - 38_000)

    fun fill(relay: Relay, scene: String) = with(relay) {
        demo = true; known = true; mac = "Laptop"; me = Person("You", Pet("fox", "spots", "cap", 215, 20))
        items.clear(); drafts.clear(); open = null; away = null; paused = null; paired = true; undo = null
        val rest = listOf(waiting, answered, earlier)
        when (scene) {
            "empty" -> items += rest.drop(1).map { it.copy(unread = false) }
            "working" -> { items += listOf(working, message) + rest; open = "a" }
            "home-working" -> items += listOf(working, message) + rest
            "done" -> { items += listOf(ask.copy(state = State.Done, steps = steps, took = "2 minutes", answer = answer), message) + rest; open = "a" }
            "unsure" -> { items += listOf(ask.copy(state = State.Unsure), message) + rest; open = "a" }
            "answer" -> { items += listOf(message, ask) + rest; open = "r" }
            "long" -> { items += listOf(tall, message) + rest; open = "l" }
            "changed" -> { items += listOf(tall.copy(facts = tall.facts + ("Continues" to "An earlier conversation. Your agent knows what was said in it."), seen = "changed"), message) + rest; open = "l" } // After "long".
            "message" -> { items += listOf(message, ask) + rest; open = "m" }
            "request" -> { items += listOf(message, ask) + rest; open = "a" }
            "readonly" -> { items += listOf(ask.copy(changes = false), message) + rest; open = "a" }
            "asleep" -> { items += listOf(message, ask) + rest; away = Away("Your Mac is asleep or offline", "New requests arrive when it wakes.", "12:41") }
            "request-asleep" -> { items += listOf(message, ask) + rest; away = Away("Your Mac is asleep or offline", "New requests arrive when it wakes.", "12:41"); open = "a" }
            "paused" -> { items += rest; paused = "until 2:30 PM" }
            "partial" -> { items += listOf(message, ask.copy(whole = false)) + rest; open = "a" }
            "expired" -> { items += listOf(message, ask.copy(state = State.Gone, note = "It expired before you answered.")) + rest; open = "a" }
            "on-mac" -> { items += listOf(message, ask.copy(state = State.Gone, note = "You already allowed this on your Mac.")) + rest; open = "a" }
            "yellow" -> items += listOf(message.copy(person = kim), ask) + rest
            "pair" -> paired = false
            else -> items += listOf(message, ask) + rest
        }
    }
}
