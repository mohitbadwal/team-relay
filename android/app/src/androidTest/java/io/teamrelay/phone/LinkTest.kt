package io.teamrelay.phone

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.IOException
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class LinkTest {
    @Test fun refusesCodesThatAreNotFromAMac() {
        val mac = "A".repeat(43); val secret = "s".repeat(43)
        assertNotNull(MacAddress.from("teamrelay://pair?relay=https%3A%2F%2Fr.example&secret=$secret&mac=$mac"))
        for (bad in listOf("https://r.example", "teamrelay://pair?relay=http%3A%2F%2Fr.example&secret=$secret&mac=$mac", "teamrelay://pair?relay=https%3A%2F%2Fr.example&secret=$secret&mac=AAAA", "teamrelay://pair?relay=https%3A%2F%2Fr.example&mac=$mac", "hello", "teamrelay:pair", "teamrelay://pair?relay=https%3A%2F%2F&secret=$secret&mac=$mac"))
            assertNull(bad, MacAddress.from(bad))
    }

    // Against a real Mac side: -e code <what its code says>, and confirm there.
    @Test fun pairsReadsAndRefusesAnotherMac() {
        val code = InstrumentationRegistry.getArguments().getString("code"); assumeTrue(code != null)
        val address = MacAddress.from(code!!)!!
        assertEquals("This is another Mac.", generateSequence<Throwable>(assertThrows(IOException::class.java) { MacLink(address.copy(certificate = "0".repeat(64))) }) { it.cause }.last().message)
        val own = retry { pair(address, { it.save(InstrumentationRegistry.getInstrumentation().targetContext) }) { _, number -> println("code $number") } }
        retry { MacLink(own) }.use { link ->
            val started = System.nanoTime()
            assertTrue(link.read().getJSONObject("state").getJSONArray("requests").length() > 0)
            link.write(JSONObject().put("id", 7).put("do", "ping"))
            val answer = link.read()
            assertEquals("pong", answer.getString("value")); assertEquals(7, answer.getInt("id"))
            println("state and answer in ${(System.nanoTime() - started) / 1_000_000} ms")
        }
    }

    private fun <T> retry(what: () -> T): T { // The Mac offers its next connection a moment later.
        repeat(20) { try { return what() } catch (_: MacAway) { Thread.sleep(250) } }
        return what()
    }
}
