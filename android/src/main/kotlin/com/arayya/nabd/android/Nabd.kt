package com.arayya.nabd.android

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessaging
import org.json.JSONObject
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import kotlin.coroutines.Continuation
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.coroutines.suspendCoroutine

/** A notification the person pressed (or one of its buttons), or one that arrived while the app was on screen. */
class NabdOpened internal constructor(m: Map<String, Any?>) {
    /** The Nabd message id (matches the dashboard and the server API). */
    val messageId: String = m["m"] as? String ?: ""
    /** The link to open: the button's own link when a button was pressed, else the message link. Check it first. */
    val url: String? = m["u"] as? String
    /** «Data for the app» from the message. */
    @Suppress("UNCHECKED_CAST")
    val data: Map<String, Any?>? = m["d"] as? Map<String, Any?>
    /** The id of the pressed button, or null when the notification itself was pressed (always null for onReceived). */
    val actionId: String? = m["action"] as? String

    override fun toString() = "NabdOpened($messageId, url: $url, action: $actionId, data: $data)"
}

enum class NabdPermission(val wire: String) {
    GRANTED("granted"), DENIED("denied"), NOT_ASKED("not_asked");

    internal companion object {
        fun of(s: String) = entries.firstOrNull { it.wire == s } ?: DENIED
    }
}

/**
 * Your Firebase project's public client settings, for an app without google-services.json (Firebase console → Project
 * settings → your Android app). With google-services.json, leave it out.
 */
data class NabdFirebaseOptions(val projectId: String, val appId: String, val apiKey: String, val senderId: String)

/** Nabd for Android. See README.md for the steps in your app. */
@SuppressLint("StaticFieldLeak") // holds the application context only
object Nabd {
    private const val TAG = "Nabd"
    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "nabd").apply { isDaemon = true } }
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var core: NabdCore? = null
    // the APPLICATION context only (never an activity): it lives as long as the process, so nothing leaks
    @SuppressLint("StaticFieldLeak")
    private lateinit var app: Context
    private val earlyOpens = mutableListOf<NabdOpened>()

    /**
     * Starts Nabd. Call once in your Application's onCreate, so a tap that started the app is not lost. Does not show
     * the permission prompt: call [promptForPermission] when it makes sense. [endpoint] must be https (http is
     * accepted in a debuggable build, for a Nabd on your own machine).
     */
    @JvmStatic
    @JvmOverloads
    fun start(
        context: Context,
        appId: String,
        endpoint: String = "https://push.trynabd.com",
        firebase: NabdFirebaseOptions? = null,
        showInForeground: Boolean = true,
        debugLog: Boolean = false,
    ) {
        if (core != null) return
        val ctx = context.applicationContext
        val debuggable = (ctx.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        require(endpoint.startsWith("https://") || (debuggable && endpoint.startsWith("http://"))) {
            "Nabd endpoint must be https"
        }
        app = ctx
        val store = NabdStore.of(ctx)
        store.set(NabdStore.APP_ID, appId)
        store.set(NabdStore.ENDPOINT, endpoint.trimEnd('/'))
        store.set(NabdStore.SHOW_FOREGROUND, if (showInForeground) "1" else "0")
        firebase?.let {
            store.set(
                NabdStore.FIREBASE,
                JSONObject(mapOf("projectId" to it.projectId, "appId" to it.appId, "apiKey" to it.apiKey, "senderId" to it.senderId)).toString(),
            )
        }
        val log: (String) -> Unit = if (debugLog) { m -> Log.d(TAG, m) } else { _ -> }
        val c = NabdCore(AndroidPhone(ctx), NabdApi(endpoint, appId), log = log, loginNeeded = { main.post { onLoginNeeded?.invoke() } })
        core = c
        (ctx as? Application)?.let {
            NabdForeground.install(it)
            it.registerActivityLifecycleCallbacks(Opens)
        }
        NabdNotifier.ensureDefaultChannel(ctx)
        worker.execute { c.start() }
        fetchToken(ctx)
    }

    /**
     * Shows the system prompt (Android 13+) when it can still be shown. Returns the answer. If [activity] goes away
     * while the prompt is up (rotation, theme change, finish), it returns the answer as it stands then; the real one
     * reaches Nabd with the next sync.
     */
    suspend fun promptForPermission(activity: ComponentActivity): NabdPermission {
        if (Build.VERSION.SDK_INT < 33 || permission == NabdPermission.GRANTED) return permission
        NabdStore.of(app).set(NabdStore.ASKED, "1")
        return suspendCoroutine { cont ->
            main.post {
                prompt?.let { finishPrompt(it) } // a second prompt while one is open: answer the first
                val p = PendingPrompt(activity, cont)
                p.launcher = activity.activityResultRegistry.register(
                    "nabd_permission",
                    ActivityResultContracts.RequestPermission(),
                ) { finishPrompt(p) }
                if (p.done) {
                    // a result kept for this key (from an activity that went away) answered at register: no dialog
                    p.launcher?.unregister()
                } else {
                    prompt = p
                    p.launcher?.launch(Manifest.permission.POST_NOTIFICATIONS)
                }
            }
        }
    }

    private class PendingPrompt(val activity: Activity, val cont: Continuation<NabdPermission>) {
        var launcher: ActivityResultLauncher<String>? = null
        var done = false
    }

    /** Main thread only. Answers the caller once and frees the registry key. */
    private var prompt: PendingPrompt? = null

    private fun finishPrompt(p: PendingPrompt) {
        if (p.done) return
        p.done = true
        p.launcher?.unregister()
        if (prompt === p) prompt = null
        sync()
        p.cont.resume(permission)
    }

    /** The current answer, without asking. */
    val permission: NabdPermission get() = NabdPermission.of(permissionOf(app))

    /**
     * Links this phone to your user. [identityToken] comes from YOUR server (docs: «Identity verification»). Call
     * after sign-in and on each app start while signed in. Throws [NabdException]: `identity_*` when Nabd refuses the
     * token, `not_registered` when the phone has no push token yet, `not_sent` when Nabd could not be reached.
     */
    suspend fun login(externalId: String, identityToken: String) = run { it.login(externalId, identityToken) }

    /** Unlinks the phone from the user (and clears its tags). Pushes to «everyone» still arrive. */
    suspend fun logout() = run { it.logout() }

    /** The user this phone is linked to, or null. */
    suspend fun linkedExternalId(): String? = run { it.linkedExternalId() }

    /** Tags for segments and filters (a null value removes the key). Kept and re-sent until Nabd has them. */
    suspend fun setTags(tags: Map<String, String?>) = run { it.setTags(tags) }

    /** The language of the pushes this phone gets: "ar" or "en" (default: the phone's language). */
    suspend fun setLanguage(lang: String) = run { it.setLanguage(lang) }

    /** The person's own switch inside your app's settings. */
    suspend fun setPushEnabled(on: Boolean) = run { it.setPushEnabled(on) }

    /** True when every tag change so far was accepted by Nabd and the device is registered. */
    suspend fun tagsSynced(): Boolean = run { it.tagsSynced() }

    /** True when Nabd can reach this phone now, linked to [externalId] (null = a guest phone). */
    suspend fun reachable(externalId: String?): Boolean = run { it.reachable(externalId) }

    /** This phone's Nabd device id (null until registered): for support and «Add as test device». */
    @JvmStatic
    val deviceId: String? get() = core?.deviceId

    /** Clears Nabd's badge count. */
    @JvmStatic
    fun clearBadge() {
        if (::app.isInitialized) NabdStore.of(app).set(NabdStore.BADGE, null)
    }

    /** A notification (or one of its buttons) was pressed. Main thread. A tap that started the app is kept until set. */
    @JvmStatic
    var onOpened: ((NabdOpened) -> Unit)? = null
        set(h) {
            field = h
            if (h != null && earlyOpens.isNotEmpty()) {
                val l = earlyOpens.toList()
                earlyOpens.clear()
                main.post { l.forEach(h) }
            }
        }

    /** A Nabd push that arrived while the app is on screen (shown or not). Main thread. */
    @JvmStatic
    var onReceived: ((NabdOpened) -> Unit)? = null

    /** Nabd needs a fresh login: get a new identity token from your server and call [login] again. Main thread. */
    @JvmStatic
    var onLoginNeeded: (() -> Unit)? = null

    /**
     * Opens a tap the SDK did not see itself: Nabd watches your activities from [start] on; call this only for an
     * activity that is not a ComponentActivity, from its onNewIntent. True when it was a Nabd tap.
     */
    @JvmStatic
    fun handleIntent(intent: Intent?): Boolean = if (::app.isInitialized) handleOpen(app, intent) else false

    /** For an app with its OWN FirebaseMessagingService: pass every message; true when it was a Nabd push. */
    @JvmStatic
    fun handleMessage(context: Context, data: Map<String, String>): Boolean {
        val raw = data["nabd"] ?: return false
        NabdNotifier.handle(context.applicationContext, raw)
        if (NabdForeground.isResumed()) received(raw)
        return true
    }

    /** For an app with its OWN FirebaseMessagingService: pass onNewToken here. */
    @JvmStatic
    fun handleNewToken(context: Context, token: String) = tokenChanged(context.applicationContext, token)

    // MARK: - internal

    private fun sync() {
        core?.let { c -> worker.execute { c.sync() } }
    }

    private suspend fun <T> run(f: (NabdCore) -> T): T {
        val c = core ?: throw NabdException(0, "not_started", "Call Nabd.start first.")
        return suspendCoroutine { cont ->
            worker.execute {
                try {
                    cont.resume(f(c))
                } catch (e: Throwable) {
                    cont.resumeWithException(e)
                }
            }
        }
    }

    private fun fetchToken(ctx: Context) {
        if (!NabdFirebase.ensure(ctx)) {
            Log.w(TAG, "Firebase is not set up: pass firebase to Nabd.start (or add google-services.json)")
            return
        }
        try {
            FirebaseMessaging.getInstance().token
                .addOnSuccessListener { t -> tokenChanged(ctx, t) }
                .addOnFailureListener { e -> Log.w(TAG, "No FCM token yet: ${e.message}") }
        } catch (e: Exception) {
            Log.w(TAG, "FCM is not available: ${e.message}")
        }
    }

    /** A new FCM token (from the service or the first fetch): kept, and the device is registered again. */
    internal fun tokenChanged(ctx: Context, token: String) {
        val store = NabdStore.of(ctx)
        if (store.get(NabdStore.TOKEN) == token) return
        store.set(NabdStore.TOKEN, token)
        sync()
    }

    /** A Nabd push that arrived while one of the app's screens is on. */
    internal fun received(raw: String) {
        val n = try { JSONObject(raw) } catch (_: Exception) { return }
        val got = mutableMapOf<String, Any?>("m" to n.optString("m"))
        n.optJSONObject("d")?.let { got["d"] = NabdApi.fromJson(it) }
        main.post { onReceived?.invoke(NabdOpened(got)) }
    }

    private fun handleOpen(ctx: Context, intent: Intent?): Boolean {
        val raw = intent?.getStringExtra(NabdNotifier.EXTRA_OPEN) ?: return false
        intent.removeExtra(NabdNotifier.EXTRA_OPEN) // not again when the activity is re-created
        val o = try { JSONObject(raw) } catch (_: Exception) { return false }
        // only opens from notifications Nabd posted, each once (not a forged intent, not a replay after process death)
        if (!NabdNotifier.consumeNonce(ctx, o.optString("k"))) return false
        // a button does not close its notification by itself
        NotificationManagerCompat.from(ctx).cancel(o.optString("ntag").ifEmpty { null }, o.optInt("nid"))
        val ref = o.optString("r")
        if (ref.isNotEmpty()) worker.execute { NabdNotifier.receipt(ctx, ref, "opened") }
        val open = mutableMapOf<String, Any?>("m" to o.optString("m"))
        o.optString("u").ifEmpty { null }?.let { open["u"] = it }
        o.optJSONObject("d")?.let { open["d"] = NabdApi.fromJson(it) }
        o.optString("action").ifEmpty { null }?.let { open["action"] = it }
        val ev = NabdOpened(open)
        main.post { onOpened?.invoke(ev) ?: earlyOpens.add(ev) }
        return true
    }

    internal fun permissionOf(ctx: Context): String {
        if (NotificationManagerCompat.from(ctx).areNotificationsEnabled()) return "granted"
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            NabdStore.of(ctx).get(NabdStore.ASKED) == null
        ) return "not_asked"
        return "denied"
    }

    /** Taps that open the app: the launch intent, and new intents while it runs; a sync when the app comes back. */
    private object Opens : Application.ActivityLifecycleCallbacks {
        private var started = 0

        override fun onActivityCreated(a: Activity, b: Bundle?) {
            handleOpen(a.applicationContext, a.intent)
            (a as? ComponentActivity)?.addOnNewIntentListener { handleOpen(a.applicationContext, it) }
        }

        override fun onActivityStarted(a: Activity) {
            // the person may have changed the permission in Settings: check again when the app comes back
            if (started++ == 0) sync()
        }

        override fun onActivityStopped(a: Activity) {
            if (--started < 0) started = 0
        }

        override fun onActivityResumed(a: Activity) {}
        override fun onActivityPaused(a: Activity) {}
        override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
        override fun onActivityDestroyed(a: Activity) {
            // the prompt's result would go to the next activity, with no callback: answer now
            prompt?.takeIf { it.activity === a }?.let { finishPrompt(it) }
        }
    }
}

/** The phone side for the core: device info, the store (keys prefixed "kv.") and the secret file. */
internal class AndroidPhone(private val ctx: Context) : NabdNative {
    private val store = NabdStore.of(ctx)

    override fun deviceInfo(): Map<String, Any?> = mapOf(
        "platform" to "android",
        "token" to store.get(NabdStore.TOKEN),
        "permission" to Nabd.permissionOf(ctx),
        "locale" to Locale.getDefault().toLanguageTag(),
        "timezone" to TimeZone.getDefault().id,
        "app_version" to appVersion(),
        "os_version" to Build.VERSION.RELEASE,
        "model" to "${Build.MANUFACTURER} ${Build.MODEL}",
    )

    private fun appVersion(): String = try {
        ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionName ?: ""
    } catch (_: Exception) {
        ""
    }

    override fun kvGet(key: String) = store.get("kv.$key")
    override fun kvSet(key: String, value: String?) = store.set("kv.$key", value)
    override fun secretGet() = store.secret()
    override fun secretSet(value: String?) = store.setSecret(value)
}
