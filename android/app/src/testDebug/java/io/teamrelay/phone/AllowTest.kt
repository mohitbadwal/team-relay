package io.teamrelay.phone

import android.app.Application
import android.content.ComponentName
import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.runtime.saveable.SaveableStateRegistry
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.MainScope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.ExternalResource
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

// Allow once is there only for what the person had on the screen. Without an emulator.
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE) // Measures text as a phone does.
@Config(sdk = [35], application = Application::class, qualifiers = SMALL) // A newer one needs Java 21.
class AllowTest {
    private val app get() = ApplicationProvider.getApplicationContext<Application>()
    // The empty screen that the next rule opens, so that the app itself does not need to have it.
    @get:Rule(order = 0) val empty = object : ExternalResource() { override fun before() { shadowOf(app.packageManager).addActivityIfNotPresent(ComponentName(app, ComponentActivity::class.java)) } }
    @get:Rule(order = 1) val rule = createComposeRule()
    private val hands = Hands(rule)
    private val relay by lazy { Relay(app, MainScope()).apply { demo = true; known = true } }
    private var item by mutableStateOf(Sample.tall.copy(seen = "one"))
    private val allowed = mutableListOf<String>()
    private var kept by mutableStateOf<SaveableStateRegistry?>(SaveableStateRegistry(null) { true }) // What Android keeps of a screen. None while it is away.

    private fun open() {
        rule.setContent { kept?.let { CompositionLocalProvider(LocalSaveableStateRegistry provides it) { Themed { ItemScreen(item, relay, { allowed += item.seen }, {}, {}, true, false, "", {}) } } } }
        rule.waitForIdle(); assertFalse("Allow is ready before anything was read", hands.canAllow())
    }
    private fun change(long: Boolean = false) { item = item.copy(seen = "two", facts = item.facts + (if (long) listOf("Files" to "a file\n".repeat(40)) else emptyList()) + ("Continues" to CONTINUES)) }
    private fun whileAway(what: () -> Unit) {
        val saved = rule.runOnIdle { kept!!.performSave() }; kept = null; rule.waitForIdle()
        what(); kept = SaveableStateRegistry(saved) { true }; hands.settle()
    }

    @Test fun aChangedRequestIsReadAgain() {
        open(); hands.readAll()
        change(long = true); rule.waitForIdle(); hands.mustReadAgain()
        hands.readAll(); rule.onNodeWithText("Allow once").performClick()
        assertEquals(listOf("two"), allowed)
    }

    @Test fun oneMoreLineIsEnough() {
        open(); hands.readAll()
        change(); hands.settle(); hands.mustNotSeeAll(CONTINUES); hands.mustReadAgain()
        hands.readAll()
    }

    // A tap that was meant to scroll must not land on it.
    @Test fun allowWaitsAgainAfterAChange() {
        open(); hands.readAll(); rule.mainClock.autoAdvance = false
        change(long = true); rule.waitForIdle(); repeat(5) { rule.mainClock.advanceTimeByFrame() }; hands.mustReadAgain()
        for (page in 1..20) if (hands.sees("Read the rest")) { rule.onNodeWithText("Read the rest").performClick(); for (frame in 1..100) if (hands.sees("Read the rest")) rule.mainClock.advanceTimeByFrame() }
        val end = rule.mainClock.currentTime
        while (!hands.canAllow() && rule.mainClock.currentTime < end + 2000) rule.mainClock.advanceTimeByFrame()
        val waited = rule.mainClock.currentTime - end; assertTrue("Allow was ready after $waited ms", waited in 550..800)
    }

    @Test fun changedWhileTheScreenWasAway() {
        open(); hands.readAll()
        whileAway {}; assertTrue("the same request has to be read twice", hands.canAllow())
        whileAway { change() }; hands.mustNotSeeAll(CONTINUES); hands.mustReadAgain()
    }

    @Test fun changedALotWhileTheScreenWasAway() {
        open(); hands.readAll()
        whileAway { change(long = true) }; hands.mustNotSeeAll(CONTINUES); hands.mustReadAgain()
    }

    @Test fun onlyTheTextOfTheHashIsWhole() {
        assertTrue(matches("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        for (text in listOf("", "é", "😀 x", "a\u0000b", "line\nline\u2028", "<b>&")) {
            val hash = sha256(text.toByteArray()).hex()
            assertTrue(matches(text, hash)); assertTrue(matches(text, hash.uppercase())); assertFalse(matches("$text ", hash)); assertFalse(matches(text, ""))
        }
    }
}
