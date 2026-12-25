package com.carriez.flutter_hbb.rdp

import android.util.Log
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Local 127.0.0.1 TCP proxy that wraps raw RDP TCP bytes into RustDesk's
 * AVI-disguised HTTP tunnel (GET /t/{sid}/live.avi + POST /api/t_up?target=rdp).
 */
class AviRdpLocalProxy(
    private val remoteHost: String,
    private val remotePort: Int,
    private val remoteRdpPort: Int = 3389,
    private val connectTimeoutMs: Int = 10000
) {
    companion object {
        private const val TAG = "AviRdpLocalProxy"
        private val rng = SecureRandom()
    }

    private val running = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var acceptThread: Thread? = null
    private val activeSockets = CopyOnWriteArrayList<Socket>()

    @Volatile
    var lastError: String? = null
        private set

    val localPort: Int
        get() = serverSocket?.localPort ?: 0

    fun start(): Int {
        val ss = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        serverSocket = ss
        running.set(true)
        acceptThread = Thread({
            Log.i(TAG, "Listening on 127.0.0.1:${ss.localPort} -> AVI $remoteHost:$remotePort (rdp:$remoteRdpPort)")
            while (running.get()) {
                val client = try {
                    ss.accept()
                } catch (_: IOException) {
                    break
                }
                client.tcpNoDelay = true
                activeSockets.add(client)
                Thread({
                    handleLocalConnection(client)
                }, "AviRdpConn").start()
            }
        }, "AviRdpAccept").apply {
            isDaemon = true
            start()
        }
        return ss.localPort
    }

    fun stop() {
        running.set(false)
        try {
            serverSocket?.close()
        } catch (_: Throwable) {
        }
        serverSocket = null
        for (s in activeSockets) {
            try {
                s.close()
            } catch (_: Throwable) {
            }
        }
        activeSockets.clear()
    }

    private fun generateSid(): String {
        val bytes = ByteArray(8)
        rng.nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    private fun handleLocalConnection(localSocket: Socket) {
        var downSocket: Socket? = null
        var upSocket: Socket? = null
        try {
            val sid = generateSid()
            val hostHeader = "$remoteHost:$remotePort"

            // 1. Open downlink: GET /t/{sid}/live.avi
            downSocket = Socket().apply {
                tcpNoDelay = true
                connect(InetSocketAddress(remoteHost, remotePort), connectTimeoutMs)
            }
            activeSockets.add(downSocket)
            val downOut = downSocket.getOutputStream()
            val getReq = buildString {
                append("GET /t/$sid/live.avi?target=rdp HTTP/1.1\r\n")
                append("Host: $hostHeader\r\n")
                append("User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36\r\n")
                append("Accept: */*\r\n")
                append("Connection: close\r\n\r\n")
            }
            downOut.write(getReq.toByteArray(Charsets.US_ASCII))
            downOut.flush()

            val downIn = BufferedInputStream(downSocket.getInputStream(), 32768)
            val statusLine = readHttpHeaders(downIn)
            if (!statusLine.contains("200")) {
                throw IOException("AVI live.avi rejected: $statusLine")
            }
            // Skip 24-byte AVI magic + LIST movi header
            skipExact(downIn, 24)

            // 2. Open uplink: POST /api/t_up?sid={sid}&seq=0&target=rdp&rdp_port={remoteRdpPort}
            upSocket = openUpSocket()
            activeSockets.add(upSocket)
            var upIn = BufferedInputStream(upSocket.getInputStream(), 4096)
            var upOut = upSocket.getOutputStream()

            val initReq = buildString {
                append("POST /api/t_up?sid=$sid&seq=0&target=rdp&rdp_port=$remoteRdpPort HTTP/1.1\r\n")
                append("Host: $hostHeader\r\n")
                append("Content-Type: application/octet-stream\r\n")
                append("Content-Length: 0\r\n")
                append("Connection: keep-alive\r\n\r\n")
            }
            upOut.write(initReq.toByteArray(Charsets.US_ASCII))
            upOut.flush()
            val upStatus = readHttpHeaders(upIn)
            if (!upStatus.contains("200")) {
                throw IOException("AVI t_up handshake rejected: $upStatus")
            }

            Log.i(TAG, "AVI RDP tunnel established (sid=$sid)")

            // 3. Pump downlink (00dc framed AVI chunks -> localSocket)
            val localOut = localSocket.getOutputStream()
            val downThread = Thread({
                try {
                    val hdr = ByteArray(8)
                    var payloadBuf = ByteArray(32768)
                    while (running.get() && !localSocket.isClosed) {
                        readExact(downIn, hdr, 8)
                        if (hdr[0] != '0'.code.toByte() ||
                            hdr[1] != '0'.code.toByte() ||
                            hdr[2] != 'd'.code.toByte() ||
                            hdr[3] != 'c'.code.toByte()
                        ) {
                            throw IOException("Invalid AVI chunk magic")
                        }
                        val len = (hdr[4].toInt() and 0xFF) or
                            ((hdr[5].toInt() and 0xFF) shl 8) or
                            ((hdr[6].toInt() and 0xFF) shl 16) or
                            ((hdr[7].toInt() and 0xFF) shl 24)
                        if (len < 0 || len > 16 * 1024 * 1024) {
                            throw IOException("Invalid AVI chunk len: $len")
                        }
                        if (len > 0) {
                            if (payloadBuf.size < len) payloadBuf = ByteArray(len)
                            readExact(downIn, payloadBuf, len)
                            localOut.write(payloadBuf, 0, len)
                            localOut.flush()
                        }
                    }
                } catch (e: Throwable) {
                    if (running.get()) {
                        lastError = "down: ${e.javaClass.simpleName}: ${e.message}"
                        Log.d(TAG, "AVI downlink closed (sid=$sid): ${e.message}")
                    }
                } finally {
                    try {
                        localSocket.close()
                    } catch (_: Throwable) {
                    }
                }
            }, "AviRdpDown-$sid").apply {
                isDaemon = true
                start()
            }

            // 4. Pump uplink (localSocket -> POST /api/t_up?sid={sid}&seq={n}&target=rdp)
            val localIn = localSocket.getInputStream()
            val readBuf = ByteArray(32768)
            var seq = 1L
            while (running.get() && !localSocket.isClosed) {
                val n = localIn.read(readBuf)
                if (n <= 0) break
                val reqHdr = buildString {
                    append("POST /api/t_up?sid=$sid&seq=$seq&target=rdp HTTP/1.1\r\n")
                    append("Host: $hostHeader\r\n")
                    append("Content-Type: application/octet-stream\r\n")
                    append("Content-Length: $n\r\n")
                    append("Connection: keep-alive\r\n\r\n")
                }.toByteArray(Charsets.US_ASCII)

                var sent = false
                for (attempt in 0 until 3) {
                    try {
                        upOut.write(reqHdr)
                        upOut.write(readBuf, 0, n)
                        upOut.flush()
                        val respStatus = readHttpHeaders(upIn)
                        if (!respStatus.contains("200")) {
                            throw IOException("AVI t_up rejected: $respStatus")
                        }
                        sent = true
                        break
                    } catch (e: IOException) {
                        if (attempt == 2 || !running.get()) throw e
                        try {
                            upSocket?.close()
                        } catch (_: Throwable) {
                        }
                        activeSockets.remove(upSocket)
                        upSocket = openUpSocket()
                        activeSockets.add(upSocket)
                        upIn = BufferedInputStream(upSocket.getInputStream(), 4096)
                        upOut = upSocket.getOutputStream()
                    }
                }
                if (!sent) break
                seq++
            }
            downThread.interrupt()
        } catch (e: Throwable) {
            if (running.get()) {
                lastError = "up: ${e.javaClass.simpleName}: ${e.message}"
                Log.w(TAG, "AVI RDP proxy connection error: ${e.message}")
            }
        } finally {
            for (s in listOfNotNull(downSocket, upSocket, localSocket)) {
                activeSockets.remove(s)
                try {
                    s.close()
                } catch (_: Throwable) {
                }
            }
        }
    }

    private fun openUpSocket(): Socket {
        return Socket().apply {
            tcpNoDelay = true
            soTimeout = 30000
            connect(InetSocketAddress(remoteHost, remotePort), connectTimeoutMs)
        }
    }

    private fun readHttpHeaders(input: InputStream): String {
        val out = ByteArrayOutputStream(256)
        var state = 0
        while (out.size() < 16384) {
            val b = input.read()
            if (b < 0) throw EOFException("Unexpected EOF reading HTTP headers")
            out.write(b)
            state = when {
                state == 0 && b == '\r'.code -> 1
                state == 1 && b == '\n'.code -> 2
                state == 2 && b == '\r'.code -> 3
                state == 3 && b == '\n'.code -> 4
                b == '\r'.code -> 1
                else -> 0
            }
            if (state == 4) {
                val headers = out.toString("US-ASCII")
                return headers.lineSequence().firstOrNull() ?: ""
            }
        }
        throw IOException("HTTP response header too large")
    }

    private fun skipExact(input: InputStream, count: Int) {
        val buf = ByteArray(count)
        readExact(input, buf, count)
    }

    private fun readExact(input: InputStream, buf: ByteArray, len: Int) {
        var offset = 0
        while (offset < len) {
            val r = input.read(buf, offset, len - offset)
            if (r < 0) throw EOFException("Unexpected EOF (got $offset/$len)")
            offset += r
        }
    }
}
