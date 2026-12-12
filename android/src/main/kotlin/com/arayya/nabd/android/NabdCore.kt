package com.arayya.nabd.android

import org.json.JSONObject

/** Bumped when the phone side learns a new payload field. Nabd sends older SDKs a plain notification. */
const val NABD_SDK_VERSION = 1

/** What the core needs from the phone (Android side in Nabd.kt; a fake in the tests). */
internal interface NabdNative {
    /** platform, token, permission, locale, timezone, app_version, os_version, model */
    fun deviceInfo(): Map<String, Any?>
    fun kvGet(key: String): String?
    fun kvSet(key: String, value: String?)
    fun secretGet(): String?
    fun secretSet(value: String?)
}

private val TAG_KEY = Regex("^[A-Za-z0-9_.:-]{1,64}$")
private const val MAX_TAGS_PER_CALL = 100
private const val MAX_TAGS_PER_DEVICE = 200

/**
 * The SDK's brain, platform-free so it is tested on the JVM: keeps the device registered, logged in and tagged,
 * queues what cannot be sent yet, and recovers when Nabd no longer accepts the stored credential. The same rules as
 * the Flutter and iOS SDKs, case for case. Every method blocks (network): Nabd.kt runs them one at a time, in order,
 * on its own thread.
 */
internal class NabdCore(
    private val native: NabdNative,
    private val api: NabdApi,
    private val now: () -> Long = System::currentTimeMillis,
    private val log: (String) -> Unit = {},
    private val loginNeeded: () -> Unit = {},
) {
    private var loaded = false
    private var cred: DeviceCredential? = null
    private var lang: String? = null
    private var linkedExt: String? = null
    private var linkedAt: Long? = null
    /** what the app set for the current person; restored if Nabd re-keys the device */
    private var tags = mutableMapOf<String, String>()
    /** PATCH fields not yet accepted (tags merged, push_enabled) */
    private var pending = mutableMapOf<String, Any?>()
    /** kept until Nabd confirms: the last person's pushes must stop on a shared phone */
    private var pendingLogout = false
    /** in memory only: identity tokens are short-lived */
    private var pendingLogin: Pair<String, String>? = null

    /** This phone's Nabd device id (null until registered). */
    @Volatile var deviceId: String? = null
        private set
    @Volatile var externalId: String? = null
        private set

    /**
     * Every job first loads what this phone saved (once): a sync asked for while the app is still starting (the FCM
     * token arrives early) must prove the device with the saved credential, never register as a stranger.
     */
    @Synchronized
    private fun <T> job(f: () -> T): T {
        if (!loaded) load()
        try {
            return f()
        } finally {
            deviceId = cred?.id
            externalId = linkedExt
        }
    }

    private fun load() {
        val id = native.kvGet("device_id")
        val s = native.secretGet()
        cred = if (id != null && s != null) DeviceCredential(id, s) else null
        lang = native.kvGet("lang")
        linkedExt = native.kvGet("linked_ext")
        linkedAt = native.kvGet("linked_at")?.toLongOrNull()
        tags = decode(native.kvGet("tags")).filterValues { it != null }.mapValues { it.value.toString() }.toMutableMap()
        pending = decode(native.kvGet("pending")).toMutableMap()
        pendingLogout = native.kvGet("pending_logout") == "1"
        loaded = true
    }

    fun start() = job { syncNow(false) }

    /** Registers or refreshes the device when anything changed (token, permission, language, version…) or once a day. */
    fun sync(force: Boolean = false) = job { syncNow(force) }

    fun setLanguage(l: String) {
        if (l != "ar" && l != "en") throw NabdException.invalid("lang must be \"ar\" or \"en\"")
        job {
            lang = l
            native.kvSet("lang", l)
            syncNow(false)
        }
    }

    /**
     * Links the device to [ext]. Throws `not_registered` (no push token yet), `identity_*` (403, the token was
     * refused), or `not_sent` (Nabd not reached; kept and retried while the token is valid).
     */
    fun login(ext: String, identityToken: String) {
        if (ext.isEmpty()) throw NabdException.invalid("externalId must not be empty")
        job {
            val fresh = linkedAt?.let { now() - it < RELOGIN_EVERY_MS } ?: false
            if (linkedExt == ext && fresh && cred != null && !pendingLogout) return@job
            if (cred == null) register(false)
            if (cred == null) {
                throw NabdException(0, "not_registered", "This phone has no push token yet; call login again later.")
            }
            pendingLogin = ext to identityToken
            flush(foreground = true)
            if (pendingLogin != null) {
                throw NabdException(0, "not_sent", "Nabd could not be reached; the login will be retried.")
            }
        }
    }

    /**
     * True when Nabd can reach this phone right now: notifications allowed, the push token is the one Nabd accepted,
     * and the phone is linked to [ext] (null = to nobody: a guest phone, reached by «everyone» messages).
     */
    fun reachable(ext: String?): Boolean = job {
        if (cred == null || linkedExt != ext) return@job false
        if (ext != null && pendingLogout) return@job false
        val info = native.deviceInfo()
        val token = info["token"] as? String
        if (token.isNullOrEmpty() || info["permission"] != "granted") return@job false
        native.kvGet("sync_token") == token
    }

    /** The user this phone is linked to (after the saved state is loaded), or null. */
    fun linkedExternalId(): String? = job { if (pendingLogout) null else linkedExt }

    fun logout() = job {
        pendingLogin = null
        if (linkedExt != null || cred != null) {
            pendingLogout = true
            native.kvSet("pending_logout", "1")
        }
        setLinked(null)
        clearTags() // Nabd drops the tags with the login
        try {
            flush(foreground = false)
        } catch (_: NabdException) {
        }
    }

    /** Sets tags (a null value removes the key). Kept and re-sent until Nabd accepts them. */
    fun setTags(changes: Map<String, String?>) {
        for ((k, v) in changes) {
            if (!TAG_KEY.matches(k)) throw NabdException.invalid("tag \"$k\": keys are 1 to 64 letters, digits, _ . : or -")
            if (v != null && v.length > 256) throw NabdException.invalid("tag \"$k\": values are 256 characters at most")
        }
        job {
            val next = tags.toMutableMap()
            for ((k, v) in changes) if (v == null) next.remove(k) else next[k] = v
            if (next.size > MAX_TAGS_PER_DEVICE) throw NabdException.invalid("a device holds $MAX_TAGS_PER_DEVICE tags at most")
            tags = next
            @Suppress("UNCHECKED_CAST")
            val t = ((pending["tags"] as? Map<String, Any?>) ?: emptyMap()).toMutableMap()
            t.putAll(changes)
            pending["tags"] = t
            native.kvSet("tags", encode(tags))
            savePending()
            flush(foreground = true)
        }
    }

    /** True when every tag change so far was accepted by Nabd and the device is registered. */
    fun tagsSynced(): Boolean = job { cred != null && !pending.containsKey("tags") }

    /** The person's own switch in the app's settings (separate from the phone's permission). */
    fun setPushEnabled(on: Boolean) = job {
        pending["push_enabled"] = on
        savePending()
        flush(foreground = true)
    }

    // ---------------------------------------------------------------------------------------------------------------

    private fun syncNow(force: Boolean) {
        register(force)
        try {
            flush(foreground = false)
        } catch (_: NabdException) {
        }
    }

    /** POST /v1/sdk/devices when needed. True when the device holds a credential Nabd accepted. */
    private fun register(force: Boolean): Boolean {
        val info = native.deviceInfo()
        val token = info["token"] as? String
        if (token.isNullOrEmpty()) {
            log("no push token yet; registering when it arrives")
            return false
        }
        val platform = info["platform"] as? String ?: "android"
        val locale = (info["locale"] as? String ?: "").lowercase()
        val fields = linkedMapOf<String, Any?>(
            "platform" to platform,
            "token" to token,
            "permission" to (info["permission"] as? String ?: "not_asked"),
            "lang" to (lang ?: if (locale.startsWith("ar")) "ar" else "en"),
            "sdk_version" to NABD_SDK_VERSION,
        )
        for (k in listOf("timezone", "app_version", "os_version", "model")) (info[k] as? String)?.let { fields[k] = it }
        val sig = encode(fields)
        val lastAt = native.kvGet("sync_at")?.toLongOrNull()
        val recent = lastAt != null && now() - lastAt < RESYNC_EVERY_MS
        if (!force && cred != null && recent && sig == native.kvGet("sync_sig")) return true
        return try {
            val r = api.register(fields, cred)
            r.newSecret?.let { rekeyed(DeviceCredential(r.deviceId, it)) }
            native.kvSet("sync_sig", sig)
            native.kvSet("sync_at", now().toString())
            native.kvSet("sync_token", token)
            true
        } catch (e: NabdException) {
            log("register: $e")
            false
        }
    }

    /** A new credential means Nabd dropped the login link and the tags: tags go again, the app logs in again. */
    private fun rekeyed(c: DeviceCredential) {
        cred = c
        native.kvSet("device_id", c.id)
        native.secretSet(c.secret)
        pendingLogout = false // the new identity is linked to nobody
        native.kvSet("pending_logout", null)
        requeueTags()
        if (linkedExt != null) {
            log("device re-keyed: login again with a fresh identity token")
            setLinked(null)
            loginNeeded()
        }
    }

    private fun retryable(s: Int) = s == 0 || s == 408 || s == 409 || s == 425 || s == 429 || s >= 500

    /**
     * Sends what is queued, in the order Nabd needs: logout, login (which clears tags on a new person), then the
     * device fields and tags (100 per call). Network trouble and temporary errors keep it queued; a request Nabd
     * refuses (4xx) is dropped and, when [foreground], thrown to the caller. A 401 means the stored credential is
     * gone: register again once, then retry.
     */
    private fun flush(foreground: Boolean, retried: Boolean = false) {
        val c = cred
        if (c == null) {
            if (pendingLogout) {
                pendingLogout = false // never registered with this identity: nobody is linked
                native.kvSet("pending_logout", null)
            }
            return // the rest is kept until the device registers
        }
        var stage = "logout"
        try {
            if (pendingLogout) {
                api.logout(c)
                pendingLogout = false
                native.kvSet("pending_logout", null)
            }
            pendingLogin?.let { (ext, token) ->
                stage = "login"
                val before = linkedExt
                api.login(c, ext, token)
                pendingLogin = null
                setLinked(ext)
                if (before != ext) {
                    // Nabd cleared the tags with the change of person. Tags set while nobody was signed in belong to
                    // this phone and go again; the previous person's tags do not follow the next one.
                    if (before == null) requeueTags() else clearTags()
                }
            }
            stage = "update"
            while (pending.isNotEmpty()) {
                val batch = nextBatch()
                api.update(c, batch)
                consume(batch)
                savePending()
            }
        } catch (e: NabdException) {
            if (e.status == 401 && !retried) {
                forget()
                if (register(true)) flush(foreground, retried = true)
                return
            }
            if (e.status in 400..499 && !retryable(e.status)) {
                when (stage) {
                    "logout" -> {
                        pendingLogout = false
                        native.kvSet("pending_logout", null)
                    }
                    "login" -> {
                        pendingLogin = null
                        if (!foreground) loginNeeded()
                    }
                    else -> {
                        pending = mutableMapOf()
                        savePending()
                    }
                }
                log("$stage refused: $e")
                if (foreground) throw e
                return
            }
            log("$stage: $e (kept, will retry)")
        }
    }

    /** The next PATCH: the other fields plus at most 100 tag keys. */
    @Suppress("UNCHECKED_CAST")
    private fun nextBatch(): Map<String, Any?> {
        val b = pending.toMutableMap()
        b.remove("tags")
        val t = pending["tags"] as? Map<String, Any?>
        if (!t.isNullOrEmpty()) b["tags"] = t.keys.sorted().take(MAX_TAGS_PER_CALL).associateWith { t[it] }
        return b
    }

    @Suppress("UNCHECKED_CAST")
    private fun consume(batch: Map<String, Any?>) {
        val t = ((pending["tags"] as? Map<String, Any?>) ?: emptyMap()).toMutableMap()
        ((batch["tags"] as? Map<String, Any?>) ?: emptyMap()).keys.forEach { t.remove(it) }
        pending = if (t.isEmpty()) mutableMapOf() else mutableMapOf("tags" to t)
    }

    @Suppress("UNCHECKED_CAST")
    private fun requeueTags() {
        if (tags.isEmpty()) return
        val t = ((pending["tags"] as? Map<String, Any?>) ?: emptyMap()).toMutableMap()
        for ((k, v) in tags) if (!t.containsKey(k)) t[k] = v
        pending["tags"] = t
        savePending()
    }

    private fun clearTags() {
        tags = mutableMapOf()
        pending.remove("tags")
        savePending()
        native.kvSet("tags", null)
    }

    private fun forget() {
        cred = null
        native.kvSet("device_id", null)
        native.secretSet(null)
        native.kvSet("sync_sig", null)
    }

    private fun setLinked(ext: String?) {
        linkedExt = ext
        linkedAt = if (ext == null) null else now()
        native.kvSet("linked_ext", ext)
        native.kvSet("linked_at", linkedAt?.toString())
    }

    private fun savePending() = native.kvSet("pending", if (pending.isEmpty()) null else encode(pending))

    companion object {
        const val RESYNC_EVERY_MS = 24 * 3600 * 1000L
        const val RELOGIN_EVERY_MS = 24 * 3600 * 1000L

        /** Stable JSON (sorted keys), so the same fields always give the same signature. */
        internal fun encode(m: Map<String, Any?>): String = NabdApi.toJson(m.toSortedMap()).toString()

        @Suppress("UNCHECKED_CAST")
        internal fun decode(s: String?): Map<String, Any?> = try {
            if (s == null) emptyMap() else (NabdApi.fromJson(JSONObject(s)) as? Map<String, Any?>) ?: emptyMap()
        } catch (_: Exception) {
            emptyMap()
        }
    }
}
