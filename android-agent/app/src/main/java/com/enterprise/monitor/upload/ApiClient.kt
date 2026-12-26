package com.enterprise.monitor.upload

import com.enterprise.monitor.util.Prefs
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.asRequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Talks to the Employee Monitor dashboard API at prefs.serverUrl.
 *
 * Confirmed contract (2026-12-26):
 *  POST /api/employees/register  {employee_id,name,email,department,group} -> 201
 *  POST /api/activity/upload     {employee_id,app_name,app_package,duration_ms,timestamp,is_screen_on} -> 201
 *  POST /api/location/upload     {employee_id,latitude,longitude,accuracy,timestamp} -> 201
 *  POST /api/audio/upload        multipart: audio(file),employee_id,duration_ms,timestamp -> 201
 *  No auth required for agent uploads.
 */
class ApiClient(private val prefs: Prefs) {
    private val http = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .writeTimeout(60, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true)
        .build()

    private val jsonMedia = "application/json".toMediaType()

    fun register(deviceId: String, name: String, model: String, androidVersion: String): Boolean {
        val body = JSONObject().apply {
            put("employee_id", deviceId)
            put("name", name)
            put("email", "$deviceId@device.local")
            put("department", "Field")
            put("group", "android")
            put(
                "deviceInfo",
                JSONObject().apply {
                    put("platform", "android")
                    put("model", model)
                    put("androidVersion", androidVersion)
                }
            )
        }.toString().toRequestBody(jsonMedia)
        val req = Request.Builder()
            .url("${prefs.serverUrl}/api/employees/register")
            .post(body)
            .build()
        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return false
            prefs.deviceId = deviceId
            prefs.registered = true
            return true
        }
    }

    fun sendTelemetry(json: String): Boolean {
        val employeeId = prefs.deviceId ?: return false
        val root = try {
            JSONObject(json)
        } catch (_: Exception) {
            return false
        }
        val events = root.optJSONArray("events") ?: return false
        var allOk = true
        for (i in 0 until events.length()) {
            val e = events.optJSONObject(i) ?: continue
            val type = e.optString("type")
            val ts = e.optLong("ts", System.currentTimeMillis() / 1000)
            val tsMs = if (ts < 1_000_000_000_000L) ts * 1000 else ts
            val ok = when (type) {
                "location" -> uploadLocation(employeeId, e, tsMs)
                "app_usage" -> uploadActivity(employeeId, e, tsMs)
                else -> true // usage_sample etc. — drop locally
            }
            if (!ok) allOk = false
        }
        return allOk
    }

    private fun uploadLocation(employeeId: String, e: JSONObject, tsMs: Long): Boolean {
        val lat = e.optDouble("lat", Double.NaN)
        val lon = e.optDouble("lon", Double.NaN)
        if (lat.isNaN() || lon.isNaN()) return true
        val body = JSONObject().apply {
            put("employee_id", employeeId)
            put("latitude", lat)
            put("longitude", lon)
            put("accuracy", e.optDouble("accuracy", 0.0))
            put("timestamp", tsMs)
        }
        return postJson("/api/location/upload", body)
    }

    private fun uploadActivity(employeeId: String, e: JSONObject, tsMs: Long): Boolean {
        val rawPkg = e.optString("package", "")
        val (appName, appPackage) = splitLabel(rawPkg)
        val body = JSONObject().apply {
            put("employee_id", employeeId)
            put("app_name", appName)
            if (appPackage.isNotEmpty()) put("app_package", appPackage)
            put("duration_ms", e.optLong("duration_ms", 0L))
            put("timestamp", tsMs)
            put("is_screen_on", true)
        }
        return postJson("/api/activity/upload", body)
    }

    private fun postJson(path: String, body: JSONObject): Boolean {
        val req = Request.Builder()
            .url(prefs.serverUrl + path)
            .post(body.toString().toRequestBody(jsonMedia))
            .build()
        return try {
            http.newCall(req).execute().use { it.isSuccessful }
        } catch (_: Exception) {
            false
        }
    }

    fun sendCall(file: File, ts: Long, number: String?, direction: String?, durationMs: Long): Boolean {
        val employeeId = prefs.deviceId ?: return false
        if (!file.exists()) return false
        val tsMs = if (ts < 1_000_000_000_000L) ts * 1000 else ts
        val body = MultipartBody.Builder()
            .setType(MultipartBody.FORM)
            .addFormDataPart(
                "audio", file.name,
                file.asRequestBody("audio/*".toMediaType())
            )
            .addFormDataPart("employee_id", employeeId)
            .addFormDataPart("duration_ms", durationMs.toString())
            .addFormDataPart("timestamp", tsMs.toString())
            .apply {
                number?.takeIf { it.isNotBlank() }?.let { addFormDataPart("number", it) }
                direction?.takeIf { it.isNotBlank() }?.let { addFormDataPart("direction", it) }
            }
            .build()
        val req = Request.Builder()
            .url("${prefs.serverUrl}/api/audio/upload")
            .post(body)
            .build()
        return try {
            http.newCall(req).execute().use { it.isSuccessful }
        } catch (_: Exception) {
            false
        }
    }

    private fun splitLabel(raw: String): Pair<String, String> {
        // AppUsageCollector stores "Label (package)"
        val idx = raw.lastIndexOf(" (")
        return if (idx > 0 && raw.endsWith(")")) {
            raw.substring(0, idx) to raw.substring(idx + 2, raw.length - 1)
        } else {
            raw to raw
        }
    }
}
