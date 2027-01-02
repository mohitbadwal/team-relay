package io.teamrelay.phone

import android.app.AlarmManager
import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.PowerManager
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.launch

// One Relay for the screens, the service and reminders.
class PhoneApp : Application() {
    private val scope = MainScope()
    val relay by lazy { Relay(this, scope) }
    override fun onCreate() {
        super.onCreate(); Notices.channels(this); relay.start()
        getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) { scope.launch { relay.check() } }
        })
    }
}
val Context.relay get() = (applicationContext as PhoneApp).relay

fun online(context: Context) = context.getSystemService(ConnectivityManager::class.java).run { getNetworkCapabilities(activeNetwork)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true }

// Keeps the connection while the app is closed, so that a request can be announced.
// Android shows a silent notification for as long as it runs.
// ponytail: a push from the relay would save some battery; it needs a Firebase project.
class LinkService : Service() {
    override fun onBind(intent: Intent?) = null
    override fun onStartCommand(intent: Intent?, flags: Int, id: Int): Int {
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val notice = Notification.Builder(this, "link").setSmallIcon(R.drawable.notice).setContentTitle("Listening for requests to ${relay.mac}").setContentIntent(open).setOngoing(true).build()
        // Refused when Android restarts it in the background. It starts when the app is opened next.
        if (runCatching { if (Build.VERSION.SDK_INT >= 34) startForeground(1, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING) else startForeground(1, notice) }.isFailure) { stopSelf(); return START_NOT_STICKY }
        if (!wanted(relay)) { stopSelf(); return START_NOT_STICKY }
        started = true; running = true; relay.start(); return START_STICKY
    }
    override fun onDestroy() { started = false; running = false; super.onDestroy() }

    companion object {
        private var running = false // Or about to.
        private var started = false
        private fun wanted(relay: Relay) = relay.paired && relay.notify && !relay.demo
        fun update(context: Context, relay: Relay) {
            val wanted = wanted(relay); if (wanted == running) return
            val service = Intent(context, LinkService::class.java)
            // Android may refuse this from the background. It starts when the app is opened next.
            if (wanted) running = runCatching { context.startForegroundService(service) }.isSuccess else { if (started) context.stopService(service); running = false } // Android ends the app when it is stopped before it started; then it stops itself.
        }
    }
}

// After the phone or the app restarted, and when a reminder is due.
class Woken : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getStringExtra("id")
        if (id == null) { LinkService.update(context, context.relay); context.relay.check(); return }
        context.relay.draw()
        // It may have been answered on the Mac since.
        if (context.relay.items.isEmpty() || context.relay.item(id)?.state == State.Asks) Notices.show(context, id, intent.getStringExtra("name") ?: "", intent.getStringExtra("title") ?: "", null)
    }
}

// No Allow or Decline here: the folder and the access are not in view, and a pocket can press it.
object Notices {
    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)
    fun channels(context: Context) = manager(context).createNotificationChannels(listOf(
        NotificationChannel("asks", "Requests from teammates", NotificationManager.IMPORTANCE_HIGH), NotificationChannel("answers", "Answers to you", NotificationManager.IMPORTANCE_DEFAULT),
        NotificationChannel("link", "Connection to your Mac", NotificationManager.IMPORTANCE_MIN)))

    fun tell(context: Context, item: Item) = show(context, item.id, if (item.state == State.Answered) "${item.person.name} answered" else if (item.screen || item.message) "${item.person.name} wrote to you" else "${item.person.name} asks your agent", item.title, item.person.pet, item.state == State.Answered)

    fun show(context: Context, id: String, name: String, title: String, pet: Pet?, answer: Boolean = false) {
        val open = PendingIntent.getActivity(context, id.hashCode(), Intent(context, MainActivity::class.java).putExtra("open", id), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val channel = if (answer) "answers" else "asks"
        val hidden = Notification.Builder(context, channel).setSmallIcon(R.drawable.notice).setContentTitle(if (answer) "A teammate answered" else "A teammate is asking you").build()
        val notice = Notification.Builder(context, channel).setSmallIcon(R.drawable.notice).setContentTitle(name).setContentText(title).setContentIntent(open).setAutoCancel(true).setPublicVersion(hidden)
        if (pet != null) notice.setLargeIcon(petHead(pet, 192))
        manager(context).notify(id, 2, notice.build())
    }
    fun cancel(context: Context, id: String) = manager(context).cancel(id, 2)
    fun clear(context: Context) = manager(context).cancelAll()

    // ponytail: lost when the phone restarts before it is due; the request then shows under Needs you again.
    fun remind(context: Context, item: Item, at: Long) {
        val intent = Intent(context, Woken::class.java).putExtra("id", item.id).putExtra("name", "${item.person.name} still waits").putExtra("title", item.title)
        context.getSystemService(AlarmManager::class.java).setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, PendingIntent.getBroadcast(context, item.id.hashCode(), intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
    }

    // The app's own clock stands still while the phone sleeps.
    fun retry(context: Context) = context.getSystemService(AlarmManager::class.java).setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, android.os.SystemClock.elapsedRealtime() + 10 * 60_000,
        PendingIntent.getBroadcast(context, 0, Intent(context, Woken::class.java).setAction("retry"), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))

    // Without this, Android cuts the connection while the phone lies still.
    fun sleeps(context: Context) = !context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName)
}
