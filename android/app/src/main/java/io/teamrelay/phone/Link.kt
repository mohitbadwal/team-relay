package io.teamrelay.phone

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.IOException
import java.math.BigInteger
import java.net.Socket
import java.nio.ByteBuffer
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Principal
import java.security.PrivateKey
import java.security.Signature
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLEngineResult.HandshakeStatus
import javax.net.ssl.SSLEngineResult.Status
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509ExtendedTrustManager
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONObject

// Where the Mac is and how to know it. The secret only finds it at the relay: what
// lets this phone in is a key that never leaves its hardware.
data class MacAddress(val relay: String, val secret: String, val certificate: String) {
    val link get() = sha256(secret.toByteArray()).hex()

    companion object {
        // From the code on the Mac's screen.
        fun from(code: String): MacAddress? {
            val uri = Uri.parse(code)
            if (uri.scheme != "teamrelay" || uri.host != "pair") return null
            val relay = uri.getQueryParameter("relay")?.trimEnd('/') ?: return null
            val secret = uri.getQueryParameter("secret") ?: return null
            val mac = runCatching { Base64.decode(uri.getQueryParameter("mac"), Base64.URL_SAFE) }.getOrNull() ?: return null
            // Android itself refuses plain HTTP, except to this device in a debug build.
            if (mac.size != 32 || relay.toHttpUrlOrNull() == null || secret.length < 40 || !relay.startsWith("https://") && !relay.startsWith("http://127.0.0.1:")) return null
            return MacAddress(relay, secret, mac.hex())
        }
        fun load(context: Context): MacAddress? = with(store(context)) { MacAddress(getString("relay", null) ?: return null, getString("secret", null) ?: return null, getString("certificate", null) ?: return null) }
        fun forget(context: Context) { store(context).edit().clear().commit(); PhoneKey.delete() }
        private fun store(context: Context) = context.getSharedPreferences("mac", Context.MODE_PRIVATE)
    }
    fun save(context: Context) = check(store(context).edit().putString("relay", relay).putString("secret", secret).putString("certificate", certificate).commit())
}

// The number that both screens show. The Mac computes it the same way, see phoneCode in phones.go.
fun pairingCode(mac: String, phone: String, link: String): String =
    BigInteger(1, sha256("team-relay phone code\n$mac\n$phone\n$link".toByteArray()).copyOf(8)).mod(BigInteger.valueOf(1_000_000)).toString().padStart(6, '0')

private fun sha256(data: ByteArray) = MessageDigest.getInstance("SHA-256").digest(data)
private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

// Says who this phone is. It is not what allows a request: that is another key, behind the fingerprint.
object PhoneKey {
    private const val NAME = "mac-link"
    private const val ALLOW = "allow"
    private val keys get() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    @Synchronized fun get(): KeyStore.PrivateKeyEntry {
        if (!keys.containsAlias(NAME)) KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").run {
            initialize(KeyGenParameterSpec.Builder(NAME, KeyProperties.PURPOSE_SIGN).setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256).build()) // TLS hashes by itself.
            generateKeyPair()
        }
        return keys.getEntry(NAME, null) as KeyStore.PrivateKeyEntry
    }
    val certificate get() = sha256(get().certificate.encoded).hex()
    fun delete() { keys.deleteEntry(NAME); keys.deleteEntry(ALLOW) }

    // Allows a request. Android uses it once for each fingerprint or PIN.
    fun newAllowKey(): ByteArray = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").run {
        initialize(KeyGenParameterSpec.Builder(ALLOW, KeyProperties.PURPOSE_SIGN).setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1")).setDigests(KeyProperties.DIGEST_SHA256)
            .setUserAuthenticationRequired(true).setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL).build())
        generateKeyPair().public.encoded
    }
    // Fails when the screen lock was removed since: then the phone has to be connected again.
    fun allowing(): Signature = Signature.getInstance("SHA256withECDSA").apply { initSign(keys.getKey(ALLOW, null) as PrivateKey) }
}

class MacAway : IOException("Your Mac is not connected.")

// Each ping wakes the radio. Relay.check looks at once when the person comes back.
private val http by lazy { OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).readTimeout(20, TimeUnit.SECONDS).pingInterval(2, TimeUnit.MINUTES).build() }

// One connection to the Mac: lines of JSON in TLS 1.3, in a WebSocket that the relay
// joins to the Mac's. Each side accepts only the exact certificate it knows. Blocking:
// one thread reads, any may write.
class MacLink(address: MacAddress) : Closeable {
    private val incoming = LinkedBlockingQueue<ByteString>() // An empty one is the end.
    @Volatile private var failure: IOException? = null
    private val socket: WebSocket
    private val engine: SSLEngine
    private var encrypted = ByteBuffer.allocate(64 shl 10).apply { flip() } // Ready to read, as is plain.
    private val plain: ByteBuffer
    private val line = ByteArrayOutputStream()

    init {
        val request = Request.Builder().url("${address.relay}/v1/phone-links/${address.link}/phone").header("Authorization", "Bearer ${address.secret}").build()
        socket = http.newWebSocket(request, object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) { if (bytes.size > 0) incoming.put(bytes) }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { webSocket.close(1000, null); end(IOException("Your Mac ended the connection.")) }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = end(if (response?.code == 404) MacAway() else IOException("The relay cannot be reached.", t))
        })
        engine = secure(address.certificate).createSSLEngine().apply { useClientMode = true; enabledProtocols = arrayOf("TLSv1.3") }
        plain = ByteBuffer.allocate(engine.session.applicationBufferSize + 1024).apply { flip() }
        try { handshake() } catch (e: Exception) { val why = failure ?: e as? IOException ?: IOException(e); close(); throw why }
    }

    private fun end(why: IOException) { if (failure == null) failure = why; incoming.put(ByteString.EMPTY) }

    private fun handshake() {
        engine.beginHandshake()
        val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(20)
        while (true) when (engine.handshakeStatus) {
            HandshakeStatus.NEED_WRAP -> wrap(ByteBuffer.allocate(0))
            HandshakeStatus.NEED_TASK -> while (true) engine.delegatedTask?.run() ?: break
            HandshakeStatus.FINISHED, HandshakeStatus.NOT_HANDSHAKING -> return
            else -> unwrap(until)
        }
    }

    private fun wrap(data: ByteBuffer) {
        val out = ByteBuffer.allocate(engine.session.packetBufferSize + 1024)
        do {
            out.clear()
            val result = engine.wrap(data, out)
            if (out.flip().hasRemaining() && !socket.send(out.toByteString())) throw failure ?: IOException("The connection to your Mac ended.")
            if (result.status == Status.CLOSED) throw failure ?: IOException("The connection to your Mac ended.")
        } while (data.hasRemaining())
    }

    // Adds to plain, which must be empty. Waits for the relay when there is no whole record yet.
    private fun unwrap(until: Long? = null) {
        plain.clear()
        val result = engine.unwrap(encrypted, plain)
        plain.flip()
        when (result.status) {
            Status.CLOSED -> throw IOException("Your Mac ended the connection.")
            Status.BUFFER_UNDERFLOW -> {
                val next = (if (until == null) incoming.take() else incoming.poll(until - System.nanoTime(), TimeUnit.NANOSECONDS)) ?: throw IOException("Your Mac did not answer.")
                if (next.size == 0) { incoming.put(next); throw failure ?: IOException("The connection to your Mac ended.") }
                encrypted = ByteBuffer.allocate(encrypted.remaining() + next.size).put(encrypted).put(next.asByteBuffer()).apply { flip() }
            }
            Status.BUFFER_OVERFLOW -> throw IOException("Your Mac sent too much at once.")
            else -> {}
        }
    }

    fun read(): JSONObject {
        while (true) {
            while (plain.hasRemaining()) {
                val byte = plain.get()
                if (byte == '\n'.code.toByte()) return JSONObject(line.toString("UTF-8")).also { line.reset() }
                line.write(byte.toInt())
                if (line.size() > 8 shl 20) throw IOException("Your Mac sent too much at once.")
            }
            unwrap()
        }
    }

    @Synchronized fun write(message: JSONObject) = wrap(ByteBuffer.wrap("$message\n".toByteArray()))

    override fun close() { end(IOException("Closed.")); if (!socket.close(1000, null)) socket.cancel() }
}

// Only one certificate each way, so no authority and no name has a say.
private fun secure(mac: String): SSLContext {
    val own = PhoneKey.get()
    val key = object : X509ExtendedKeyManager() {
        override fun chooseEngineClientAlias(types: Array<String>?, issuers: Array<Principal>?, engine: SSLEngine?) = "phone"
        override fun chooseClientAlias(types: Array<String>?, issuers: Array<Principal>?, socket: Socket?) = "phone"
        override fun getCertificateChain(alias: String?) = arrayOf(own.certificate as X509Certificate)
        override fun getPrivateKey(alias: String?): PrivateKey = own.privateKey
        override fun getClientAliases(type: String?, issuers: Array<Principal>?) = arrayOf("phone")
        override fun getServerAliases(type: String?, issuers: Array<Principal>?): Array<String>? = null
        override fun chooseServerAlias(type: String?, issuers: Array<Principal>?, socket: Socket?): String? = null
    }
    val trust = @SuppressLint("CustomX509TrustManager") object : X509ExtendedTrustManager() {
        private fun check(chain: Array<X509Certificate>?) { if (chain.isNullOrEmpty() || sha256(chain[0].encoded).hex() != mac) throw CertificateException("This is another Mac.") }
        override fun checkServerTrusted(chain: Array<X509Certificate>?, type: String?) = check(chain)
        override fun checkServerTrusted(chain: Array<X509Certificate>?, type: String?, socket: Socket?) = check(chain)
        override fun checkServerTrusted(chain: Array<X509Certificate>?, type: String?, engine: SSLEngine?) = check(chain)
        override fun checkClientTrusted(chain: Array<X509Certificate>?, type: String?) = throw CertificateException()
        override fun checkClientTrusted(chain: Array<X509Certificate>?, type: String?, socket: Socket?) = throw CertificateException()
        override fun checkClientTrusted(chain: Array<X509Certificate>?, type: String?, engine: SSLEngine?) = throw CertificateException()
        override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
    }
    return SSLContext.getInstance("TLSv1.3").apply { init(arrayOf(key), arrayOf(trust), null) }
}

// Blocks until the person confirmed this phone on the Mac. They compare the number
// meanwhile. The key is new each time: who knew it before could make another phone
// show the same number.
fun pair(code: MacAddress, save: (MacAddress) -> Unit, open: (MacLink, String) -> Unit): MacAddress {
    PhoneKey.delete()
    val allow = Base64.encodeToString(PhoneKey.newAllowKey(), Base64.NO_WRAP)
    return MacLink(code).use { link ->
        open(link, pairingCode(code.certificate, PhoneKey.certificate, code.link))
        link.write(JSONObject().put("id", 1).put("do", "pair").put("name", "${Build.MANUFACTURER} ${Build.MODEL}".replaceFirstChar { it.uppercase() }).put("key", allow))
        val answer = link.read()
        val secret = answer.optString("secret").ifEmpty { throw IOException(answer.optString("error").ifEmpty { "Your Mac did not add this phone." }) }
        val own = code.copy(secret = secret)
        save(own); link.write(JSONObject().put("id", 2).put("do", "paired")) // Without this the Mac forgets the phone again.
        own
    }
}
