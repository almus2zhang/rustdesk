package com.carriez.flutter_hbb.rdp

import android.net.DnsResolver
import android.os.Build
import android.os.CancellationSignal
import android.util.Log
import androidx.annotation.RequiresApi
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.HttpsURLConnection

object DnsTxtResolver {

    private const val TAG = "RdpDnsTxtResolver"
    private const val DOH_TIMEOUT_MS = 3000
    private const val NATIVE_DNS_TIMEOUT_MS = 4000L
    private const val TYPE_TXT = 16

    private val ipv4PortRegex = Regex("""\b((?:\d{1,3}\.){3}\d{1,3}):(\d{1,5})\b""")
    private val ipv6PortRegex = Regex("""\[([0-9a-fA-F:]+)]:(\d{1,5})""")

    fun resolveEndpointBlocking(domain: String): Result<Pair<String, Int>> {
        val cleanDomain = normalizeDomain(domain)
            ?: return Result.failure(IllegalArgumentException("TXT 解析失败：域名格式无效"))

        val encoded = URLEncoder.encode(cleanDomain, "UTF-8")
        val dohEndpoints = listOf(
            "阿里 DoH" to "https://dns.alidns.com/resolve?name=$encoded&type=16",
            "腾讯 DoH" to "https://doh.pub/dns-query?name=$encoded&type=16",
            "Cloudflare DoH" to "https://cloudflare-dns.com/dns-query?name=$encoded&type=TXT"
        )

        var lastError: String? = null
        var anyDohSucceeded = false

        for ((label, url) in dohEndpoints) {
            try {
                val txtRecords = queryDohTxt(url)
                anyDohSucceeded = true
                for (txt in txtRecords) {
                    parseEndpointFromTxt(txt)?.let { endpoint ->
                        Log.i(TAG, "$label resolved $cleanDomain -> ${endpoint.first}:${endpoint.second}")
                        return Result.success(endpoint)
                    }
                }
            } catch (e: Exception) {
                lastError = "$label: ${e.message ?: e.javaClass.simpleName}"
                Log.w(TAG, "DoH query failed ($label) for $cleanDomain: ${e.message}")
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                val txtRecords = queryNativeDnsTxt(cleanDomain)
                for (txt in txtRecords) {
                    parseEndpointFromTxt(txt)?.let { endpoint ->
                        Log.i(TAG, "Native DnsResolver resolved $cleanDomain -> ${endpoint.first}:${endpoint.second}")
                        return Result.success(endpoint)
                    }
                }
                if (txtRecords.isNotEmpty() || anyDohSucceeded) {
                    return Result.failure(
                        IllegalStateException("TXT 解析失败：未找到有效的 IP:端口 记录")
                    )
                }
            } catch (e: Exception) {
                lastError = "系统 DNS: ${e.message ?: e.javaClass.simpleName}"
                Log.w(TAG, "Native DnsResolver failed for $cleanDomain: ${e.message}")
            }
        }

        val reason = if (anyDohSucceeded) {
            "TXT 解析失败：未找到有效的 IP:端口 记录"
        } else {
            "TXT 解析失败：${lastError ?: "网络不可达或查询超时"}"
        }
        return Result.failure(IllegalStateException(reason))
    }

    internal fun normalizeDomain(raw: String): String? {
        var d = raw.trim()
        d = d.removePrefix("rdpavi://").removePrefix("rdptxt://").removePrefix("rdp://")
            .removePrefix("https://").removePrefix("http://")
        d = d.substringBefore('/').substringBefore('?').trim().trimEnd('.')
        if (d.isEmpty() || d.contains(' ') || d.length > 253) return null
        return d
    }

    internal fun parseEndpointFromTxt(rawTxt: String): Pair<String, Int>? {
        val cleaned = rawTxt.trim().replace("\"", "").trim()

        ipv6PortRegex.find(cleaned)?.let { m ->
            val ip = m.groupValues[1]
            val port = m.groupValues[2].toIntOrNull()
            if (port != null && port in 1..65535 && ip.contains(':')) {
                return ip to port
            }
        }

        for (m in ipv4PortRegex.findAll(cleaned)) {
            val ip = m.groupValues[1]
            val port = m.groupValues[2].toIntOrNull() ?: continue
            if (port in 1..65535 && isValidIpv4(ip)) {
                return ip to port
            }
        }
        return null
    }

    private fun isValidIpv4(ip: String): Boolean {
        val parts = ip.split('.')
        if (parts.size != 4) return false
        return parts.all { part ->
            val n = part.toIntOrNull() ?: return@all false
            n in 0..255
        }
    }

    private fun queryDohTxt(urlStr: String): List<String> {
        val conn = (URL(urlStr).openConnection() as HttpsURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = DOH_TIMEOUT_MS
            readTimeout = DOH_TIMEOUT_MS
            setRequestProperty("Accept", "application/dns-json")
            setRequestProperty("User-Agent", "RustDeskRdp/1.0")
        }
        return try {
            val code = conn.responseCode
            if (code != HttpURLConnection.HTTP_OK) {
                throw IllegalStateException("HTTP $code")
            }
            val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val json = JSONObject(body)
            val answers = json.optJSONArray("Answer") ?: return emptyList()
            buildList {
                for (i in 0 until answers.length()) {
                    val item = answers.optJSONObject(i) ?: continue
                    if (item.optInt("type") == TYPE_TXT) {
                        val data = item.optString("data", "")
                        if (data.isNotBlank()) add(data)
                    }
                }
            }
        } finally {
            conn.disconnect()
        }
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun queryNativeDnsTxt(domain: String): List<String> {
        val packet = buildDnsTxtQueryPacket(domain)
        val executor = Executors.newSingleThreadExecutor()
        val latch = CountDownLatch(1)
        val resultRef = AtomicReference<ByteArray?>(null)
        val cancelSignal = CancellationSignal()
        return try {
            DnsResolver.getInstance().rawQuery(
                null,
                packet,
                DnsResolver.FLAG_EMPTY,
                executor,
                cancelSignal,
                object : DnsResolver.Callback<ByteArray> {
                    override fun onAnswer(answer: ByteArray, rcode: Int) {
                        if (rcode == 0) resultRef.set(answer)
                        latch.countDown()
                    }

                    override fun onError(error: DnsResolver.DnsException) {
                        latch.countDown()
                    }
                }
            )
            if (!latch.await(NATIVE_DNS_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
                cancelSignal.cancel()
                return emptyList()
            }
            val rawResponse = resultRef.get() ?: return emptyList()
            parseDnsTxtWireResponse(rawResponse)
        } finally {
            executor.shutdown()
        }
    }

    private fun buildDnsTxtQueryPacket(domain: String): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(0x12)
        out.write(0x34)
        out.write(0x01)
        out.write(0x00)
        out.write(0x00); out.write(0x01)
        out.write(0x00); out.write(0x00)
        out.write(0x00); out.write(0x00)
        out.write(0x00); out.write(0x00)

        for (label in domain.split('.')) {
            val bytes = label.toByteArray(Charsets.UTF_8)
            out.write(bytes.size.coerceAtMost(63))
            out.write(bytes, 0, bytes.size.coerceAtMost(63))
        }
        out.write(0x00)
        out.write(0x00); out.write(TYPE_TXT)
        out.write(0x00); out.write(0x01)
        return out.toByteArray()
    }

    private fun parseDnsTxtWireResponse(data: ByteArray): List<String> {
        if (data.size < 12) return emptyList()
        val qdCount = ((data[4].toInt() and 0xFF) shl 8) or (data[5].toInt() and 0xFF)
        val anCount = ((data[6].toInt() and 0xFF) shl 8) or (data[7].toInt() and 0xFF)
        var pos = 12

        fun skipName(start: Int): Int {
            var p = start
            while (p < data.size) {
                val len = data[p].toInt() and 0xFF
                if (len == 0) return p + 1
                if ((len and 0xC0) == 0xC0) return (p + 2).coerceAtMost(data.size)
                p += 1 + len
            }
            return data.size
        }

        repeat(qdCount) {
            pos = skipName(pos)
            pos += 4
        }

        val results = mutableListOf<String>()
        repeat(anCount) {
            if (pos >= data.size) return results
            pos = skipName(pos)
            if (pos + 10 > data.size) return results
            val type = ((data[pos].toInt() and 0xFF) shl 8) or (data[pos + 1].toInt() and 0xFF)
            val rdLen = ((data[pos + 8].toInt() and 0xFF) shl 8) or (data[pos + 9].toInt() and 0xFF)
            pos += 10
            if (pos + rdLen > data.size) return results
            if (type == TYPE_TXT && rdLen > 0) {
                val sb = StringBuilder()
                var rPos = pos
                val rEnd = pos + rdLen
                while (rPos < rEnd) {
                    val strLen = data[rPos].toInt() and 0xFF
                    rPos++
                    if (rPos + strLen > rEnd) break
                    sb.append(String(data, rPos, strLen, Charsets.UTF_8))
                    rPos += strLen
                }
                if (sb.isNotEmpty()) results.add(sb.toString())
            }
            pos += rdLen
        }
        return results
    }
}
