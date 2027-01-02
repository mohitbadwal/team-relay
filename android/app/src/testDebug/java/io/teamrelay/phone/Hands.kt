package io.teamrelay.phone

import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.junit4.ComposeTestRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue

const val CONTINUES = "An earlier conversation. Your agent knows what was said in it."
const val SMALL = "w360dp-h560dp-xhdpi" // The long request does not fit on it.

// What a person does and sees on the screen of a request.
class Hands(private val rule: ComposeTestRule) {
    fun sees(text: String) = rule.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty()
    fun canAllow() = rule.onAllNodesWithText("Allow once").fetchSemanticsNodes().any { SemanticsProperties.Disabled !in it.config }
    fun settle() { rule.waitForIdle(); rule.mainClock.advanceTimeBy(1500); rule.waitForIdle() } // More than until Allow is ready.

    fun readAll() {
        for (page in 1..20) if (sees("Read the rest")) { rule.onNodeWithText("Read the rest").performClick(); settle() }
        settle(); assertTrue("Allow is not ready after all was read", canAllow())
    }
    fun mustReadAgain() {
        assertFalse("Allow is ready for what was never in view", canAllow())
        assertTrue("nothing leads to the rest", sees("Read the rest"))
    }
    // Otherwise a test would say nothing.
    fun mustNotSeeAll(text: String) = rule.onNodeWithText(text).fetchSemanticsNode().let { assertTrue("all of it is in view", it.boundsInRoot.height < it.size.height) }
}
