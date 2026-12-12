package com.arayya.nabd.android

import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/**
 * What went wrong. [status] is the HTTP status (0 when Nabd was not reached or the SDK refused the call itself);
 * [code] is Nabd's error code (e.g. `identity_expired`) or one of the SDK's: `not_registered`, `not_sent`,
 * `invalid_argument`, `not_started`, `bad_answer`, `network`.
 */
class NabdException(val status: Int, val code: String, message: String) : Exception(message) {
    override fun toString(): String = "NabdException($status $code: $message)"

    internal companion object {
        fun invalid(m: String) = NabdException(0, "invalid_argument", m)
    }
}

/** A device's own credential, returned once by POST /v1/sdk/devices. */
internal data class DeviceCredential(val id: String, val secret: String) {
    val header: String get() = "Device $id.$secret"
}

/** [newSecret] is set when Nabd made a NEW credential: any login link and tags on the server were dropped. */
internal data class RegisterResult(val deviceId: String, val newSecret: String?)

/** The phone side of the Nabd API (https://trynabd.com/docs/api-reference). Blocking: call off the main thread. */
internal class NabdApi(endpoint: String, val appId: String) {
    private val base = endpoint.trimEnd('/')

    fun call(method: String, path: String, body: Map<String, Any?>?, auth: String? = null): JSONObject {
        val c = try {
            URL("$base/$path").openConnection() as HttpURLConnection
        } catch (e: IOException) {
            throw NabdException(0, "network", e.message ?: "network")
        }
        try {
            setMethod(c, method)
            c.connectTimeout = 10_000
            c.readTimeout = 20_000
            c.useCaches = false
            c.setRequestProperty("Accept", "application/json")
            if (auth != null) c.setRequestProperty("Authorization", auth)
            if (body != null) {
                val bytes = toJson(body).toString().toByteArray(Charsets.UTF_8)
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/json")
                c.setFixedLengthStreamingMode(bytes.size)
                c.outputStream.use { it.write(bytes) }
            }
            val status = c.responseCode
            val text = (if (status in 200..299) c.inputStream else c.errorStream)
                ?.use { it.readBytes().toString(Charsets.UTF_8) } ?: ""
            val json = try {
                if (text.isNotEmpty()) JSONObject(text) else JSONObject()
            } catch (_: Exception) {
                JSONObject()
            }
            if (status !in 200..299) {
                val e = json.optJSONObject("error")
                if (e != null) throw NabdException(status, e.optString("code", "http_$status"), e.optString("message"))
                throw NabdException(status, "http_$status", text.take(200))
            }
            return json
        } catch (e: IOException) {
            throw NabdException(0, "network", e.message ?: "network")
        } finally {
            c.disconnect()
        }
    }

    /** Android accepts PATCH; the desktop JVM (the SDK's own tests) refuses it, so there the field is set directly. */
    private fun setMethod(c: HttpURLConnection, m: String) {
        try {
            c.requestMethod = m
        } catch (e: java.net.ProtocolException) {
            val f = HttpURLConnection::class.java.getDeclaredField("method")
            f.isAccessible = true
            f.set(c, m)
        }
    }

    /** With [proof] the same device keeps its login (200); without, or when not accepted, a new secret (201). */
    fun register(fields: Map<String, Any?>, proof: DeviceCredential?): RegisterResult {
        val r = call("POST", "v1/sdk/devices", fields + ("app_id" to appId), proof?.header)
        val id = r.optString("device_id").ifEmpty {
            throw NabdException(0, "bad_answer", "Nabd did not return a device id.")
        }
        val s = if (r.isNull("device_secret")) null else r.optString("device_secret").ifEmpty { null }
        return RegisterResult(id, s)
    }

    private fun dev(c: DeviceCredential, rest: String = "") = "v1/sdk/apps/$appId/devices/${c.id}$rest"

    fun update(c: DeviceCredential, fields: Map<String, Any?>) {
        call("PATCH", dev(c), fields, c.header)
    }

    fun login(c: DeviceCredential, externalId: String, identityToken: String) {
        call("POST", dev(c, "/login"), mapOf("external_id" to externalId, "identity_token" to identityToken), c.header)
    }

    fun logout(c: DeviceCredential) {
        call("POST", dev(c, "/logout"), emptyMap(), c.header)
    }

    companion object {
        /** Kotlin values to org.json, keeping nulls (a null tag value removes the tag on Nabd). */
        internal fun toJson(v: Any?): Any = when (v) {
            null -> JSONObject.NULL
            is Map<*, *> -> JSONObject().also { o -> v.forEach { (k, x) -> o.put(k.toString(), toJson(x)) } }
            is Iterable<*> -> JSONArray().also { a -> v.forEach { a.put(toJson(it)) } }
            else -> v
        }

        internal fun fromJson(v: Any?): Any? = when (v) {
            is JSONObject -> v.keys().asSequence().associateWith { fromJson(v.get(it)) }
            is JSONArray -> (0 until v.length()).map { fromJson(v.get(it)) }
            JSONObject.NULL -> null
            else -> v
        }
    }
}
