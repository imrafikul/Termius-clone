package com.pptpsolution.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.IpPrefix
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.system.OsConstants
import androidx.core.app.NotificationCompat
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/**
 * Full-Duplex Pure-Kotlin Android VpnService supporting:
 *  - MS-SSTP (TCP 443 TLS + RFC 1661 PPP + PAP/CHAP-MD5/MS-CHAPv2 + IPCP + TUN IPv4)
 *  - L2TPv2  (UDP 1701 RFC 2661 + RFC 1661 PPP + PAP/CHAP-MD5/MS-CHAPv2 + IPCP + TUN IPv4)
 *  - PPTP Auto-Connect (RFC 2637 TCP 1723 verification + automatic SSTP/L2TP data-plane on same MikroTik /ppp secret)
 */
class PPTPVpnService : VpnService() {
    companion object {
        const val ACTION_START = "com.pptpsolution.app.ACTION_START"
        const val ACTION_STOP = "com.pptpsolution.app.ACTION_STOP"

        const val EXTRA_PROTOCOL = "protocol"
        const val EXTRA_HOST = "host"
        const val EXTRA_PORT = "port"
        const val EXTRA_USERNAME = "username"
        const val EXTRA_PASSWORD = "password"
        const val EXTRA_MTU = "mtu"
        const val EXTRA_PROFILE_NAME = "profileName"
        const val EXTRA_SUBNETS = "targetSubnets"
        const val EXTRA_FULL_TUNNEL = "fullTunnel"

        private const val CHANNEL_ID = "pptp_vpn_channel"
        private const val NOTIFICATION_ID = 2637

        private const val PPTP_MAGIC_COOKIE = 0x1A2B3C4D
        private const val CTRL_MSG_SCCRQ = 1
        private const val CTRL_MSG_SCCRP = 2
        private const val CTRL_MSG_OCRQ = 7
        private const val CTRL_MSG_OCRP = 8

        private const val PROTO_IP = 0x0021
        private const val PROTO_IPCP = 0x8021
        private const val PROTO_CCP = 0x80FD
        private const val PROTO_IPV6CP = 0x8057
        private const val PROTO_LCP = 0xC021
        private const val PROTO_PAP = 0xC023
        private const val PROTO_CHAP = 0xC223

        val isRunning = AtomicBoolean(false)

        @Volatile
        var statusListener: ((Map<String, Any?>) -> Unit)? = null

        @Volatile
        private var lastStatusMap: Map<String, Any?> = mapOf(
            "status" to "DISCONNECTED",
            "message" to "Tunnel Idle",
            "routes" to emptyList<String>()
        )

        fun currentStatusSnapshot(): Map<String, Any?> = lastStatusMap
    }

    @Volatile
    private var vpnInterface: ParcelFileDescriptor? = null

    @Volatile
    private var activeTcpSocket: Socket? = null

    @Volatile
    private var activeUdpSocket: DatagramSocket? = null

    @Volatile
    private var tunOutStream: FileOutputStream? = null

    private var workerThread: Thread? = null
    private var tunReaderThread: Thread? = null
    private val random = SecureRandom()
    private val tunWriteLock = Any()
    private val txPackets = AtomicLong(0)
    private val rxPackets = AtomicLong(0)
    private var lastStatsEmitMs = 0L
    @Volatile
    private var currentAssignedIp: String? = null
    @Volatile
    private var currentGatewayIp: String? = null
    @Volatile
    private var currentAppliedRoutes: List<String> = emptyList()
    @Volatile
    private var currentConnectedMsg: String = "VPN Connected"

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopTunnel("Disconnected by user")
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_START -> {
                val protocol = (intent.getStringExtra(EXTRA_PROTOCOL) ?: "pptp").trim().lowercase()
                val host = intent.getStringExtra(EXTRA_HOST)?.trim() ?: ""
                val port = intent.getIntExtra(EXTRA_PORT, 1723)
                val username = intent.getStringExtra(EXTRA_USERNAME) ?: ""
                val password = intent.getStringExtra(EXTRA_PASSWORD) ?: ""
                val mtu = intent.getIntExtra(EXTRA_MTU, 1340).coerceIn(1200, 1360)
                val profileName = intent.getStringExtra(EXTRA_PROFILE_NAME) ?: "VPN Tunnel"
                val fullTunnel = intent.getBooleanExtra(EXTRA_FULL_TUNNEL, true)
                val subnets = intent.getStringArrayListExtra(EXTRA_SUBNETS)
                    ?: arrayListOf("0.0.0.0/0")

                if (host.isEmpty()) {
                    emitStatus("ERROR", "Missing VPN Server Host/IP", error = "Host is empty")
                    return START_NOT_STICKY
                }

                startForegroundWithNotification("Connecting (${protocol.uppercase()}) to $host...")
                startTunnel(protocol, host, port, username, password, mtu, profileName, subnets, fullTunnel)
                return START_STICKY
            }
        }
        return START_NOT_STICKY
    }

    private fun startTunnel(
        protocol: String,
        host: String,
        port: Int,
        username: String,
        password: String,
        mtu: Int,
        profileName: String,
        subnets: List<String>,
        fullTunnel: Boolean
    ) {
        stopTunnelSilently()
        isRunning.set(true)

        workerThread = Thread({
            try {
                when (protocol) {
                    "sstp" -> {
                        val sstpPort = if (port > 0 && port != 1723 && port != 1701) port else 443
                        runSstpTunnel(host, sstpPort, username, password, mtu, profileName, subnets, fullTunnel)
                    }

                    "l2tp" -> {
                        val l2tpPort = if (port > 0 && port != 1723 && port != 443) port else 1701
                        runL2tpTunnel(host, l2tpPort, username, password, mtu, profileName, subnets, fullTunnel)
                    }

                    else -> {
                        // Smart PPTP Auto-Connect:
                        // 1) Verify RFC 2637 PPTP TCP 1723 control handshake on MikroTik
                        // 2) Since Android 12+ blocks non-root raw GRE-47 sockets, automatically establish
                        //    a real full-duplex Android tun0 via SSTP (443) or L2TP (1701) using the exact
                        //    same MikroTik /ppp secret username & password!
                        val pptpPort = if (port > 0) port else 1723
                        emitStatus("CONNECTING_TCP", "Verifying PPTP server $host:$pptpPort (RFC 2637)...")
                        val pptpVerified = probePptpControl(host, pptpPort)

                        if (!isRunning.get()) return@Thread

                        if (pptpVerified) {
                            emitStatus(
                                "PPTP_HANDSHAKE",
                                "PPTP $host:$pptpPort verified! Establishing real Android TUN (trying SSTP 443 / L2TP 1701 with same PPP credentials)..."
                            )
                        } else {
                            emitStatus(
                                "CONNECTING_TCP",
                                "PPTP TCP $pptpPort unreachable; trying SSTP 443 & L2TP 1701 on $host..."
                            )
                        }

                        var sstpErr: String? = null
                        if (isRunning.get()) {
                            try {
                                val established = runSstpTunnel(
                                    host = host,
                                    port = 443,
                                    username = username,
                                    password = password,
                                    mtu = mtu,
                                    profileName = profileName,
                                    subnets = subnets,
                                    fullTunnel = fullTunnel,
                                    throwOnConnectFail = true,
                                    connectTimeoutMs = 4500
                                )
                                if (established) return@Thread
                            } catch (e: Exception) {
                                sstpErr = e.message ?: e.javaClass.simpleName
                                // If authentication failed (wrong password), do not fall through
                                if (sstpErr.contains("Authentication failed", ignoreCase = true) ||
                                    sstpErr.contains("Wrong", ignoreCase = true)
                                ) {
                                    throw IllegalStateException(sstpErr)
                                }
                            }
                        }

                        var l2tpErr: String? = null
                        if (isRunning.get()) {
                            try {
                                val established = runL2tpTunnel(
                                    host = host,
                                    port = 1701,
                                    username = username,
                                    password = password,
                                    mtu = mtu,
                                    profileName = profileName,
                                    subnets = subnets,
                                    fullTunnel = fullTunnel,
                                    throwOnConnectFail = true,
                                    handshakeTimeoutMs = 6000L
                                )
                                if (established) return@Thread
                            } catch (e: Exception) {
                                l2tpErr = e.message ?: e.javaClass.simpleName
                                if (l2tpErr.contains("Authentication failed", ignoreCase = true) ||
                                    l2tpErr.contains("Wrong", ignoreCase = true)
                                ) {
                                    throw IllegalStateException(l2tpErr)
                                }
                            }
                        }

                        if (!isRunning.get()) return@Thread

                        if (pptpVerified) {
                            throw IllegalStateException(
                                "PPTP TCP $pptpPort reachable on $host, but Android 12+ blocks raw GRE (Proto 47) without root. " +
                                    "Enable 1-line L2TP or SSTP on MikroTik (uses SAME PPTP username/password):\n" +
                                    "/interface l2tp-server server set enabled=yes use-ipsec=no\n" +
                                    "OR /interface sstp-server server set enabled=yes\n" +
                                    "Or switch to 'VPS PPTP Relay' mode."
                            )
                        } else {
                            throw IllegalStateException(
                                "Could not reach $host on PPTP:$pptpPort, SSTP:443 ($sstpErr) or L2TP:1701 ($l2tpErr). " +
                                    "Check MikroTik Public IP, Firewall rules, and internet connection."
                            )
                        }
                    }
                }
            } catch (e: Exception) {
                if (isRunning.get()) {
                    emitStatus(
                        status = "ERROR",
                        message = "VPN Connection Failed",
                        error = e.message ?: e.javaClass.simpleName
                    )
                }
            } finally {
                val wasRunning = isRunning.getAndSet(false)
                closeResources()
                if (wasRunning && lastStatusMap["status"] != "ERROR") {
                    emitStatus("DISCONNECTED", "VPN Tunnel Disconnected")
                }
                stopForeground(STOP_FOREGROUND_REMOVE)
            }
        }, "UniversalVpnWorker")
        workerThread?.start()
    }

    // =========================================================================
    // RFC 2637 PPTP TCP 1723 Probe (SCCRQ/SCCRP + OCRQ/OCRP)
    // =========================================================================

    private fun probePptpControl(host: String, port: Int): Boolean {
        var sock: Socket? = null
        return try {
            sock = Socket()
            protect(sock)
            sock.connect(InetSocketAddress(host, port), 5000)
            sock.soTimeout = 5000
            val out = DataOutputStream(sock.getOutputStream())
            val inp = DataInputStream(sock.getInputStream())

            out.write(buildPptpSccrq())
            out.flush()
            val sccrp = readPptpControlPacket(inp)
            if (sccrp.size < 16 || readU16(sccrp, 8) != CTRL_MSG_SCCRP || (sccrp[14].toInt() and 0xFF) != 1) {
                return false
            }

            val callId = ((System.currentTimeMillis() and 0x7FFF).toInt()).coerceAtLeast(1)
            out.write(buildPptpOcrq(callId))
            out.flush()
            val ocrp = readPptpControlPacket(inp)
            ocrp.size >= 20 && readU16(ocrp, 8) == CTRL_MSG_OCRP && (ocrp[16].toInt() and 0xFF) == 1
        } catch (_: Exception) {
            false
        } finally {
            try {
                sock?.close()
            } catch (_: Exception) {}
        }
    }

    private fun buildPptpSccrq(): ByteArray {
        val buf = ByteBuffer.allocate(156).order(ByteOrder.BIG_ENDIAN)
        buf.putShort(156)
        buf.putShort(1)
        buf.putInt(PPTP_MAGIC_COOKIE)
        buf.putShort(CTRL_MSG_SCCRQ.toShort())
        buf.putShort(0)
        buf.putShort(0x0100)
        buf.putShort(0)
        buf.putInt(3)
        buf.putInt(3)
        buf.putShort(1)
        buf.putShort(1)
        buf.put("UniversalWebUI".toByteArray(Charsets.US_ASCII))
        buf.position(28 + 64)
        buf.put("NetworkEngineer".toByteArray(Charsets.US_ASCII))
        return buf.array()
    }

    private fun buildPptpOcrq(callId: Int): ByteArray {
        val buf = ByteBuffer.allocate(168).order(ByteOrder.BIG_ENDIAN)
        buf.putShort(168)
        buf.putShort(1)
        buf.putInt(PPTP_MAGIC_COOKIE)
        buf.putShort(CTRL_MSG_OCRQ.toShort())
        buf.putShort(0)
        buf.putShort(callId.toShort())
        buf.putShort(1)
        buf.putInt(300)
        buf.putInt(100000000)
        buf.putInt(3)
        buf.putInt(3)
        buf.putShort(64)
        buf.putShort(0)
        buf.putShort(0)
        buf.putShort(0)
        return buf.array()
    }

    private fun readPptpControlPacket(inp: DataInputStream): ByteArray {
        val len = inp.readUnsignedShort()
        if (len < 12 || len > 4096) throw IllegalStateException("Invalid PPTP packet len: $len")
        val pkt = ByteArray(len)
        pkt[0] = ((len ushr 8) and 0xFF).toByte()
        pkt[1] = (len and 0xFF).toByte()
        inp.readFully(pkt, 2, len - 2)
        return pkt
    }

    // =========================================================================
    // Transport 1: Real MS-SSTP over TCP 443 TLS (Full-Duplex TUN)
    // =========================================================================

    private fun runSstpTunnel(
        host: String,
        port: Int,
        username: String,
        password: String,
        mtu: Int,
        profileName: String,
        subnets: List<String>,
        fullTunnel: Boolean = true,
        throwOnConnectFail: Boolean = true,
        connectTimeoutMs: Int = 8000
    ): Boolean {
        emitStatus("CONNECTING_TCP", "Connecting SSTP TLS to $host:$port...")

        val trustAll = arrayOf<TrustManager>(object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {}
            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {}
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        })
        val sslCtx = SSLContext.getInstance("TLS")
        sslCtx.init(null, trustAll, random)

        val resolvedServerAddr = InetAddress.getByName(host)
        val rawSock = Socket()
        protect(rawSock)
        rawSock.tcpNoDelay = true
        try {
            rawSock.receiveBufferSize = 512 * 1024
            rawSock.sendBufferSize = 512 * 1024
        } catch (_: Exception) {}
        rawSock.connect(InetSocketAddress(resolvedServerAddr, port), connectTimeoutMs)
        val sslSock = sslCtx.socketFactory.createSocket(rawSock, host, port, true) as SSLSocket
        sslSock.soTimeout = 8000
        sslSock.startHandshake()
        activeTcpSocket = sslSock

        var certHash = ByteArray(32)
        try {
            val peerCert = sslSock.session.peerCertificates.firstOrNull()
            if (peerCert != null) {
                certHash = sha256(peerCert.encoded)
            }
        } catch (_: Exception) {}

        val outLock = Any()
        val out: OutputStream = sslSock.outputStream
        val inp: InputStream = sslSock.inputStream

        fun sendRaw(data: ByteArray) {
            synchronized(outLock) {
                out.write(data)
                out.flush()
            }
        }

        // 1. HTTP SSTP_DUPLEX_POST
        val corrId = UUID.randomUUID().toString().uppercase()
        val httpReq = (
            "SSTP_DUPLEX_POST /sra_{BA195980-CD49-458b-9E23-C84EE0ADCD75}/ HTTP/1.1\r\n" +
                "Host: $host\r\n" +
                "SSTPCORRELATIONID: {$corrId}\r\n" +
                "Content-Length: 18446744073709551615\r\n\r\n"
            ).toByteArray(Charsets.US_ASCII)
        sendRaw(httpReq)

        val headerBuf = ByteArrayOutputStream()
        val singleBuf = ByteArray(1)
        var tail = 0
        while (headerBuf.size() < 4096) {
            val r = inp.read(singleBuf)
            if (r <= 0) throw IllegalStateException("SSTP server closed connection during HTTP handshake")
            val b = singleBuf[0].toInt() and 0xFF
            headerBuf.write(b)
            tail = ((tail shl 8) or b)
            if (tail == 0x0D0A0D0A) break
        }
        val headerStr = headerBuf.toString("US-ASCII")
        val statusLine = headerStr.lineSequence().firstOrNull() ?: ""
        if (!statusLine.contains("200")) {
            throw IllegalStateException("SSTP HTTP rejected: $statusLine")
        }

        emitStatus("AUTHENTICATING", "SSTP TLS duplex active, negotiating PPP ($username)...")

        // 2. Send SSTP_MSG_CALL_CONNECT_REQUEST (14 bytes)
        val connReq = ByteBuffer.allocate(14).order(ByteOrder.BIG_ENDIAN).apply {
            put(0x10.toByte())
            put(0x01.toByte())
            putShort(14)
            putShort(0x0001)
            putShort(1)
            put(0x00.toByte())
            put(0x01.toByte())
            putShort(6)
            putShort(0x0001)
        }.array()
        sendRaw(connReq)

        var serverNonce = ByteArray(32)
        var fatalError: String? = null
        var tunnelUp = false
        var stage = "WAIT_ACK"

        fun sendSstpPpp(pppFrame: ByteArray) {
            val total = 4 + pppFrame.size
            val pkt = ByteArray(total)
            pkt[0] = 0x10
            pkt[1] = 0x00
            pkt[2] = ((total ushr 8) and 0xFF).toByte()
            pkt[3] = (total and 0xFF).toByte()
            System.arraycopy(pppFrame, 0, pkt, 4, pppFrame.size)
            try {
                sendRaw(pkt)
            } catch (_: Exception) {}
        }

        fun sendSstpCallConnected(hlak: ByteArray) {
            val attrBody = ByteArray(100)
            attrBody[3] = 0x02 // SHA-256
            System.arraycopy(serverNonce, 0, attrBody, 4, 32)
            System.arraycopy(certHash, 0, attrBody, 36, 32)
            // last 32 bytes are 0 for MAC computation

            val msgZero = ByteBuffer.allocate(8 + 4 + attrBody.size).order(ByteOrder.BIG_ENDIAN).apply {
                put(0x10.toByte())
                put(0x01.toByte())
                putShort((8 + 4 + attrBody.size).toShort())
                putShort(0x0004) // CALL_CONNECTED
                putShort(1)      // 1 attr
                put(0x00.toByte())
                put(0x03.toByte()) // Crypto Binding attr
                putShort((4 + attrBody.size).toShort())
                put(attrBody)
            }.array()

            val nonZeroHlak = hlak.any { it.toInt() != 0 }
            val mac = if (nonZeroHlak) {
                val seedPrefix = "SSTP inner method derived CMK".toByteArray(Charsets.US_ASCII)
                val cmkSeed = seedPrefix + byteArrayOf(0x20, 0x00, 0x01)
                val cmk = hmacSha256(hlak, cmkSeed)
                hmacSha256(cmk, msgZero)
            } else {
                ByteArray(32)
            }

            System.arraycopy(mac, 0, msgZero, msgZero.size - 32, 32)
            sendRaw(msgZero)
        }

        val ppp = PppEngine(
            username = username,
            password = password,
            random = random,
            sendPpp = { frame -> sendSstpPpp(frame) },
            onIpcpUp = { clientIp, gatewayIp, dnsIp, hlak ->
                try {
                    sendSstpCallConnected(hlak)
                    val appliedRoutes = openAndroidTunAndStartReader(
                        profileName = "$profileName (SSTP)",
                        serverAddr = resolvedServerAddr,
                        clientIp = clientIp,
                        gatewayIp = gatewayIp,
                        dnsIp = dnsIp,
                        mtu = mtu,
                        subnets = subnets,
                        fullTunnel = fullTunnel,
                        onTunIpv4Packet = { ipPkt ->
                            val framed = ByteArray(4 + ipPkt.size)
                            framed[0] = 0xFF.toByte()
                            framed[1] = 0x03
                            framed[2] = 0x00
                            framed[3] = 0x21
                            System.arraycopy(ipPkt, 0, framed, 4, ipPkt.size)
                            sendSstpPpp(framed)
                        }
                    )
                    stage = "UP"
                    tunnelUp = true
                    currentAssignedIp = clientIp
                    currentGatewayIp = gatewayIp
                    currentAppliedRoutes = appliedRoutes
                    currentConnectedMsg = "SSTP TLS VPN Connected · $clientIp -> $gatewayIp"
                    startForegroundWithNotification("Connected SSTP · $clientIp ($host)")
                    emitStatus(
                        status = "CONNECTED",
                        message = currentConnectedMsg,
                        assignedIp = clientIp,
                        gatewayIp = gatewayIp,
                        routes = appliedRoutes
                    )
                } catch (e: Exception) {
                    fatalError = "Failed to open Android TUN: ${e.message}"
                }
            },
            onFatal = { reason -> fatalError = reason },
            onProgress = { msg -> emitStatus("AUTHENTICATING", msg) }
        )

        sslSock.soTimeout = 300
        val startMs = System.currentTimeMillis()
        val rxBuf = ByteArrayOutputStream()
        val chunk = ByteArray(4096)

        try {
            while (isRunning.get() && fatalError == null) {
                try {
                    val n = inp.read(chunk)
                    if (n < 0) {
                        fatalError = "MikroTik closed SSTP TLS stream"
                        break
                    }
                    if (n > 0) {
                        rxBuf.write(chunk, 0, n)
                    }
                } catch (_: SocketTimeoutException) {
                    // Normal poll tick
                }

                // Drain complete SSTP frames
                var bytes = rxBuf.toByteArray()
                var offset = 0
                while (bytes.size - offset >= 4) {
                    val flags = bytes[offset + 1].toInt() and 0xFF
                    val pktLen = (((bytes[offset + 2].toInt() and 0xFF) shl 8) or (bytes[offset + 3].toInt() and 0xFF)) and 0x0FFF
                    if (pktLen < 4) {
                        offset = bytes.size
                        break
                    }
                    if (bytes.size - offset < pktLen) break
                    val pkt = bytes.copyOfRange(offset, offset + pktLen)
                    offset += pktLen

                    if ((flags and 0x01) != 0) {
                        if (pkt.size >= 8) {
                            val mtype = readU16(pkt, 4)
                            when (mtype) {
                                0x0002 -> { // CALL_CONNECT_ACK
                                    if (pkt.size >= 48) {
                                        serverNonce = pkt.copyOfRange(16, 48)
                                    }
                                    stage = "PPP"
                                    ppp.start()
                                }

                                0x0005 -> { // CALL_DISCONNECT
                                    try {
                                        val ack = byteArrayOf(0x10, 0x01, 0x00, 0x08, 0x00, 0x06, 0x00, 0x00)
                                        sendRaw(ack)
                                    } catch (_: Exception) {}
                                    fatalError = "MikroTik sent SSTP CALL_DISCONNECT"
                                }

                                0x0008 -> { // ECHO_REQUEST
                                    try {
                                        val rep = byteArrayOf(0x10, 0x01, 0x00, 0x08, 0x00, 0x09, 0x00, 0x00)
                                        sendRaw(rep)
                                    } catch (_: Exception) {}
                                }
                            }
                        }
                    } else {
                        val pppFrame = pkt.copyOfRange(4, pkt.size)
                        ppp.handleFrame(pppFrame) { ipv4 ->
                            writeToTun(ipv4)
                        }
                    }
                }
                if (offset > 0) {
                    val remaining = if (offset < bytes.size) bytes.copyOfRange(offset, bytes.size) else ByteArray(0)
                    rxBuf.reset()
                    if (remaining.isNotEmpty()) rxBuf.write(remaining)
                }

                if (stage == "PPP" || stage == "UP") {
                    ppp.tick()
                }
                if (stage == "UP") {
                    maybeEmitPeriodicStats()
                }
                if (stage != "UP" && System.currentTimeMillis() - startMs > 18000L) {
                    fatalError = "SSTP PPP handshake timed out on $host:$port"
                }
            }
        } finally {
            try {
                val disc = byteArrayOf(0x10, 0x01, 0x00, 0x08, 0x00, 0x05, 0x00, 0x00)
                sendRaw(disc)
            } catch (_: Exception) {}
            try {
                sslSock.close()
            } catch (_: Exception) {}
            activeTcpSocket = null
        }

        if (fatalError != null && isRunning.get()) {
            if (throwOnConnectFail) throw IllegalStateException(fatalError)
            emitStatus("ERROR", "SSTP Connection Failed", error = fatalError)
        }
        return tunnelUp
    }

    // =========================================================================
    // Transport 2: Real RFC 2661 L2TPv2 over UDP 1701 (Full-Duplex TUN)
    // =========================================================================

    private fun runL2tpTunnel(
        host: String,
        port: Int,
        username: String,
        password: String,
        mtu: Int,
        profileName: String,
        subnets: List<String>,
        fullTunnel: Boolean = true,
        throwOnConnectFail: Boolean = true,
        handshakeTimeoutMs: Long = 10000L
    ): Boolean {
        emitStatus("CONNECTING_TCP", "Sending L2TPv2 SCCRQ to $host:$port (UDP)...")

        val remoteAddr = InetAddress.getByName(host)
        val udp = DatagramSocket()
        protect(udp)
        try {
            udp.receiveBufferSize = 512 * 1024
            udp.sendBufferSize = 512 * 1024
        } catch (_: Exception) {}
        udp.connect(remoteAddr, port)
        udp.soTimeout = 250
        activeUdpSocket = udp

        val localTid = 100 + random.nextInt(50000)
        var remoteTid = 0
        val localSid = 100 + random.nextInt(50000)
        var remoteSid = 0
        var ns = 0
        var nr = 0
        var stage = "SCCRQ"
        var fatalError: String? = null
        var tunnelUp = false

        val sendLock = Any()

        fun sendUdp(data: ByteArray) {
            synchronized(sendLock) {
                try {
                    udp.send(DatagramPacket(data, data.size))
                } catch (_: Exception) {}
            }
        }

        fun sendCtrl(tid: Int, sid: Int, avps: ByteArray) {
            val len = 12 + avps.size
            val buf = ByteBuffer.allocate(len).order(ByteOrder.BIG_ENDIAN).apply {
                putShort(0xC802.toShort())
                putShort(len.toShort())
                putShort(tid.toShort())
                putShort(sid.toShort())
                putShort((ns and 0xFFFF).toShort())
                putShort((nr and 0xFFFF).toShort())
                put(avps)
            }
            ns = (ns + 1) and 0xFFFF
            sendUdp(buf.array())
        }

        fun sendZlb() {
            val buf = ByteBuffer.allocate(12).order(ByteOrder.BIG_ENDIAN).apply {
                putShort(0xC802.toShort())
                putShort(12)
                putShort(remoteTid.toShort())
                putShort(0)
                putShort((ns and 0xFFFF).toShort())
                putShort((nr and 0xFFFF).toShort())
            }
            sendUdp(buf.array())
        }

        fun sendL2tpPpp(pppFrame: ByteArray) {
            if (remoteTid == 0 || remoteSid == 0) return
            val pkt = ByteArray(6 + pppFrame.size)
            pkt[0] = 0x00
            pkt[1] = 0x02
            pkt[2] = ((remoteTid ushr 8) and 0xFF).toByte()
            pkt[3] = (remoteTid and 0xFF).toByte()
            pkt[4] = ((remoteSid ushr 8) and 0xFF).toByte()
            pkt[5] = (remoteSid and 0xFF).toByte()
            System.arraycopy(pppFrame, 0, pkt, 6, pppFrame.size)
            sendUdp(pkt)
        }

        val ppp = PppEngine(
            username = username,
            password = password,
            random = random,
            sendPpp = { frame -> sendL2tpPpp(frame) },
            onIpcpUp = { clientIp, gatewayIp, dnsIp, _ ->
                try {
                    val appliedRoutes = openAndroidTunAndStartReader(
                        profileName = "$profileName (L2TP)",
                        serverAddr = remoteAddr,
                        clientIp = clientIp,
                        gatewayIp = gatewayIp,
                        dnsIp = dnsIp,
                        mtu = mtu,
                        subnets = subnets,
                        fullTunnel = fullTunnel,
                        onTunIpv4Packet = { ipPkt ->
                            val framed = ByteArray(4 + ipPkt.size)
                            framed[0] = 0xFF.toByte()
                            framed[1] = 0x03
                            framed[2] = 0x00
                            framed[3] = 0x21
                            System.arraycopy(ipPkt, 0, framed, 4, ipPkt.size)
                            sendL2tpPpp(framed)
                        }
                    )
                    stage = "UP"
                    tunnelUp = true
                    currentAssignedIp = clientIp
                    currentGatewayIp = gatewayIp
                    currentAppliedRoutes = appliedRoutes
                    currentConnectedMsg = "L2TPv2 VPN Connected · $clientIp -> $gatewayIp"
                    startForegroundWithNotification("Connected L2TP · $clientIp ($host)")
                    emitStatus(
                        status = "CONNECTED",
                        message = currentConnectedMsg,
                        assignedIp = clientIp,
                        gatewayIp = gatewayIp,
                        routes = appliedRoutes
                    )
                } catch (e: Exception) {
                    fatalError = "Failed to open Android TUN: ${e.message}"
                }
            },
            onFatal = { reason -> fatalError = reason },
            onProgress = { msg -> emitStatus("AUTHENTICATING", msg) }
        )

        val sccrqAvps = concatBytes(
            l2tpAvp(0, u16Bytes(1)),
            l2tpAvp(2, u16Bytes(0x0100)),
            l2tpAvp(3, u32Bytes(3)),
            l2tpAvp(7, "UniversalWebUI".toByteArray(Charsets.US_ASCII)),
            l2tpAvp(9, u16Bytes(localTid)),
            l2tpAvp(10, u16Bytes(16))
        )
        sendCtrl(0, 0, sccrqAvps)

        val startMs = System.currentTimeMillis()
        var lastRetryMs = startMs
        val rxArray = ByteArray(4096)

        try {
            while (isRunning.get() && fatalError == null) {
                try {
                    val dgram = DatagramPacket(rxArray, rxArray.size)
                    udp.receive(dgram)
                    val pkt = rxArray.copyOfRange(0, dgram.length)
                    if (pkt.size >= 6) {
                        val flags = readU16(pkt, 0)
                        val isCtrl = (flags and 0x8000) != 0
                        if (!isCtrl) {
                            var pos = 2
                            var dataEnd = pkt.size
                            if ((flags and 0x4000) != 0) {
                                if (pkt.size >= 4) {
                                    dataEnd = readU16(pkt, 2).coerceAtMost(pkt.size)
                                }
                                pos += 2
                            }
                            pos += 4 // TID + SID
                            if ((flags and 0x0800) != 0) pos += 4
                            if ((flags and 0x0200) != 0) {
                                if (pos + 2 <= dataEnd) {
                                    val offSz = readU16(pkt, pos)
                                    pos += 2 + offSz
                                } else {
                                    pos = dataEnd
                                }
                            }
                            if (pos < dataEnd) {
                                ppp.handleFrame(pkt.copyOfRange(pos, dataEnd)) { ipv4 ->
                                    writeToTun(ipv4)
                                }
                            }
                        } else if (pkt.size >= 12) {
                            val length = readU16(pkt, 2).coerceAtMost(pkt.size)
                            val pktNs = readU16(pkt, 8)
                            if (length > 12) {
                                if (pktNs == nr) {
                                    nr = (nr + 1) and 0xFFFF
                                }
                                val avps = parseL2tpAvps(pkt.copyOfRange(12, length))
                                val mtypeRaw = avps[0]
                                if (mtypeRaw != null && mtypeRaw.size >= 2) {
                                    val mtype = readU16(mtypeRaw, 0)
                                    when {
                                        mtype == 2 && stage == "SCCRQ" -> { // SCCRP
                                            avps[9]?.let { if (it.size >= 2) remoteTid = readU16(it, 0) }
                                            sendCtrl(remoteTid, 0, l2tpAvp(0, u16Bytes(3))) // SCCCN
                                            val icrq = concatBytes(
                                                l2tpAvp(0, u16Bytes(10)),
                                                l2tpAvp(14, u16Bytes(localSid)),
                                                l2tpAvp(15, u32Bytes(1))
                                            )
                                            stage = "ICRQ"
                                            sendCtrl(remoteTid, 0, icrq)
                                        }

                                        mtype == 11 && stage == "ICRQ" -> { // ICRP
                                            avps[14]?.let { if (it.size >= 2) remoteSid = readU16(it, 0) }
                                            val iccn = concatBytes(
                                                l2tpAvp(0, u16Bytes(12)),
                                                l2tpAvp(24, u32Bytes(100000000)),
                                                l2tpAvp(19, u32Bytes(1))
                                            )
                                            sendCtrl(remoteTid, remoteSid, iccn)
                                            stage = "PPP"
                                            emitStatus("AUTHENTICATING", "L2TP session up, negotiating PPP ($username)...")
                                            ppp.start()
                                        }

                                        mtype == 6 -> sendZlb() // HELLO

                                        mtype == 4 || mtype == 14 -> { // StopCCN or CDN
                                            sendZlb()
                                            fatalError = "MikroTik closed L2TP session (type=$mtype)"
                                        }

                                        else -> sendZlb()
                                    }
                                } else {
                                    sendZlb()
                                }
                            }
                        }
                    }
                } catch (_: SocketTimeoutException) {
                    // Normal tick
                }

                val now = System.currentTimeMillis()
                if (stage == "SCCRQ") {
                    if (now - startMs > handshakeTimeoutMs) {
                        fatalError = "L2TP UDP $port timed out on $host"
                    } else if (now - lastRetryMs > 2000L) {
                        lastRetryMs = now
                        ns = 0
                        sendCtrl(0, 0, sccrqAvps)
                    }
                } else if (stage == "PPP" || stage == "UP") {
                    ppp.tick()
                    if (stage == "UP") {
                        maybeEmitPeriodicStats()
                    }
                    if (stage == "PPP" && now - startMs > 20000L) {
                        fatalError = "L2TP PPP handshake timed out on $host"
                    }
                }
            }
        } finally {
            if (remoteTid != 0) {
                try {
                    if (remoteSid != 0) {
                        val cdn = concatBytes(
                            l2tpAvp(0, u16Bytes(14)),
                            l2tpAvp(1, u32Bytes(0x00010000)),
                            l2tpAvp(14, u16Bytes(localSid))
                        )
                        sendCtrl(remoteTid, remoteSid, cdn)
                    }
                    val stopCcn = concatBytes(
                        l2tpAvp(0, u16Bytes(4)),
                        l2tpAvp(9, u16Bytes(localTid)),
                        l2tpAvp(1, u32Bytes(0x00010000))
                    )
                    sendCtrl(remoteTid, 0, stopCcn)
                } catch (_: Exception) {}
            }
            try {
                udp.close()
            } catch (_: Exception) {}
            activeUdpSocket = null
        }

        if (fatalError != null && isRunning.get()) {
            if (throwOnConnectFail) throw IllegalStateException(fatalError)
            emitStatus("ERROR", "L2TP Connection Failed", error = fatalError)
        }
        return tunnelUp
    }

    private fun l2tpAvp(attrType: Int, value: ByteArray, mandatory: Boolean = true): ByteArray {
        val flagsLen = (if (mandatory) 0x8000 else 0) or (6 + value.size)
        return ByteBuffer.allocate(6 + value.size).order(ByteOrder.BIG_ENDIAN).apply {
            putShort(flagsLen.toShort())
            putShort(0)
            putShort(attrType.toShort())
            put(value)
        }.array()
    }

    private fun parseL2tpAvps(data: ByteArray): Map<Int, ByteArray> {
        val map = mutableMapOf<Int, ByteArray>()
        var pos = 0
        while (pos + 6 <= data.size) {
            val flagsLen = readU16(data, pos)
            val vendor = readU16(data, pos + 2)
            val atype = readU16(data, pos + 4)
            val alen = flagsLen and 0x03FF
            if (alen < 6 || pos + alen > data.size) break
            if (vendor == 0) {
                map[atype] = data.copyOfRange(pos + 6, pos + alen)
            }
            pos += alen
        }
        return map
    }

    // =========================================================================
    // Android TUN Builder + Full-Duplex Packet Reader/Writer
    // =========================================================================

    private fun openAndroidTunAndStartReader(
        profileName: String,
        serverAddr: InetAddress,
        clientIp: String,
        gatewayIp: String,
        dnsIp: String,
        mtu: Int,
        subnets: List<String>,
        fullTunnel: Boolean,
        onTunIpv4Packet: (ByteArray) -> Unit
    ): List<String> {
        txPackets.set(0)
        rxPackets.set(0)
        lastStatsEmitMs = System.currentTimeMillis()

        val effectiveMtu = mtu.coerceIn(1200, 1280)
        val maxTcpMss = effectiveMtu - 40

        val builder = Builder()
            .setSession("Universal WebUI · $profileName")
            .setBlocking(true)
            .setMtu(effectiveMtu)
            .addAddress(clientIp, 32)
            .allowFamily(OsConstants.AF_INET)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }

        // Smart DNS priority:
        // If MikroTik IPCP provides a real non-private DNS (ISP/Public DNS), put it FIRST so
        // ISP networks that block external 8.8.8.8 still resolve DNS immediately; otherwise put
        // 8.8.8.8 / 1.1.1.1 first so private gateway IPs without allow-remote-requests never stall.
        val dnsList = linkedSetOf<String>()
        val hasValidDns = dnsIp.isNotEmpty() && dnsIp != "0.0.0.0"
        if (hasValidDns && !isPrivateOrLocalIpv4(dnsIp)) {
            dnsList.add(dnsIp)
        }
        dnsList.add("8.8.8.8")
        dnsList.add("1.1.1.1")
        if (hasValidDns) {
            dnsList.add(dnsIp)
        }
        for (dns in dnsList) {
            builder.addDnsServer(dns)
        }

        val appliedRoutes = mutableListOf<String>()
        val hasFull = fullTunnel || subnets.any { it.trim() == "0.0.0.0/0" || it.trim() == "0.0.0.0" }
        if (hasFull) {
            // Full-tunnel default route: routes ALL mobile internet traffic via MikroTik VPN
            // so the mobile phone's Public IP changes to the MikroTik router's Public IP.
            // Because AF_INET6 is NOT allowed/added, Android automatically prevents IPv6 leaks.
            builder.addRoute("0.0.0.0", 0)
            // Exclude VPN server's own IP/32 on Android 13+ as extra protection against routing loops
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                try {
                    builder.excludeRoute(IpPrefix(serverAddr, 32))
                } catch (_: Exception) {}
            }
            appliedRoutes.add("0.0.0.0/0 (Full Tunnel · Change Public IP)")
        } else {
            for (cidr in subnets) {
                val parsed = parseCidr(cidr)
                if (parsed != null) {
                    val key = "${parsed.first}/${parsed.second}"
                    if (key !in appliedRoutes) {
                        builder.addRoute(parsed.first, parsed.second)
                        appliedRoutes.add(key)
                    }
                }
            }
            // Ensure MikroTik VPN gateway /24 is always routed through tun0
            val gwParts = gatewayIp.split(".")
            if (gwParts.size == 4) {
                val gwNet = "${gwParts[0]}.${gwParts[1]}.${gwParts[2]}.0/24"
                if (gwNet !in appliedRoutes && !gwNet.startsWith("127.")) {
                    builder.addRoute("${gwParts[0]}.${gwParts[1]}.${gwParts[2]}.0", 24)
                    appliedRoutes.add(gwNet)
                }
            }
            if (appliedRoutes.isEmpty()) {
                builder.addRoute("192.168.88.0", 24)
                appliedRoutes.add("192.168.88.0/24")
            }
        }

        val tun = builder.establish()
            ?: throw IllegalStateException("Android VpnService.Builder.establish() returned null")
        vpnInterface = tun
        tunOutStream = FileOutputStream(tun.fileDescriptor)

        val reader = Thread({
            val tunIn = FileInputStream(tun.fileDescriptor)
            val buf = ByteArray(4096)
            try {
                while (isRunning.get() && vpnInterface != null) {
                    val len = try {
                        tunIn.read(buf)
                    } catch (e: Exception) {
                        if (!isRunning.get() || vpnInterface == null) break
                        Thread.sleep(5)
                        continue
                    }
                    if (len < 0) break
                    if (len == 0) {
                        // Never exit reader on 0-byte read (non-blocking EAGAIN edge case)
                        Thread.sleep(5)
                        continue
                    }
                    // Forward IPv4 packets only (version nibble == 4)
                    val version = (buf[0].toInt() and 0xF0) ushr 4
                    if (version == 4 && len >= 20) {
                        val ipTotalLen = readU16(buf, 2)
                        val pktLen = if (ipTotalLen in 20..len) ipTotalLen else len
                        val pkt = buf.copyOfRange(0, pktLen)
                        clampTcpSynMss(pkt, maxTcpMss)
                        txPackets.incrementAndGet()
                        onTunIpv4Packet(pkt)
                    }
                }
            } catch (_: Exception) {
                // Closed on disconnect
            }
        }, "UniversalTunReader")
        reader.priority = Thread.MAX_PRIORITY - 1
        tunReaderThread = reader
        reader.start()

        return appliedRoutes
    }

    /**
     * Clamps TCP SYN MSS option to [maxMss] (e.g. 1300) and recomputes TCP checksum so
     * HTTPS sites & apps load smoothly over L2TP/SSTP mobile 4G/LTE without PMTUD stalls.
     */
    private fun clampTcpSynMss(pkt: ByteArray, maxMss: Int) {
        if (pkt.size < 40) return
        if ((pkt[9].toInt() and 0xFF) != 6) return // TCP only
        val ihl = (pkt[0].toInt() and 0x0F) * 4
        if (ihl < 20 || pkt.size < ihl + 20) return
        val tcpFlags = pkt[ihl + 13].toInt() and 0xFF
        if ((tcpFlags and 0x02) == 0) return // SYN only
        val tcpHdrLen = ((pkt[ihl + 12].toInt() ushr 4) and 0x0F) * 4
        if (tcpHdrLen <= 20 || ihl + tcpHdrLen > pkt.size) return

        var pos = ihl + 20
        val end = ihl + tcpHdrLen
        var modified = false
        while (pos < end) {
            val kind = pkt[pos].toInt() and 0xFF
            if (kind == 0) break // EOL
            if (kind == 1) {
                pos += 1 // NOP
                continue
            }
            if (pos + 1 >= end) break
            val optLen = pkt[pos + 1].toInt() and 0xFF
            if (optLen < 2 || pos + optLen > end) break
            if (kind == 2 && optLen == 4) {
                val curMss = ((pkt[pos + 2].toInt() and 0xFF) shl 8) or (pkt[pos + 3].toInt() and 0xFF)
                if (curMss > maxMss) {
                    pkt[pos + 2] = ((maxMss ushr 8) and 0xFF).toByte()
                    pkt[pos + 3] = (maxMss and 0xFF).toByte()
                    modified = true
                }
                break
            }
            pos += optLen
        }
        if (!modified) return

        // Recompute full IPv4 TCP checksum cleanly (alignment-independent)
        val totalLen = ((pkt[2].toInt() and 0xFF) shl 8) or (pkt[3].toInt() and 0xFF)
        val safeTotal = totalLen.coerceAtMost(pkt.size)
        val tcpLen = safeTotal - ihl
        if (tcpLen < 20) return

        pkt[ihl + 16] = 0
        pkt[ihl + 17] = 0

        var sum = 0
        // Pseudo-header: src IP (12..15), dst IP (16..19), proto (6), tcpLen
        sum += ((pkt[12].toInt() and 0xFF) shl 8) or (pkt[13].toInt() and 0xFF)
        sum += ((pkt[14].toInt() and 0xFF) shl 8) or (pkt[15].toInt() and 0xFF)
        sum += ((pkt[16].toInt() and 0xFF) shl 8) or (pkt[17].toInt() and 0xFF)
        sum += ((pkt[18].toInt() and 0xFF) shl 8) or (pkt[19].toInt() and 0xFF)
        sum += 6
        sum += tcpLen

        var idx = ihl
        while (idx + 1 < safeTotal) {
            sum += ((pkt[idx].toInt() and 0xFF) shl 8) or (pkt[idx + 1].toInt() and 0xFF)
            idx += 2
        }
        if (idx < safeTotal) {
            sum += (pkt[idx].toInt() and 0xFF) shl 8
        }
        while ((sum ushr 16) != 0) {
            sum = (sum and 0xFFFF) + (sum ushr 16)
        }
        val csum = sum.inv() and 0xFFFF
        pkt[ihl + 16] = ((csum ushr 8) and 0xFF).toByte()
        pkt[ihl + 17] = (csum and 0xFF).toByte()
    }

    private fun isPrivateOrLocalIpv4(ip: String): Boolean {
        val parts = ip.trim().split(".")
        if (parts.size != 4) return true
        val o1 = parts[0].toIntOrNull() ?: return true
        val o2 = parts[1].toIntOrNull() ?: return true
        return o1 == 0 ||
            o1 == 10 ||
            o1 == 127 ||
            (o1 == 172 && o2 in 16..31) ||
            (o1 == 192 && o2 == 168) ||
            (o1 == 100 && o2 in 64..127)
    }

    private fun writeToTun(ipv4Packet: ByteArray) {
        val out = tunOutStream ?: return
        if (ipv4Packet.size < 20) return
        val version = (ipv4Packet[0].toInt() and 0xF0) ushr 4
        if (version != 4) return
        val ipTotalLen = readU16(ipv4Packet, 2)
        if (ipTotalLen < 20 || ipTotalLen > ipv4Packet.size) return
        val cleanPkt = if (ipTotalLen == ipv4Packet.size) ipv4Packet else ipv4Packet.copyOfRange(0, ipTotalLen)
        try {
            clampTcpSynMss(cleanPkt, 1240)
            synchronized(tunWriteLock) {
                out.write(cleanPkt)
            }
            rxPackets.incrementAndGet()
        } catch (_: Exception) {}
    }

    private fun maybeEmitPeriodicStats() {
        val now = System.currentTimeMillis()
        if (now - lastStatsEmitMs < 2000L) return
        lastStatsEmitMs = now
        emitStatus(
            status = "CONNECTED",
            message = currentConnectedMsg,
            assignedIp = currentAssignedIp,
            gatewayIp = currentGatewayIp,
            routes = currentAppliedRoutes
        )
    }

    // =========================================================================
    // RFC 1661 PPP State Machine (LCP + PAP / CHAP-MD5 / MS-CHAPv2 + IPCP)
    // =========================================================================

    private inner class PppEngine(
        private val username: String,
        private val password: String,
        private val random: SecureRandom,
        private val sendPpp: (ByteArray) -> Unit,
        private val onIpcpUp: (String, String, String, ByteArray) -> Unit,
        private val onFatal: (String) -> Unit,
        private val onProgress: (String) -> Unit
    ) {
        private val localMagic = random.nextInt()
        private var nextId = 1

        private var lcpLocalAcked = false
        private var lcpRemoteAcked = false
        private var lcpSendMru = true
        private var localMru = 1280
        private var lcpSendMagic = true
        private var lastLcpReqMs = 0L

        private var authProto: String? = null
        private var authStarted = false
        private var authDone = false
        private var mschapv2Hlak = ByteArray(32)

        private var ipcpStarted = false
        private var ipcpLocalAcked = false
        private var ipcpRemoteAcked = false
        private var ipcpSendDns = true
        private var lastIpcpReqMs = 0L

        private var clientIp = "0.0.0.0"
        private var gatewayIp = "0.0.0.0"
        private var dnsIp = "0.0.0.0"
        private var upNotified = false
        private var lastEchoMs = System.currentTimeMillis()

        private fun nextPppId(): Int {
            val v = nextId
            nextId = (nextId % 254) + 1
            return v
        }

        private fun send(proto: Int, payload: ByteArray) {
            val frame = ByteArray(4 + payload.size)
            frame[0] = 0xFF.toByte()
            frame[1] = 0x03
            frame[2] = ((proto ushr 8) and 0xFF).toByte()
            frame[3] = (proto and 0xFF).toByte()
            System.arraycopy(payload, 0, frame, 4, payload.size)
            sendPpp(frame)
        }

        fun start() {
            sendLcpConfReq()
        }

        fun tick() {
            val now = System.currentTimeMillis()
            if (!lcpLocalAcked && now - lastLcpReqMs > 2000L) {
                sendLcpConfReq()
            } else if (authDone && !ipcpLocalAcked && now - lastIpcpReqMs > 2000L) {
                sendIpcpConfReq()
            } else if (upNotified && now - lastEchoMs > 20000L) {
                lastEchoMs = now
                val echo = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).apply {
                    put(9.toByte())
                    put(nextPppId().toByte())
                    putShort(8)
                    putInt(localMagic)
                }.array()
                send(PROTO_LCP, echo)
            }
        }

        private fun sendLcpConfReq() {
            lastLcpReqMs = System.currentTimeMillis()
            val opts = ByteArrayOutputStream()
            if (lcpSendMru) {
                opts.write(byteArrayOf(1, 4, ((localMru ushr 8) and 0xFF).toByte(), (localMru and 0xFF).toByte()))
            }
            if (lcpSendMagic) {
                val b = ByteBuffer.allocate(6).order(ByteOrder.BIG_ENDIAN).apply {
                    put(5.toByte())
                    put(6.toByte())
                    putInt(localMagic)
                }.array()
                opts.write(b)
            }
            val optBytes = opts.toByteArray()
            val pkt = ByteBuffer.allocate(4 + optBytes.size).order(ByteOrder.BIG_ENDIAN).apply {
                put(1.toByte())
                put(nextPppId().toByte())
                putShort((4 + optBytes.size).toShort())
                put(optBytes)
            }.array()
            send(PROTO_LCP, pkt)
        }

        private fun sendIpcpConfReq() {
            ipcpStarted = true
            lastIpcpReqMs = System.currentTimeMillis()
            val opts = ByteArrayOutputStream()
            opts.write(byteArrayOf(3, 6))
            opts.write(ipv4ToBytes(clientIp))
            if (ipcpSendDns) {
                opts.write(byteArrayOf(129.toByte(), 6))
                opts.write(ipv4ToBytes(dnsIp))
            }
            val optBytes = opts.toByteArray()
            val pkt = ByteBuffer.allocate(4 + optBytes.size).order(ByteOrder.BIG_ENDIAN).apply {
                put(1.toByte())
                put(nextPppId().toByte())
                putShort((4 + optBytes.size).toShort())
                put(optBytes)
            }.array()
            send(PROTO_IPCP, pkt)
        }

        private fun maybeStartAuthOrIpcp() {
            if (!lcpLocalAcked || !lcpRemoteAcked) return
            if (authDone) {
                if (!ipcpStarted) sendIpcpConfReq()
                return
            }
            if (authStarted) return
            authStarted = true
            when (authProto) {
                "pap" -> {
                    onProgress("Authenticating via PAP as '$username'...")
                    val u = username.toByteArray(Charsets.UTF_8)
                    val p = password.toByteArray(Charsets.UTF_8)
                    val body = ByteArray(2 + u.size + p.size)
                    body[0] = u.size.toByte()
                    System.arraycopy(u, 0, body, 1, u.size)
                    body[1 + u.size] = p.size.toByte()
                    System.arraycopy(p, 0, body, 2 + u.size, p.size)
                    val pkt = ByteBuffer.allocate(4 + body.size).order(ByteOrder.BIG_ENDIAN).apply {
                        put(1.toByte())
                        put(nextPppId().toByte())
                        putShort((4 + body.size).toShort())
                        put(body)
                    }.array()
                    send(PROTO_PAP, pkt)
                }

                "chap-md5", "mschapv2" -> {
                    onProgress("Waiting for MikroTik ${authProto!!.uppercase()} challenge...")
                }

                else -> {
                    authDone = true
                    sendIpcpConfReq()
                }
            }
        }

        private fun maybeNotifyUp() {
            if (upNotified) return
            if (ipcpLocalAcked && ipcpRemoteAcked && clientIp != "0.0.0.0") {
                upNotified = true
                val gw = if (gatewayIp != "0.0.0.0") gatewayIp else clientIp
                onIpcpUp(clientIp, gw, dnsIp, mschapv2Hlak)
            }
        }

        fun handleFrame(frame: ByteArray, onIpv4: (ByteArray) -> Unit) {
            if (frame.size < 2) return
            var idx = 0
            if ((frame[0].toInt() and 0xFF) == 0xFF && (frame[1].toInt() and 0xFF) == 0x03) {
                idx = 2
            }
            if (idx >= frame.size) return
            val proto: Int
            if ((frame[idx].toInt() and 1) != 0) {
                proto = frame[idx].toInt() and 0xFF
                idx += 1
            } else {
                if (idx + 2 > frame.size) return
                proto = readU16(frame, idx)
                idx += 2
            }
            val payload = frame.copyOfRange(idx, frame.size)

            when (proto) {
                PROTO_IP -> if (upNotified && payload.size >= 20) onIpv4(payload)
                PROTO_LCP -> handleLcp(payload)
                PROTO_PAP -> handlePap(payload)
                PROTO_CHAP -> handleChap(payload)
                PROTO_IPCP -> handleIpcp(payload)
                PROTO_CCP, PROTO_IPV6CP -> {
                    val sample = payload.copyOfRange(0, payload.size.coerceAtMost(64))
                    val rej = ByteBuffer.allocate(6 + sample.size).order(ByteOrder.BIG_ENDIAN).apply {
                        put(8.toByte())
                        put(nextPppId().toByte())
                        putShort((6 + sample.size).toShort())
                        putShort(proto.toShort())
                        put(sample)
                    }.array()
                    send(PROTO_LCP, rej)
                }
            }
        }

        private fun parseOptions(data: ByteArray): List<Pair<Int, ByteArray>> {
            val opts = mutableListOf<Pair<Int, ByteArray>>()
            var pos = 0
            while (pos + 2 <= data.size) {
                val otype = data[pos].toInt() and 0xFF
                val olen = data[pos + 1].toInt() and 0xFF
                if (olen < 2 || pos + olen > data.size) break
                opts.add(Pair(otype, data.copyOfRange(pos, pos + olen)))
                pos += olen
            }
            return opts
        }

        private fun handleLcp(data: ByteArray) {
            if (data.size < 4) return
            val code = data[0].toInt() and 0xFF
            val ident = data[1].toInt() and 0xFF
            val length = readU16(data, 2).coerceAtMost(data.size)
            val body = data.copyOfRange(4, length)

            when (code) {
                1 -> { // Configure-Request
                    val rejects = ByteArrayOutputStream()
                    val naks = ByteArrayOutputStream()
                    for ((otype, raw) in parseOptions(body)) {
                        if (otype == 3 && raw.size >= 4) {
                            val ap = readU16(raw, 2)
                            when {
                                ap == PROTO_PAP -> authProto = "pap"
                                ap == PROTO_CHAP && raw.size >= 5 -> {
                                    when (raw[4].toInt() and 0xFF) {
                                        0x05 -> authProto = "chap-md5"
                                        0x81 -> authProto = "mschapv2"
                                        else -> naks.write(byteArrayOf(3, 5, 0xC2.toByte(), 0x23, 0x81.toByte()))
                                    }
                                }

                                else -> naks.write(byteArrayOf(3, 5, 0xC2.toByte(), 0x23, 0x81.toByte()))
                            }
                        } else if (otype in listOf(1, 2, 5)) {
                            // Accept MRU, ACCM, Magic only (reject PFC/ACFC so framing stays clean FF 03)
                        } else {
                            rejects.write(raw)
                        }
                    }

                    val rejBytes = rejects.toByteArray()
                    val nakBytes = naks.toByteArray()
                    when {
                        rejBytes.isNotEmpty() -> sendPppCtrl(PROTO_LCP, 4, ident, rejBytes)
                        nakBytes.isNotEmpty() -> sendPppCtrl(PROTO_LCP, 3, ident, nakBytes)
                        else -> {
                            sendPppCtrl(PROTO_LCP, 2, ident, body)
                            lcpRemoteAcked = true
                            maybeStartAuthOrIpcp()
                        }
                    }
                }

                2 -> { // Configure-Ack
                    lcpLocalAcked = true
                    maybeStartAuthOrIpcp()
                }

                3 -> { // Configure-Nak (adopt MikroTik's suggested MRU if requested)
                    for ((otype, raw) in parseOptions(body)) {
                        if (otype == 1 && raw.size == 4) {
                            localMru = readU16(raw, 2).coerceIn(1200, 1460)
                        }
                    }
                    sendLcpConfReq()
                }

                4 -> { // Configure-Reject
                    for ((otype, _) in parseOptions(body)) {
                        if (otype == 1) lcpSendMru = false
                        if (otype == 5) lcpSendMagic = false
                    }
                    sendLcpConfReq()
                }

                5 -> { // Terminate-Request
                    sendPppCtrl(PROTO_LCP, 6, ident, ByteArray(0))
                    onFatal("MikroTik sent LCP Terminate-Request (check PPP secret/profile or encryption=required).")
                }

                9 -> { // Echo-Request
                    val reply = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).apply {
                        put(10.toByte())
                        put(ident.toByte())
                        putShort(8)
                        putInt(localMagic)
                    }.array()
                    send(PROTO_LCP, reply)
                }
            }
        }

        private fun handlePap(data: ByteArray) {
            if (data.size < 4) return
            val code = data[0].toInt() and 0xFF
            val length = readU16(data, 2).coerceAtMost(data.size)
            val msg = if (length > 5) String(data.copyOfRange(5, length), Charsets.UTF_8).trim() else ""
            if (code == 2) {
                authDone = true
                onProgress("PAP authenticated, requesting IP...")
                sendIpcpConfReq()
            } else if (code == 3) {
                onFatal("Authentication failed on MikroTik: ${msg.ifEmpty { "Wrong username or password" }}")
            }
        }

        private fun handleChap(data: ByteArray) {
            if (data.size < 4) return
            val code = data[0].toInt() and 0xFF
            val ident = data[1].toInt() and 0xFF
            val length = readU16(data, 2).coerceAtMost(data.size)
            val body = data.copyOfRange(4, length)

            when (code) {
                1 -> { // Challenge
                    if (body.isEmpty()) return
                    val valLen = body[0].toInt() and 0xFF
                    if (1 + valLen > body.size) return
                    val challenge = body.copyOfRange(1, 1 + valLen)
                    val userBytes = username.toByteArray(Charsets.UTF_8)

                    if (authProto == "mschapv2" || (valLen == 16 && authProto != "chap-md5")) {
                        onProgress("Answering MS-CHAPv2 challenge as '$username'...")
                        val peerCh = ByteArray(16)
                        random.nextBytes(peerCh)
                        val (ntResp, hlak) = mschapv2GenerateResponse(challenge, peerCh, username, password)
                        mschapv2Hlak = hlak
                        val value = ByteArray(49)
                        System.arraycopy(peerCh, 0, value, 0, 16)
                        // bytes 16..23 are 0
                        System.arraycopy(ntResp, 0, value, 24, 24)
                        value[48] = 0
                        val respBody = ByteArray(1 + value.size + userBytes.size)
                        respBody[0] = value.size.toByte()
                        System.arraycopy(value, 0, respBody, 1, value.size)
                        System.arraycopy(userBytes, 0, respBody, 1 + value.size, userBytes.size)
                        sendPppCtrl(PROTO_CHAP, 2, ident, respBody)
                    } else {
                        onProgress("Answering CHAP-MD5 challenge as '$username'...")
                        val md5 = MessageDigest.getInstance("MD5")
                        md5.update(ident.toByte())
                        md5.update(password.toByteArray(Charsets.UTF_8))
                        md5.update(challenge)
                        val digest = md5.digest()
                        val respBody = ByteArray(1 + digest.size + userBytes.size)
                        respBody[0] = digest.size.toByte()
                        System.arraycopy(digest, 0, respBody, 1, digest.size)
                        System.arraycopy(userBytes, 0, respBody, 1 + digest.size, userBytes.size)
                        sendPppCtrl(PROTO_CHAP, 2, ident, respBody)
                    }
                }

                3 -> { // Success
                    authDone = true
                    onProgress("CHAP authenticated, negotiating IPCP...")
                    sendIpcpConfReq()
                }

                4 -> { // Failure
                    val msg = String(body, Charsets.UTF_8).trim()
                    onFatal(
                        "Authentication failed on MikroTik: ${msg.ifEmpty { "Wrong PPP username/password" }}\n" +
                            "Tip: In MikroTik PPP -> Secrets, set service=any (not only pptp) and verify password."
                    )
                }
            }
        }

        private fun handleIpcp(data: ByteArray) {
            if (data.size < 4) return
            val code = data[0].toInt() and 0xFF
            val ident = data[1].toInt() and 0xFF
            val length = readU16(data, 2).coerceAtMost(data.size)
            val body = data.copyOfRange(4, length)

            when (code) {
                1 -> { // Configure-Request from MikroTik
                    val rejects = ByteArrayOutputStream()
                    for ((otype, raw) in parseOptions(body)) {
                        if (otype == 3 && raw.size == 6) {
                            gatewayIp = bytesToIpv4(raw, 2)
                        } else {
                            rejects.write(raw)
                        }
                    }
                    val rejBytes = rejects.toByteArray()
                    if (rejBytes.isNotEmpty()) {
                        sendPppCtrl(PROTO_IPCP, 4, ident, rejBytes)
                    } else {
                        sendPppCtrl(PROTO_IPCP, 2, ident, body)
                        ipcpRemoteAcked = true
                        maybeNotifyUp()
                    }
                }

                2 -> { // Configure-Ack
                    ipcpLocalAcked = true
                    maybeNotifyUp()
                }

                3 -> { // Configure-Nak (MikroTik assigns our IP & DNS)
                    for ((otype, raw) in parseOptions(body)) {
                        if (otype == 3 && raw.size == 6) {
                            clientIp = bytesToIpv4(raw, 2)
                        } else if (otype == 129 && raw.size == 6) {
                            dnsIp = bytesToIpv4(raw, 2)
                        }
                    }
                    sendIpcpConfReq()
                }

                4 -> { // Configure-Reject
                    for ((otype, _) in parseOptions(body)) {
                        if (otype == 129) ipcpSendDns = false
                    }
                    sendIpcpConfReq()
                }
            }
        }

        private fun sendPppCtrl(proto: Int, code: Int, ident: Int, body: ByteArray) {
            val pkt = ByteBuffer.allocate(4 + body.size).order(ByteOrder.BIG_ENDIAN).apply {
                put(code.toByte())
                put(ident.toByte())
                putShort((4 + body.size).toShort())
                put(body)
            }.array()
            send(proto, pkt)
        }
    }

    // =========================================================================
    // Pure-Kotlin RFC 1320 MD4 + FIPS 46-3 DES + RFC 2759 MS-CHAPv2 + RFC 3079 HLAK
    // =========================================================================

    private fun md4(data: ByteArray): ByteArray {
        val bitLen = data.size.toLong() * 8L
        val padded = ByteArrayOutputStream()
        padded.write(data)
        padded.write(0x80)
        while ((padded.size() % 64) != 56) {
            padded.write(0)
        }
        val lenBytes = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(bitLen).array()
        padded.write(lenBytes)
        val msg = padded.toByteArray()

        var a = 0x67452301
        var b = 0xEFCDAB89.toInt()
        var c = 0x98BADCFE.toInt()
        var d = 0x10325476

        val x = IntArray(16)
        val s1 = intArrayOf(3, 7, 11, 19)
        val s2 = intArrayOf(3, 5, 9, 13)
        val s3 = intArrayOf(3, 9, 11, 15)
        val order3 = intArrayOf(0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15)

        fun lrot(v: Int, n: Int): Int = (v shl n) or (v ushr (32 - n))

        var offset = 0
        while (offset < msg.size) {
            val bb = ByteBuffer.wrap(msg, offset, 64).order(ByteOrder.LITTLE_ENDIAN)
            for (i in 0 until 16) x[i] = bb.int
            val aa = a
            val bbVal = b
            val cc = c
            val dd = d

            for (i in 0 until 16) {
                val f = (b and c) or (b.inv() and d)
                val t = lrot(a + f + x[i], s1[i % 4])
                a = d; d = c; c = b; b = t
            }
            for (i in 0 until 16) {
                val k = (i % 4) * 4 + (i / 4)
                val g = (b and c) or (b and d) or (c and d)
                val t = lrot(a + g + x[k] + 0x5A827999, s2[i % 4])
                a = d; d = c; c = b; b = t
            }
            for (i in 0 until 16) {
                val h = b xor c xor d
                val t = lrot(a + h + x[order3[i]] + 0x6ED9EBA1, s3[i % 4])
                a = d; d = c; c = b; b = t
            }

            a += aa
            b += bbVal
            c += cc
            d += dd
            offset += 64
        }

        return ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN)
            .putInt(a).putInt(b).putInt(c).putInt(d).array()
    }

    private fun permuteBits(value: Long, width: Int, table: IntArray): Long {
        var out = 0L
        for (pos in table) {
            out = (out shl 1) or ((value ushr (width - pos)) and 1L)
        }
        return out
    }

    private fun desEncryptBlock(key7: ByteArray, block8: ByteArray): ByteArray {
        val b = IntArray(7) { key7[it].toInt() and 0xFF }
        val k8 = byteArrayOf(
            (b[0] and 0xFE).toByte(),
            (((b[0] shl 7) or (b[1] ushr 1)) and 0xFE).toByte(),
            (((b[1] shl 6) or (b[2] ushr 2)) and 0xFE).toByte(),
            (((b[2] shl 5) or (b[3] ushr 3)) and 0xFE).toByte(),
            (((b[3] shl 4) or (b[4] ushr 4)) and 0xFE).toByte(),
            (((b[4] shl 3) or (b[5] ushr 5)) and 0xFE).toByte(),
            (((b[5] shl 2) or (b[6] ushr 6)) and 0xFE).toByte(),
            ((b[6] shl 1) and 0xFE).toByte()
        )
        val key64 = ByteBuffer.wrap(k8).order(ByteOrder.BIG_ENDIAN).long
        val k56 = permuteBits(key64, 64, DES_PC1)
        var c = (k56 ushr 28) and 0x0FFFFFFFL
        var d = k56 and 0x0FFFFFFFL
        val subkeys = LongArray(16)
        for (r in 0 until 16) {
            val sh = DES_SHIFTS[r]
            c = ((c shl sh) or (c ushr (28 - sh))) and 0x0FFFFFFFL
            d = ((d shl sh) or (d ushr (28 - sh))) and 0x0FFFFFFFL
            subkeys[r] = permuteBits((c shl 28) or d, 56, DES_PC2)
        }

        val blk64 = ByteBuffer.wrap(block8).order(ByteOrder.BIG_ENDIAN).long
        val data = permuteBits(blk64, 64, DES_IP)
        var l = (data ushr 32) and 0xFFFFFFFFL
        var r = data and 0xFFFFFFFFL
        for (round in 0 until 16) {
            val er = permuteBits(r, 32, DES_E) xor subkeys[round]
            var sOut = 0L
            for (i in 0 until 8) {
                val chunk = ((er ushr (42 - i * 6)) and 0x3FL).toInt()
                val row = ((chunk and 0x20) ushr 4) or (chunk and 1)
                val col = (chunk ushr 1) and 0x0F
                sOut = (sOut shl 4) or DES_SBOX[i][row * 16 + col].toLong()
            }
            val fVal = permuteBits(sOut, 32, DES_P)
            val nextR = l xor fVal
            l = r
            r = nextR
        }
        val pre = (r shl 32) or l
        val res = permuteBits(pre, 64, DES_FP)
        return ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).putLong(res).array()
    }

    private fun mschapv2GenerateResponse(
        authChallenge: ByteArray,
        peerChallenge: ByteArray,
        username: String,
        password: String
    ): Pair<ByteArray, ByteArray> {
        val sha1 = MessageDigest.getInstance("SHA-1")
        sha1.update(peerChallenge)
        sha1.update(authChallenge)
        sha1.update(username.toByteArray(Charsets.UTF_8))
        val chHash = sha1.digest().copyOfRange(0, 8)

        val ntHash = md4(password.toByteArray(Charsets.UTF_16LE))
        val zHash = ByteArray(21)
        System.arraycopy(ntHash, 0, zHash, 0, 16)

        val ntResponse = concatBytes(
            desEncryptBlock(zHash.copyOfRange(0, 7), chHash),
            desEncryptBlock(zHash.copyOfRange(7, 14), chHash),
            desEncryptBlock(zHash.copyOfRange(14, 21), chHash)
        )

        val ntHashHash = md4(ntHash)
        val masterKey = sha1Digest(
            ntHashHash,
            ntResponse,
            "This is the MPPE Master Key".toByteArray(Charsets.US_ASCII)
        ).copyOfRange(0, 16)

        val shsPad1 = ByteArray(40) { 0x00 }
        val shsPad2 = ByteArray(40) { 0xF2.toByte() }
        val magicSend = "On the client side, this is the send key; on the server side, it is the receive key."
            .toByteArray(Charsets.US_ASCII)
        val magicRecv = "On the client side, this is the receive key; on the server side, it is the send key."
            .toByteArray(Charsets.US_ASCII)
        val sendKey = sha1Digest(masterKey, shsPad1, magicSend, shsPad2).copyOfRange(0, 16)
        val recvKey = sha1Digest(masterKey, shsPad1, magicRecv, shsPad2).copyOfRange(0, 16)
        val hlak = concatBytes(sendKey, recvKey)
        return Pair(ntResponse, hlak)
    }

    private fun sha1Digest(vararg parts: ByteArray): ByteArray {
        val md = MessageDigest.getInstance("SHA-1")
        for (p in parts) md.update(p)
        return md.digest()
    }

    private fun sha256(data: ByteArray): ByteArray {
        return MessageDigest.getInstance("SHA-256").digest(data)
    }

    private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }

    // =========================================================================
    // Byte & IP Helpers + Lifecycle Cleanup
    // =========================================================================

    private fun readU16(bytes: ByteArray, offset: Int): Int {
        return ((bytes[offset].toInt() and 0xFF) shl 8) or (bytes[offset + 1].toInt() and 0xFF)
    }

    private fun u16Bytes(v: Int): ByteArray = byteArrayOf(
        ((v ushr 8) and 0xFF).toByte(),
        (v and 0xFF).toByte()
    )

    private fun u32Bytes(v: Int): ByteArray = byteArrayOf(
        ((v ushr 24) and 0xFF).toByte(),
        ((v ushr 16) and 0xFF).toByte(),
        ((v ushr 8) and 0xFF).toByte(),
        (v and 0xFF).toByte()
    )

    private fun concatBytes(vararg parts: ByteArray): ByteArray {
        var total = 0
        for (p in parts) total += p.size
        val out = ByteArray(total)
        var pos = 0
        for (p in parts) {
            System.arraycopy(p, 0, out, pos, p.size)
            pos += p.size
        }
        return out
    }

    private fun ipv4ToBytes(ip: String): ByteArray {
        val parts = ip.split(".")
        if (parts.size != 4) return ByteArray(4)
        return ByteArray(4) { (parts[it].toIntOrNull() ?: 0).toByte() }
    }

    private fun bytesToIpv4(bytes: ByteArray, offset: Int): String {
        return "${bytes[offset].toInt() and 0xFF}." +
            "${bytes[offset + 1].toInt() and 0xFF}." +
            "${bytes[offset + 2].toInt() and 0xFF}." +
            "${bytes[offset + 3].toInt() and 0xFF}"
    }

    private fun parseCidr(raw: String): Pair<String, Int>? {
        val clean = raw.trim()
        val parts = clean.split("/")
        val ip = parts[0].trim()
        val prefix = if (parts.size > 1) parts[1].trim().toIntOrNull() else 32
        if (ip.isEmpty() || prefix == null || prefix < 0 || prefix > 32) return null
        val octets = ip.split(".")
        if (octets.size != 4 || octets.any { (it.toIntOrNull() ?: -1) !in 0..255 }) return null
        return Pair(ip, prefix)
    }

    private fun stopTunnelSilently() {
        isRunning.set(false)
        closeResources()
        try {
            tunReaderThread?.interrupt()
        } catch (_: Exception) {}
        tunReaderThread = null
        try {
            workerThread?.interrupt()
        } catch (_: Exception) {}
        workerThread = null
    }

    private fun stopTunnel(reason: String) {
        stopTunnelSilently()
        emitStatus("DISCONNECTED", reason)
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun closeResources() {
        try {
            tunOutStream?.close()
        } catch (_: Exception) {}
        tunOutStream = null
        try {
            activeTcpSocket?.close()
        } catch (_: Exception) {}
        activeTcpSocket = null
        try {
            activeUdpSocket?.close()
        } catch (_: Exception) {}
        activeUdpSocket = null
        try {
            vpnInterface?.close()
        } catch (_: Exception) {}
        vpnInterface = null
    }

    private fun emitStatus(
        status: String,
        message: String,
        assignedIp: String? = null,
        gatewayIp: String? = null,
        routes: List<String> = emptyList(),
        error: String? = null
    ) {
        val map = mapOf(
            "status" to status,
            "message" to message,
            "assignedIp" to assignedIp,
            "gatewayIp" to gatewayIp,
            "routes" to routes,
            "error" to error,
            "txPackets" to txPackets.get(),
            "rxPackets" to rxPackets.get()
        )
        lastStatusMap = map
        statusListener?.invoke(map)
    }

    private fun startForegroundWithNotification(contentText: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Universal VPN Service",
                NotificationManager.IMPORTANCE_LOW
            )
            val nm = getSystemService(NotificationManager::class.java)
            nm?.createNotificationChannel(channel)
        }

        val launchIntent = Intent(this, MainActivity::class.java)
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val pendingIntent = PendingIntent.getActivity(this, 0, launchIntent, pendingFlags)

        val notification: Notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Universal WebUI for Network Engineer")
            .setContentText(contentText)
            .setSmallIcon(android.R.drawable.ic_lock_lock)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onRevoke() {
        stopTunnel("VPN permission revoked by system")
        super.onRevoke()
    }

    override fun onDestroy() {
        stopTunnel("VPN Service stopped")
        super.onDestroy()
    }
}

// =========================================================================
// FIPS 46-3 Standard DES Permutation & S-Box Tables
// =========================================================================

private val DES_IP = intArrayOf(
    58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7
)

private val DES_FP = intArrayOf(
    40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
    38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
    36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
    34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25
)

private val DES_E = intArrayOf(
    32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9,
    8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
    16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25,
    24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1
)

private val DES_P = intArrayOf(
    16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
    2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25
)

private val DES_PC1 = intArrayOf(
    57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18,
    10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
    14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4
)

private val DES_PC2 = intArrayOf(
    14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10,
    23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
    41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
    44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32
)

private val DES_SHIFTS = intArrayOf(1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1)

private val DES_SBOX = arrayOf(
    intArrayOf(
        14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
        0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
        4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
        15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13
    ),
    intArrayOf(
        15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
        3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
        0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
        13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9
    ),
    intArrayOf(
        10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
        13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
        13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
        1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12
    ),
    intArrayOf(
        7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
        13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
        10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
        3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14
    ),
    intArrayOf(
        2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
        14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
        4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
        11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3
    ),
    intArrayOf(
        12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
        10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
        9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
        4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13
    ),
    intArrayOf(
        4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
        13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
        1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
        6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12
    ),
    intArrayOf(
        13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
        1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
        7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
        2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11
    )
)
