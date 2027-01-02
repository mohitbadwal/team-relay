package io.teamrelay.phone

import android.app.KeyguardManager
import android.content.Intent
import android.content.res.Configuration
import androidx.compose.ui.test.junit4.v2.createEmptyComposeRule
import androidx.lifecycle.Lifecycle
import androidx.test.core.app.ActivityScenario
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

// The person reads a request, leaves the app and comes back. With the real MainActivity,
// which Android makes again when the phone was turned or became dark.
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = SMALL)
class BackgroundTest {
    @get:Rule val rule = createEmptyComposeRule()
    private val hands = Hands(rule)
    private val app = ApplicationProvider.getApplicationContext<PhoneApp>()

    private fun leave(madeAgain: Boolean = true, meanwhile: (ActivityScenario<MainActivity>) -> Unit, back: (Configuration) -> Unit) {
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceSecure(true)
        ActivityScenario.launch<MainActivity>(Intent(app, MainActivity::class.java).putExtra("scene", "long")).use { screen ->
            hands.settle(); assertFalse("Allow is ready before anything was read", hands.canAllow()); hands.readAll()
            var before: MainActivity? = null; screen.onActivity { before = it }
            screen.moveToState(Lifecycle.State.CREATED); meanwhile(screen); screen.moveToState(Lifecycle.State.RESUMED); hands.settle()
            var now: Configuration? = null; screen.onActivity { now = it.resources.configuration; if (madeAgain) assertNotEquals(before, it) else assertEquals(before, it) }
            back(now!!)
        }
    }
    private fun change() = Sample.fill(app.relay, "changed")
    private fun mustReadAgain() { hands.mustNotSeeAll(CONTINUES); hands.mustReadAgain(); hands.readAll() }

    @Test fun changed() = leave(madeAgain = false, { change() }) { mustReadAgain() }
    @Test fun changedAndMadeAgain() = leave(meanwhile = { change(); it.recreate() }) { mustReadAgain() }
    @Test fun changedAndDark() = leave(meanwhile = { change(); RuntimeEnvironment.setQualifiers("+night") }) { assertEquals(Configuration.UI_MODE_NIGHT_YES, it.uiMode and Configuration.UI_MODE_NIGHT_MASK); mustReadAgain() }
    @Test fun changedAndTurned() = leave(meanwhile = {
        change(); app.relay.items[0] = app.relay.items[0].let { it.copy(facts = it.facts.dropLast(1) + ("Files" to "a file\n".repeat(40)) + it.facts.last()) } // One line more is in view then.
        RuntimeEnvironment.setQualifiers("+land")
    }) { assertEquals(Configuration.ORIENTATION_LANDSCAPE, it.orientation); mustReadAgain() }
    @Test fun theSameIsNotReadTwice() = leave(meanwhile = { it.recreate() }) { assertTrue(hands.canAllow()) }
}
