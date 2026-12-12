package com.arayya.nabd.reactnative

import android.os.Handler
import android.os.Looper
import androidx.activity.ComponentActivity
import com.arayya.nabd.android.Nabd
import com.arayya.nabd.android.NabdException
import com.arayya.nabd.android.NabdOpened
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReadableMap
import com.facebook.react.bridge.WritableMap
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

/** The React Native module (New Architecture TurboModule) over the nabd-android SDK. */
class NabdModule(context: ReactApplicationContext) : NativeNabdSpec(context) {
    private val main = Handler(Looper.getMainLooper())

    // kept so invalidate() removes only this module's handlers (a reload makes a new module)
    private val opened: (NabdOpened) -> Unit = { emit { emitOnOpened(payload(it)) } }
    private val received: (NabdOpened) -> Unit = { emit { emitOnReceived(payload(it)) } }
    private val loginNeeded: () -> Unit = { emit { emitOnLoginNeeded(Arguments.createMap()) } }

    init {
        main.post {
            Nabd.onReceived = received
            Nabd.onLoginNeeded = loginNeeded
        }
    }

    override fun invalidate() {
        main.post {
            if (Nabd.onOpened === opened) Nabd.onOpened = null // taps are kept again until the next listenOpened
            if (Nabd.onReceived === received) Nabd.onReceived = null
            if (Nabd.onLoginNeeded === loginNeeded) Nabd.onLoginNeeded = null
        }
        super.invalidate()
    }

    override fun listenOpened() {
        main.post { Nabd.onOpened = opened }
    }

    override fun stopListeningOpened() {
        main.post { if (Nabd.onOpened === opened) Nabd.onOpened = null } // taps are kept again
    }

    override fun promptForPermission(promise: Promise) {
        val activity = reactApplicationContext.currentActivity as? ComponentActivity
        if (activity == null) return permission(promise) // no screen to ask on: the answer as it stands
        launch(promise) { Nabd.promptForPermission(activity).wire }
    }

    override fun permission(promise: Promise) = sync(promise) { Nabd.permission.wire }

    override fun login(externalId: String, identityToken: String, promise: Promise) =
        launch(promise) { Nabd.login(externalId, identityToken); null }

    override fun logout(promise: Promise) = launch(promise) { Nabd.logout(); null }

    override fun linkedExternalId(promise: Promise) = launch(promise) { Nabd.linkedExternalId() }

    override fun setTags(tags: ReadableMap, promise: Promise) {
        val t = tags.toHashMap().mapValues { it.value as? String } // JS sends text or null
        launch(promise) { Nabd.setTags(t); null }
    }

    override fun setLanguage(lang: String, promise: Promise) = launch(promise) { Nabd.setLanguage(lang); null }

    override fun setPushEnabled(on: Boolean, promise: Promise) = launch(promise) { Nabd.setPushEnabled(on); null }

    override fun tagsSynced(promise: Promise) = launch(promise) { Nabd.tagsSynced() }

    override fun reachable(externalId: String?, promise: Promise) = launch(promise) { Nabd.reachable(externalId) }

    override fun deviceId(promise: Promise) = sync(promise) { Nabd.deviceId }

    override fun clearBadge() {
        try {
            Nabd.clearBadge()
        } catch (_: Exception) {
            // not started: nothing to clear
        }
    }

    // Live Activities are an iPhone feature
    override fun stopLiveActivities(promise: Promise) = promise.resolve(false)

    override fun clearLiveActivities(promise: Promise) = promise.resolve(false)

    override fun resumeLiveActivities(promise: Promise) = promise.resolve(null)

    private fun payload(o: NabdOpened): WritableMap = Arguments.createMap().apply {
        putString("messageId", o.messageId)
        if (o.url != null) putString("url", o.url) else putNull("url")
        val d = o.data
        if (d != null) putMap("data", Arguments.makeNativeMap(d)) else putNull("data")
        if (o.actionId != null) putString("actionId", o.actionId) else putNull("actionId")
    }

    private fun emit(f: () -> Unit) {
        try {
            f()
        } catch (_: Exception) {
            // JS is not attached (reload in progress): taps stay kept natively, other events are not replayed
        }
    }

    private fun sync(promise: Promise, f: () -> Any?) {
        try {
            promise.resolve(f())
        } catch (e: Throwable) {
            reject(promise, e)
        }
    }

    /** Runs one Nabd suspend call (Nabd runs it on its own thread) and settles the promise. */
    private fun launch(promise: Promise, block: suspend () -> Any?) {
        try {
            block.startCoroutine(Continuation(EmptyCoroutineContext) { r -> r.fold({ promise.resolve(it) }, { reject(promise, it) }) })
        } catch (e: Throwable) {
            reject(promise, e)
        }
    }

    private fun reject(promise: Promise, e: Throwable) {
        when (e) {
            is NabdException -> promise.reject(e.code, e.message ?: e.code, e, Arguments.createMap().apply { putInt("status", e.status) })
            // Nabd.start was not called: the SDK has no context yet
            is UninitializedPropertyAccessException ->
                promise.reject("not_started", "Call Nabd.start in MainApplication first (see README).", e)
            else -> promise.reject("unknown", e.message ?: e.toString(), e)
        }
    }

    companion object {
        const val NAME = NativeNabdSpec.NAME
    }
}
