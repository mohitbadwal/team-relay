package io.teamrelay.phone

import android.app.KeyguardManager
import android.Manifest
import android.annotation.SuppressLint
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.ui.semantics.Role
import androidx.compose.animation.*
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

class MainActivity : ComponentActivity() {
    private val relay by lazy { applicationContext.relay }
    private var sheet by mutableStateOf<String?>(null)
    private var confirming by mutableStateOf(false)
    private var locked by mutableStateOf(true) // Has a screen lock.
    private var sleeps by mutableStateOf(false)
    private var camera by mutableStateOf(false)
    private val askCamera = registerForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        camera = allowed
        if (!allowed) relay.pairing = Pairing(problem = "The camera is needed to scan the code. Allow it in your phone’s settings for Team Relay.")
    }
    private val askNotices = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}

    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved); enableEdgeToEdge(); if (saved == null) start(intent)
        setContent { Themed {
            LaunchedEffect(relay.paired) { if (relay.paired && !relay.demo && Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) askNotices.launch(Manifest.permission.POST_NOTIFICATIONS) }
            LaunchedEffect(Unit) { while (true) { delay(30_000); relay.draw() } } // How long ago.
            App(relay, sheet, { sheet = it }, locked, confirming, relay.problems[relay.open] ?: "", { startActivity(Intent(android.provider.Settings.ACTION_SECURITY_SETTINGS)) },
                if (sleeps && relay.notify && relay.known && !relay.demo) ::allowBackground else null, camera, { if (it) askCamera.launch(Manifest.permission.CAMERA) else camera = false }, ::confirm)
        } }
    }
    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); start(intent) }
    override fun onStart() { super.onStart(); relay.seen(true) }
    override fun onStop() { relay.seen(false); super.onStop() }
    override fun onResume() { super.onResume(); locked = getSystemService(KeyguardManager::class.java).isDeviceSecure; sleeps = Notices.sleeps(this) }
    private fun start(intent: Intent) {
        intent.getStringExtra("open")?.let { relay.show(it); return }
        if ((applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0 && scene(relay, intent)) sheet = intent.getStringExtra("sheet")
    }

    @SuppressLint("BatteryLife")
    private fun allowBackground() = startActivity(Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")))

    // The fingerprint unlocks the key for one signature, over what the person saw.
    private fun confirm(item: Item) {
        if (confirming) return // One prompt at a time.
        val signing = if (relay.demo) null else try { PhoneKey.allowing() } catch (e: Exception) { relay.problems[item.id] = "Your screen lock changed. Disconnect this phone in Settings, then connect it again."; return }
        confirming = true; relay.problems.remove(item.id)
        val prompt = BiometricPrompt.Builder(this).setTitle("Allow ${item.person.name}’s request once?").setSubtitle(item.folder).setAllowedAuthenticators(BIOMETRIC_STRONG or DEVICE_CREDENTIAL).build()
        val answer = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                confirming = false
                try { relay.allow(item, signing?.run { update(item.seen.toByteArray()); sign() } ?: ByteArray(0)) } catch (e: java.security.GeneralSecurityException) { relay.problems[item.id] = "It did not work. Try again." }
            }
            override fun onAuthenticationError(code: Int, message: CharSequence) {
                confirming = false
                relay.problems[item.id] = when (code) {
                    BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT, BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT_PERMANENT -> "Too many tries. Use your phone’s PIN."
                    BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED, BiometricPrompt.BIOMETRIC_ERROR_CANCELED -> ""
                    else -> message.toString()
                }
            }
        }
        if (signing == null) prompt.authenticate(CancellationSignal(), mainExecutor, answer) else prompt.authenticate(BiometricPrompt.CryptoObject(signing), CancellationSignal(), mainExecutor, answer)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun App(relay: Relay, sheet: String?, show: (String?) -> Unit, canConfirm: Boolean, confirming: Boolean, problem: String, settings: () -> Unit, quiet: (() -> Unit)?, camera: Boolean, scan: (Boolean) -> Unit, confirm: (Item) -> Unit) {
    if (!relay.paired) { Pair(relay, canConfirm, camera, scan, settings); return }
    Box(Modifier.fillMaxSize().background(look.page)) {
        AnimatedContent(relay.open, transitionSpec = {
            val way = if (targetState != null) 1 else -1
            (slideInHorizontally(tween(260)) { way * it / 5 } + fadeIn(tween(200))) togetherWith (slideOutHorizontally(tween(260)) { -way * it / 5 } + fadeOut(tween(120)))
        }, label = "screen") { id ->
            val item = relay.item(id)
            if (item == null) Home(relay, quiet, { show("pause") }, { show("settings") }) else ItemScreen(item, relay, { confirm(item) }, { show("reply") }, { show("stop") }, canConfirm, confirming, problem, settings)
        }
        BackHandler(relay.open != null) { relay.open = null }
        if (relay.open == null) relay.undo?.let { id -> Row(Modifier.align(Alignment.BottomCenter).windowInsetsPadding(WindowInsets.safeDrawing).padding(16.dp).fillMaxWidth().clip(RoundedCornerShape(18.dp)).background(look.text).padding(20.dp, 6.dp, 8.dp, 6.dp).semantics { liveRegion = LiveRegionMode.Polite }, verticalAlignment = Alignment.CenterVertically) {
            Words("Declined. ${relay.item(id)?.person?.name} will be told.", Type.second, look.page, Modifier.weight(1f))
            androidx.compose.material3.TextButton({ relay.undoDecline() }) { Words("Undo", Type.button, look.page) }
        } }
    }
    val item = relay.item(relay.open); val close = { show(null) }
    if (sheet == "pause" || sheet == "settings" || item != null && sheet in setOf("reply", "stop")) ModalBottomSheet(close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = look.raised, shape = RoundedCornerShape(topStart = 28.dp, topEnd = 28.dp)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp, 0.dp, 20.dp, 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            when (sheet) {
                "pause" -> {
                    Words("Pause requests", Type.card); Words("Teammates can’t send you requests. You can still ask them.", Type.body, look.second)
                    for ((name, until) in listOf("30 minutes" to 30, "1 hour" to 60, "Until I resume" to 0)) SideButton(name, Modifier.fillMaxWidth(), 56.dp) { relay.pause(until); close() }
                }
                "stop" -> {
                    Words("Stop your agent?", Type.card); Words("What it already did stays done.", Type.body, look.second)
                    MainButton("Stop") { relay.stop(item!!.id); close() }; SideButton("Keep working", Modifier.fillMaxWidth(), 56.dp, press = close)
                }
                "settings" -> {
                    Words("This phone", Type.card); Words("It answers for ${relay.mac}. You can remove it there too, under Settings, Phone.", Type.body, look.second)
                    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).toggleable(relay.notify, role = Role.Switch) { relay.notify(it) }.padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) { Words("Tell me when someone asks", Type.button); Words("Also when an answer arrives. Keeps a connection while the app is closed.", Type.second, look.second) }
                        Spacer(Modifier.width(16.dp)); Switch(relay.notify, null, colors = SwitchDefaults.colors(checkedTrackColor = look.text, checkedThumbColor = look.page))
                    }
                    SideButton("Disconnect this phone", Modifier.fillMaxWidth(), 56.dp) { relay.disconnect(); close() }
                }
                "reply" -> Reply(item!!, relay) { relay.reply(item.id, it); close() }
            }
        }
    }
}

@Composable
private fun Reply(item: Item, relay: Relay, send: (String) -> Unit) {
    val text = relay.drafts[item.id] ?: ""; val focus = remember { FocusRequester() }
    Words("Reply to ${item.person.name}", Type.card)
    BasicTextField(text, { relay.drafts[item.id] = it }, Modifier.fillMaxWidth().heightIn(min = 120.dp).clip(RoundedCornerShape(16.dp)).background(look.page).padding(16.dp).focusRequester(focus).semantics { contentDescription = "Your reply" }, textStyle = Type.body.copy(color = look.text), cursorBrush = SolidColor(look.text))
    Words("Your agent does not run. ${item.person.name} sees that you wrote this yourself.", Type.second, look.second)
    MainButton("Send reply", enabled = text.isNotBlank()) { send(text.trim()) }
    LaunchedEffect(Unit) { focus.requestFocus() }
}

@Composable
private fun Pair(relay: Relay, secure: Boolean, camera: Boolean, scan: (Boolean) -> Unit, settings: () -> Unit) {
    val now = relay.pairing; val scanning = camera && now == null
    BackHandler(scanning || now != null) { scan(false); relay.stopPairing() }
    Column(Modifier.fillMaxSize().background(look.page).windowInsetsPadding(WindowInsets.safeDrawing).padding(20.dp, 20.dp, 20.dp, 12.dp)) {
        if (scanning) {
            Words("Point at the code on your Mac", Type.screen); Spacer(Modifier.height(8.dp))
            Words("On your Mac, open Team Relay, Settings, Phone.", Type.body, look.second); Spacer(Modifier.height(20.dp))
            Scanner(Modifier.fillMaxWidth().weight(1f).clip(RoundedCornerShape(28.dp)).semantics { contentDescription = "Camera" }, { scan(false); relay.connect(it) }) { scan(false); relay.pairing = Pairing(problem = "The camera did not start. Close other apps that use it, then try again.") }
            Spacer(Modifier.height(16.dp)); SideButton("Cancel", Modifier.fillMaxWidth(), 56.dp) { scan(false) }
            return@Column
        }
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.Center) {
            Row(Modifier.fillMaxWidth().padding(bottom = 32.dp), Arrangement.Center, Alignment.Bottom) { PetView(Pet("bear", "none", "glasses", 28, 215), Modifier.width(88.dp), Holding.Note); PetView(Pet("fox", "spots", "cap", 215, 20), Modifier.width(120.dp)); PetView(Pet("bunny", "spots", "bow", 335, 200), Modifier.width(88.dp), Holding.Answer) }
            Column(Modifier.semantics { liveRegion = LiveRegionMode.Polite }) {
                if (now == null) {
                    Words("Connect your Mac", Type.screen); Spacer(Modifier.height(10.dp))
                    Words("Your agent works on your Mac. This phone lets you answer for it when you are away.", Type.body, look.second); Spacer(Modifier.height(16.dp))
                    Words(if (secure) "On your Mac, open Team Relay, Settings, Phone." else "First set a screen lock on this phone. It protects what you allow.", Type.body)
                } else if (now.problem.isNotEmpty()) {
                    Words("It is not connected", Type.screen); Spacer(Modifier.height(10.dp)); Words(now.problem, Type.body, look.second)
                } else if (now.number.isEmpty()) {
                    Words("Connecting to your Mac…", Type.screen)
                } else {
                    Words("Does your Mac show this number?", Type.screen); Spacer(Modifier.height(16.dp))
                    Words("${now.number.take(3)} ${now.number.drop(3)}", Type.screen.copy(fontSize = 44.sp, lineHeight = 52.sp, letterSpacing = 2.sp)); Spacer(Modifier.height(16.dp))
                    Words("If it is the same, confirm it on your Mac. This phone connects by itself then.", Type.body, look.second)
                }
            }
        }
        if (now != null && now.problem.isEmpty()) SideButton(if (now.number.isEmpty()) "Cancel" else "It’s a different number", Modifier.fillMaxWidth(), 56.dp) { relay.stopPairing() }
        else if (!secure) MainButton("Open settings", press = settings)
        else MainButton(if (now == null) "Scan the code" else "Try again") { relay.pairing = null; scan(true) }
    }
}
