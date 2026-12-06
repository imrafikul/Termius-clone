package com.pptpsolution.app

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Pure-Kotlin Driverless Android USB-OTG Serial Console Engine.
 *
 * Talks directly to USB-to-Serial UART hardware via Android UsbManager (zero external drivers,
 * zero root, zero hardcoded PID limits). Supports ALL console cables:
 *   - FTDI (FT232R, FT232H, FT232RNL, FT2232, FT4232, FT231X) with 2-byte status header stripping
 *   - WCH CH340 / CH340C / CH340G / CH340K / CH341 / CH9102 / CH343 / CH342
 *   - Silicon Labs CP2102 / CP2102N / CP2104 / CP2105 / CP2108
 *   - Prolific PL2303 (Legacy HXA/TA + Modern HXN/GL/GS/GC)
 *   - Universal USB CDC-ACM (Cisco, Huawei, Juniper, Arista, MikroTik, Type-C to RJ45)
 *   - Generic Bulk USB-Serial bridges
 */
class UsbConsoleBridge(private val context: Context) {
    companion object {
        private const val ACTION_USB_PERMISSION = "com.pptpsolution.app.USB_CONSOLE_PERMISSION"
        private const val CONTROL_TIMEOUT_MS = 1500
        private const val WRITE_TIMEOUT_MS = 1500
        private const val READ_TIMEOUT_MS = 250

        private const val VID_FTDI = 0x0403
        private const val VID_WCH = 0x1A86
        private const val VID_CP210X = 0x10C4
        private const val VID_PROLIFIC = 0x067B
        private const val VID_CISCO = 0x05A6
        private const val VID_HUAWEI = 0x12D1
        private const val VID_CYPRESS = 0x04B4
        private const val VID_MICROCHIP = 0x04D8
    }

    private enum class ChipFamily(val label: String) {
        FTDI("FTDI"),
        CH34X("WCH CH340/CH341"),
        CP210X("Silicon Labs CP210x"),
        PL2303("Prolific PL2303"),
        CDC_ACM("USB CDC-ACM"),
        GENERIC_BULK("Universal USB-UART")
    }

    private val usbManager = context.getSystemService(Context.USB_SERVICE) as UsbManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val reading = AtomicBoolean(false)
    private val writeLock = Any()

    @Volatile private var eventSink: EventChannel.EventSink? = null
    @Volatile private var activeDevice: UsbDevice? = null
    @Volatile private var activeConnection: UsbDeviceConnection? = null
    @Volatile private var activeControlInterface: UsbInterface? = null
    @Volatile private var activeDataInterface: UsbInterface? = null
    @Volatile private var bulkInEndpoint: UsbEndpoint? = null
    @Volatile private var bulkOutEndpoint: UsbEndpoint? = null
    @Volatile private var activeChip: ChipFamily = ChipFamily.CDC_ACM
    @Volatile private var activeBaud: Int = 9600
    @Volatile private var activeDataBits: Int = 8
    @Volatile private var activeStopBits: Int = 1
    @Volatile private var activeParity: Int = 0 // 0=None, 1=Odd, 2=Even
    @Volatile private var readThread: Thread? = null

    private var pendingPermDeviceId: Int? = null
    private var pendingPermCallback: ((Boolean) -> Unit)? = null
    private var receiverRegistered = false

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            val action = intent?.action ?: return
            val device: UsbDevice? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
            }

            if (action == ACTION_USB_PERMISSION) {
                val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                val cb = pendingPermCallback
                val expectedId = pendingPermDeviceId
                if (cb != null && (expectedId == null || device == null || device.deviceId == expectedId)) {
                    pendingPermCallback = null
                    pendingPermDeviceId = null
                    cb(granted)
                }
            } else if (action == UsbManager.ACTION_USB_DEVICE_DETACHED) {
                val current = activeDevice
                if (device != null && current != null && device.deviceId == current.deviceId) {
                    disconnectInternal("USB Console Cable unplugged.")
                }
            }
        }
    }

    init {
        registerReceivers()
    }

    private fun registerReceivers() {
        if (receiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(ACTION_USB_PERMISSION)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(usbReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(usbReceiver, filter)
        }
        receiverRegistered = true
    }

    fun setEventSink(sink: EventChannel.EventSink?) {
        eventSink = sink
    }

    fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "listDevices" -> {
                try {
                    result.success(listUsbDevices())
                } catch (e: Exception) {
                    result.error("LIST_FAILED", e.message ?: "Could not scan USB-OTG devices", null)
                }
            }

            "connect" -> {
                val deviceId = (call.argument<Number>("deviceId"))?.toInt()
                val baudRate = (call.argument<Number>("baudRate"))?.toInt() ?: 9600
                val dataBits = (call.argument<Number>("dataBits"))?.toInt() ?: 8
                val stopBits = (call.argument<Number>("stopBits"))?.toInt() ?: 1
                val parity = (call.argument<Number>("parity"))?.toInt() ?: 0

                val device = findDeviceById(deviceId)
                if (device == null) {
                    result.error("NO_DEVICE", "USB Console Cable not found. Replug OTG cable and retry.", null)
                    return
                }

                if (usbManager.hasPermission(device)) {
                    completeConnect(device, baudRate, dataBits, stopBits, parity, result)
                } else {
                    requestUsbPermission(device) { granted ->
                        if (!granted) {
                            result.error("PERMISSION_DENIED", "USB permission was denied. Tap OK on the Android USB dialog.", null)
                        } else {
                            completeConnect(device, baudRate, dataBits, stopBits, parity, result)
                        }
                    }
                }
            }

            "write" -> {
                val data = call.argument<ByteArray>("bytes")
                if (data == null || data.isEmpty()) {
                    result.success(true)
                    return
                }
                val ok = writeBytes(data)
                result.success(ok)
            }

            "setParameters" -> {
                val baudRate = (call.argument<Number>("baudRate"))?.toInt() ?: activeBaud
                val dataBits = (call.argument<Number>("dataBits"))?.toInt() ?: activeDataBits
                val stopBits = (call.argument<Number>("stopBits"))?.toInt() ?: activeStopBits
                val parity = (call.argument<Number>("parity"))?.toInt() ?: activeParity
                val ok = reconfigureLine(baudRate, dataBits, stopBits, parity)
                result.success(ok)
            }

            "sendBreak" -> {
                val durationMs = (call.argument<Number>("durationMs"))?.toInt() ?: 250
                Thread {
                    val ok = sendBreakSignal(durationMs.coerceIn(50, 1500))
                    mainHandler.post { result.success(ok) }
                }.start()
            }

            "disconnect" -> {
                disconnectInternal(null)
                result.success(true)
            }

            else -> result.notImplemented()
        }
    }

    private fun findDeviceById(deviceId: Int?): UsbDevice? {
        val list = usbManager.deviceList.values
        if (deviceId != null) {
            return list.firstOrNull { it.deviceId == deviceId }
        }
        return list.firstOrNull { hasBulkPair(it) }
    }

    private fun hasBulkPair(device: UsbDevice): Boolean {
        for (i in 0 until device.interfaceCount) {
            val iface = device.getInterface(i)
            var hasIn = false
            var hasOut = false
            for (e in 0 until iface.endpointCount) {
                val ep = iface.getEndpoint(e)
                if (ep.type == UsbConstants.USB_ENDPOINT_XFER_BULK) {
                    if (ep.direction == UsbConstants.USB_DIR_IN) hasIn = true
                    if (ep.direction == UsbConstants.USB_DIR_OUT) hasOut = true
                }
            }
            if (hasIn && hasOut) return true
        }
        return false
    }

    private fun hasCdcCommInterface(device: UsbDevice): Boolean {
        for (i in 0 until device.interfaceCount) {
            if (device.getInterface(i).interfaceClass == UsbConstants.USB_CLASS_COMM) {
                return true
            }
        }
        return false
    }

    private fun detectChipFamily(device: UsbDevice): Pair<ChipFamily, String> {
        val vid = device.vendorId
        val pid = device.productId
        return when (vid) {
            VID_FTDI -> ChipFamily.FTDI to "FTDI USB-Serial"
            VID_WCH -> {
                // CH9102 / CH343 / CH342 / CH344 expose standard CDC-ACM interfaces
                if (hasCdcCommInterface(device)) {
                    ChipFamily.CDC_ACM to "WCH CH9102/CH343 (CDC)"
                } else {
                    ChipFamily.CH34X to "WCH CH340/CH341"
                }
            }
            VID_CP210X -> ChipFamily.CP210X to "Silicon Labs CP210x"
            VID_PROLIFIC -> {
                val gen = if (pid in listOf(0x23A3, 0x23B3, 0x23C3, 0x23D3, 0x23E3, 0x23F3)) {
                    "Prolific PL2303HXN/GL"
                } else {
                    "Prolific PL2303"
                }
                ChipFamily.PL2303 to gen
            }
            VID_CISCO -> ChipFamily.CDC_ACM to "Cisco USB Console"
            VID_HUAWEI -> ChipFamily.CDC_ACM to "Huawei USB Console"
            VID_CYPRESS -> (if (hasCdcCommInterface(device)) ChipFamily.CDC_ACM else ChipFamily.GENERIC_BULK) to "Cypress USB-UART"
            VID_MICROCHIP -> (if (hasCdcCommInterface(device)) ChipFamily.CDC_ACM else ChipFamily.GENERIC_BULK) to "Microchip USB-UART"
            else -> {
                if (hasCdcCommInterface(device)) {
                    ChipFamily.CDC_ACM to "USB CDC-ACM Console"
                } else {
                    ChipFamily.GENERIC_BULK to "Universal USB-Serial"
                }
            }
        }
    }

    private fun listUsbDevices(): List<Map<String, Any?>> {
        val result = mutableListOf<Map<String, Any?>>()
        for (device in usbManager.deviceList.values) {
            // Skip pure hubs, audio, HID keyboards/mice, mass storage unless known serial VID
            val isKnownSerialVid = device.vendorId in setOf(
                VID_FTDI, VID_WCH, VID_CP210X, VID_PROLIFIC,
                VID_CISCO, VID_HUAWEI, VID_CYPRESS, VID_MICROCHIP
            )
            val isCdc = hasCdcCommInterface(device)
            if (!isKnownSerialVid && !isCdc) {
                // Only include non-storage, non-HID, non-hub bulk devices
                val cls = device.deviceClass
                if (cls == UsbConstants.USB_CLASS_HUB ||
                    cls == UsbConstants.USB_CLASS_HID ||
                    cls == UsbConstants.USB_CLASS_AUDIO ||
                    cls == UsbConstants.USB_CLASS_VIDEO ||
                    cls == UsbConstants.USB_CLASS_MASS_STORAGE
                ) {
                    continue
                }
                var isStorageOrHidIface = false
                for (i in 0 until device.interfaceCount) {
                    val ic = device.getInterface(i).interfaceClass
                    if (ic == UsbConstants.USB_CLASS_MASS_STORAGE || ic == UsbConstants.USB_CLASS_HID) {
                        isStorageOrHidIface = true
                    }
                }
                if (isStorageOrHidIface || !hasBulkPair(device)) continue
            }

            val (_, chipLabel) = detectChipFamily(device)
            val prodName = runCatching { device.productName }.getOrNull()?.trim().orEmpty()
            val mfgName = runCatching { device.manufacturerName }.getOrNull()?.trim().orEmpty()
            val displayName = when {
                prodName.isNotEmpty() -> prodName
                mfgName.isNotEmpty() -> "$mfgName ($chipLabel)"
                else -> chipLabel
            }

            result.add(
                mapOf(
                    "deviceId" to device.deviceId,
                    "deviceName" to device.deviceName,
                    "vid" to device.vendorId,
                    "pid" to device.productId,
                    "vidHex" to String.format("0x%04X", device.vendorId),
                    "pidHex" to String.format("0x%04X", device.productId),
                    "productName" to displayName,
                    "manufacturerName" to mfgName,
                    "chipFamily" to chipLabel,
                    "hasPermission" to usbManager.hasPermission(device)
                )
            )
        }
        return result
    }

    private fun requestUsbPermission(device: UsbDevice, callback: (Boolean) -> Unit) {
        pendingPermDeviceId = device.deviceId
        pendingPermCallback = callback
        val permIntent = Intent(ACTION_USB_PERMISSION).apply {
            setPackage(context.packageName)
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pendingIntent = PendingIntent.getBroadcast(context, device.deviceId, permIntent, flags)
        usbManager.requestPermission(device, pendingIntent)
    }

    private fun completeConnect(
        device: UsbDevice,
        baudRate: Int,
        dataBits: Int,
        stopBits: Int,
        parity: Int,
        result: MethodChannel.Result
    ) {
        disconnectInternal(null)

        val (chip, chipLabel) = detectChipFamily(device)
        val conn = usbManager.openDevice(device)
        if (conn == null) {
            result.error("OPEN_FAILED", "Could not open USB device handle. Replug OTG cable and retry.", null)
            return
        }

        // Locate Control interface (for CDC) and Data interface (with Bulk IN & Bulk OUT)
        var ctrlIface: UsbInterface? = null
        var dataIface: UsbInterface? = null
        var epIn: UsbEndpoint? = null
        var epOut: UsbEndpoint? = null

        for (i in 0 until device.interfaceCount) {
            val iface = device.getInterface(i)
            if (ctrlIface == null && iface.interfaceClass == UsbConstants.USB_CLASS_COMM) {
                ctrlIface = iface
            }
            var foundIn: UsbEndpoint? = null
            var foundOut: UsbEndpoint? = null
            for (e in 0 until iface.endpointCount) {
                val ep = iface.getEndpoint(e)
                if (ep.type == UsbConstants.USB_ENDPOINT_XFER_BULK) {
                    if (ep.direction == UsbConstants.USB_DIR_IN && foundIn == null) foundIn = ep
                    if (ep.direction == UsbConstants.USB_DIR_OUT && foundOut == null) foundOut = ep
                }
            }
            if (foundIn != null && foundOut != null && dataIface == null) {
                dataIface = iface
                epIn = foundIn
                epOut = foundOut
            }
        }

        if (dataIface == null || epIn == null || epOut == null) {
            conn.close()
            result.error("NO_ENDPOINTS", "Selected USB device has no Bulk IN/OUT serial UART endpoints.", null)
            return
        }

        if (ctrlIface != null && ctrlIface.id != dataIface.id) {
            conn.claimInterface(ctrlIface, true)
        }
        if (!conn.claimInterface(dataIface, true)) {
            ctrlIface?.let { conn.releaseInterface(it) }
            conn.close()
            result.error("CLAIM_FAILED", "Could not claim USB interface. Close any other serial app and retry.", null)
            return
        }

        activeDevice = device
        activeConnection = conn
        activeControlInterface = ctrlIface ?: dataIface
        activeDataInterface = dataIface
        bulkInEndpoint = epIn
        bulkOutEndpoint = epOut
        activeChip = chip
        activeBaud = baudRate
        activeDataBits = dataBits
        activeStopBits = stopBits
        activeParity = parity

        // Initialize chip hardware and set UART parameters (baud, 8-N-1, DTR+RTS)
        val initOk = initAndConfigureChip(conn, device, chip, baudRate, dataBits, stopBits, parity)
        if (!initOk) {
            disconnectInternal(null)
            result.error("INIT_FAILED", "Failed to initialize $chipLabel UART @ $baudRate bps.", null)
            return
        }

        startReadLoop(conn, epIn, chip)

        val prodName = runCatching { device.productName }.getOrNull()?.trim().orEmpty()
        val displayName = if (prodName.isNotEmpty()) "$prodName ($chipLabel)" else chipLabel

        result.success(
            mapOf(
                "ok" to true,
                "deviceName" to displayName,
                "chipFamily" to chipLabel,
                "baudRate" to baudRate,
                "vidHex" to String.format("0x%04X", device.vendorId),
                "pidHex" to String.format("0x%04X", device.productId)
            )
        )
    }

    private fun initAndConfigureChip(
        conn: UsbDeviceConnection,
        device: UsbDevice,
        chip: ChipFamily,
        baudRate: Int,
        dataBits: Int,
        stopBits: Int,
        parity: Int
    ): Boolean {
        return when (chip) {
            ChipFamily.FTDI -> initFtdi(conn, device, baudRate, dataBits, stopBits, parity)
            ChipFamily.CH34X -> initCh34x(conn, baudRate, dataBits, stopBits, parity)
            ChipFamily.CP210X -> initCp210x(conn, baudRate, dataBits, stopBits, parity)
            ChipFamily.PL2303 -> initPl2303(conn, device, baudRate, dataBits, stopBits, parity)
            ChipFamily.CDC_ACM, ChipFamily.GENERIC_BULK -> initCdcAcm(conn, baudRate, dataBits, stopBits, parity)
        }
    }

    private fun reconfigureLine(baudRate: Int, dataBits: Int, stopBits: Int, parity: Int): Boolean {
        val conn = activeConnection ?: return false
        val dev = activeDevice ?: return false
        activeBaud = baudRate
        activeDataBits = dataBits
        activeStopBits = stopBits
        activeParity = parity
        return initAndConfigureChip(conn, dev, activeChip, baudRate, dataBits, stopBits, parity)
    }

    // =========================================================================
    // 1. FTDI (FT232R, FT232H, FT232RNL, FT2232, FT4232, FT231X)
    // =========================================================================
    private fun ftdiChannel(): Int = (activeDataInterface?.id ?: 0) + 1

    private fun ftdiLineConfig(dataBits: Int, stopBits: Int, parity: Int): Int {
        val bits = dataBits.coerceIn(7, 8)
        val par = when (parity) {
            1 -> 0x0100 // Odd
            2 -> 0x0200 // Even
            else -> 0x0000 // None
        }
        val stop = if (stopBits == 2) 0x1000 else 0x0000
        return bits or par or stop
    }

    private fun initFtdi(
        conn: UsbDeviceConnection,
        device: UsbDevice,
        baudRate: Int,
        dataBits: Int,
        stopBits: Int,
        parity: Int
    ): Boolean {
        val ch = ftdiChannel()
        val multiPort = device.interfaceCount > 1

        // Reset + Purge RX/TX
        conn.controlTransfer(0x40, 0x00, 0x0000, ch, null, 0, CONTROL_TIMEOUT_MS)
        conn.controlTransfer(0x40, 0x00, 0x0001, ch, null, 0, CONTROL_TIMEOUT_MS)
        conn.controlTransfer(0x40, 0x00, 0x0002, ch, null, 0, CONTROL_TIMEOUT_MS)

        // Flow control = NONE
        conn.controlTransfer(0x40, 0x02, 0x0000, ch, null, 0, CONTROL_TIMEOUT_MS)

        // Exact FTDI 3MHz fractional divisor calculation
        val fracCode = intArrayOf(0, 3, 2, 4, 1, 5, 6, 7)
        val divisor8 = (24_000_000L + baudRate / 2L) / baudRate.coerceAtLeast(300)
        val intDiv = (divisor8 shr 3).toInt()
        val fracIdx = (divisor8 and 7L).toInt()
        val encoded = intDiv or (fracCode[fracIdx] shl 14)
        val value = encoded and 0xFFFF
        val highBits = (encoded ushr 16) and 0xFF
        val index = if (multiPort) ((highBits shl 8) or ch) else highBits

        val baudRes = conn.controlTransfer(0x40, 0x03, value, index, null, 0, CONTROL_TIMEOUT_MS)
        if (baudRes < 0) return false

        // Set line properties (8N1 = 0x0008)
        val lineCfg = ftdiLineConfig(dataBits, stopBits, parity)
        conn.controlTransfer(0x40, 0x04, lineCfg, ch, null, 0, CONTROL_TIMEOUT_MS)

        // Assert DTR + RTS (0x0303)
        conn.controlTransfer(0x40, 0x01, 0x0303, ch, null, 0, CONTROL_TIMEOUT_MS)
        return true
    }

    // =========================================================================
    // 2. WCH CH340 / CH340C / CH340G / CH340K / CH341
    // =========================================================================
    private fun ch34xLcrValue(dataBits: Int, stopBits: Int, parity: Int): Int {
        var lcr = 0xC0 // Enable RX + TX
        lcr = lcr or if (dataBits == 7) 0x02 else 0x03
        if (stopBits == 2) lcr = lcr or 0x04
        when (parity) {
            1 -> lcr = lcr or 0x08 // Odd
            2 -> lcr = lcr or 0x18 // Even
        }
        return lcr
    }

    private fun initCh34x(
        conn: UsbDeviceConnection,
        baudRate: Int,
        dataBits: Int,
        stopBits: Int,
        parity: Int
    ): Boolean {
        // Vendor initialization sequence (matches Linux kernel ch341.c)
        val buf = ByteArray(2)
        conn.controlTransfer(0xC0, 0x5F, 0x0000, 0x0000, buf, buf.size, CONTROL_TIMEOUT_MS)
        conn.controlTransfer(0x40, 0xA1, 0x0000, 0x0000, null, 0, CONTROL_TIMEOUT_MS)
        conn.controlTransfer(0x40, 0xA1, 0xC29C, 0xB2B9, null, 0, CONTROL_TIMEOUT_MS)

        // LCR register (0x2518)
        val lcr = ch34xLcrValue(dataBits, stopBits, parity)
        conn.controlTransfer(0x40, 0x9A, 0x2518, lcr, null, 0, CONTROL_TIMEOUT_MS)

        // Exact CH34x baud rate calculation (works for 300 .. 2,000,000 bps)
        var factor = 1532620800L / baudRate.coerceAtLeast(300)
        var divisor = 3
        while (factor > 0xFFF0L && divisor > 0) {
            factor = factor shr 3
            divisor--
        }
        factor = 0x10000L - factor
        val a = ((factor and 0xFF00L) or divisor.toLong() or 0x80L).toInt()
        val b = (factor and 0x00FFL).toInt()

        val r1 = conn.controlTransfer(0x40, 0x9A, 0x1312, a, null, 0, CONTROL_TIMEOUT_MS)
        val r2 = conn.controlTransfer(0x40, 0x9A, 0x0F2C, b, null, 0, CONTROL_TIMEOUT_MS)
        if (r1 < 0 && r2 < 0) return false

        // Disable hardware flow control
        conn.controlTransfer(0x40, 0x9A, 0x2727, 0x0000, null, 0, CONTROL_TIMEOUT_MS)

        // Assert DTR + RTS (active low: ~(0x20 | 0x40) & 0xFF = 0x9F)
        conn.controlTransfer(0x40, 0xA4, 0x009F, 0x0000, null, 0, CONTROL_TIMEOUT_MS)
        return true
    }

    // =========================================================================
    // 3. Silicon Labs CP2102 / CP2102N / CP2104 / CP2105 / CP2108
    // =========================================================================
    private fun initCp210x(
        conn: UsbDeviceConnection,
        baudRate: Int,
        dataBits: Int,
        stopBits: Int,
        parity: Int
    ): Boolean {
        val ifaceIdx = activeDataInterface?.id ?: 0
        // IFC_ENABLE = 1
        val en = conn.controlTransfer(0x41, 0x00, 0x0001, ifaceIdx, null, 0, CONTROL_TIMEOUT_MS)
        if (en < 0) return false

        // SET_BAUDRATE (0x1E) with 4-byte LE uint32
        val baudBytes = byteArrayOf(
            (baudRate and 0xFF).toByte(),
            ((baudRate ushr 8) and 0xFF).toByte(),
            ((baudRate ushr 16) and 0xFF).toByte(),
            ((baudRate ushr 24) and 0xFF).toByte()
        )
        conn.controlTransfer(0x41, 0x1E, 0x0000, ifaceIdx, baudBytes, baudBytes.size, CONTROL_TIMEOUT_MS)

        // SET_LINE_CTL (0x03): bits 8..11 = dataBits, bits 4..7 = parity (0=N,1=O,2=E), bits 0..3 = stop (0=1,2=2)
        val stopCode = if (stopBits == 2) 0x02 else 0x00
        val lineCtl = ((dataBits.coerceIn(7, 8) shl 8) or ((parity and 0x0F) shl 4) or stopCode)
        conn.controlTransfer(0x41, 0x03, lineCtl, ifaceIdx, null, 0, CONTROL_TIMEOUT_MS)

        // SET_MHS (0x07): DTR=1, RTS=1 with write masks (0x0303)
        conn.controlTransfer(0x41, 0x07, 0x0303, ifaceIdx, null, 0, CONTROL_TIMEOUT_MS)
        return true
    }

    // =========================================================================
    // 4. Prolific PL2303 (Legacy HXA/TA + Modern HXN/GL/GS/GC)
    // =========================================================================
    private fun initPl2303(
        conn: UsbDeviceConnection,
        device: UsbDevice,
        baudRate: Int,
        dataBits: Int,
        stopBits: Int,
        parity: Int
    ): Boolean {
        val pid = device.productId
        val isHxn = pid in setOf(0x23A3, 0x23B3, 0x23C3, 0x23D3, 0x23E3, 0x23F3)
        val tmp = ByteArray(1)

        if (isHxn) {
            // Reset RX/TX buffers on modern PL2303HXN/GL/GS/GC
            conn.controlTransfer(0x40, 0x80, 0x0007, 0x0003, null, 0, CONTROL_TIMEOUT_MS)
            // Flow control none
            conn.controlTransfer(0x40, 0x80, 0x000A, 0x0000, null, 0, CONTROL_TIMEOUT_MS)
        } else {
            // Standard legacy PL2303 HXA/TA vendor init sequence (safe even on clones)
            conn.controlTransfer(0xC0, 0x01, 0x8484, 0x0000, tmp, 1, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0x40, 0x01, 0x0404, 0x0000, null, 0, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0xC0, 0x01, 0x8484, 0x0000, tmp, 1, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0xC0, 0x01, 0x8383, 0x0000, tmp, 1, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0xC0, 0x01, 0x8484, 0x0000, tmp, 1, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0x40, 0x01, 0x0404, 0x0001, null, 0, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0xC0, 0x01, 0x8484, 0x0000, tmp, 1, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0xC0, 0x01, 0x8383, 0x0000, tmp, 1, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0x40, 0x01, 0x0000, 0x0001, null, 0, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0x40, 0x01, 0x0001, 0x0000, null, 0, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0x40, 0x01, 0x0002, 0x0044, null, 0, CONTROL_TIMEOUT_MS)
            // Purge upstream/downstream buffers
            conn.controlTransfer(0x40, 0x01, 0x0008, 0x0000, null, 0, CONTROL_TIMEOUT_MS)
            conn.controlTransfer(0x40, 0x01, 0x0009, 0x0000, null, 0, CONTROL_TIMEOUT_MS)
        }

        // Standard CDC SET_LINE_CODING + SET_CONTROL_LINE_STATE
        return initCdcAcm(conn, baudRate, dataBits, stopBits, parity)
    }

    // =========================================================================
    // 5. Universal USB CDC-ACM (Cisco, Huawei, CH9102/CH343 CDC, Generic)
    // =========================================================================
    private fun initCdcAcm(
        conn: UsbDeviceConnection,
        baudRate: Int,
        dataBits: Int,
        stopBits: Int,
        parity: Int
    ): Boolean {
        val ctrlIdx = activeControlInterface?.id ?: 0
        val stopCode: Byte = if (stopBits == 2) 2 else 0
        val parityCode: Byte = when (parity) {
            1 -> 1 // Odd
            2 -> 2 // Even
            else -> 0 // None
        }
        val lineCoding = byteArrayOf(
            (baudRate and 0xFF).toByte(),
            ((baudRate ushr 8) and 0xFF).toByte(),
            ((baudRate ushr 16) and 0xFF).toByte(),
            ((baudRate ushr 24) and 0xFF).toByte(),
            stopCode,
            parityCode,
            dataBits.coerceIn(7, 8).toByte()
        )
        // SET_LINE_CODING (0x20)
        conn.controlTransfer(0x21, 0x20, 0x0000, ctrlIdx, lineCoding, lineCoding.size, CONTROL_TIMEOUT_MS)
        // SET_CONTROL_LINE_STATE (0x22): DTR (bit 0) + RTS (bit 1) = 0x0003
        conn.controlTransfer(0x21, 0x22, 0x0003, ctrlIdx, null, 0, CONTROL_TIMEOUT_MS)
        return true
    }

    // =========================================================================
    // Send RS-232 BREAK Signal (Cisco ROMMON / Router Password Recovery)
    // =========================================================================
    private fun sendBreakSignal(durationMs: Int): Boolean {
        val conn = activeConnection ?: return false
        return try {
            when (activeChip) {
                ChipFamily.FTDI -> {
                    val ch = ftdiChannel()
                    val cfg = ftdiLineConfig(activeDataBits, activeStopBits, activeParity)
                    conn.controlTransfer(0x40, 0x04, cfg or 0x4000, ch, null, 0, CONTROL_TIMEOUT_MS)
                    Thread.sleep(durationMs.toLong())
                    conn.controlTransfer(0x40, 0x04, cfg, ch, null, 0, CONTROL_TIMEOUT_MS)
                }
                ChipFamily.CP210X -> {
                    val idx = activeDataInterface?.id ?: 0
                    conn.controlTransfer(0x41, 0x05, 0x0001, idx, null, 0, CONTROL_TIMEOUT_MS)
                    Thread.sleep(durationMs.toLong())
                    conn.controlTransfer(0x41, 0x05, 0x0000, idx, null, 0, CONTROL_TIMEOUT_MS)
                }
                ChipFamily.CH34X -> {
                    // Toggle CH34x break bit in reg 0x05/0x18
                    val regBuf = ByteArray(2)
                    conn.controlTransfer(0xC0, 0x95, 0x1805, 0x0000, regBuf, 2, CONTROL_TIMEOUT_MS)
                    val reg0 = regBuf[0].toInt() and 0xFF
                    val reg1 = regBuf[1].toInt() and 0xFF
                    val breakVal = ((reg1 and 0xBF) shl 8) or (reg0 and 0xFE)
                    conn.controlTransfer(0x40, 0x9A, 0x1805, breakVal, null, 0, CONTROL_TIMEOUT_MS)
                    Thread.sleep(durationMs.toLong())
                    val normalVal = ((reg1 or 0x40) shl 8) or (reg0 or 0x01)
                    conn.controlTransfer(0x40, 0x9A, 0x1805, normalVal, null, 0, CONTROL_TIMEOUT_MS)
                }
                ChipFamily.PL2303, ChipFamily.CDC_ACM, ChipFamily.GENERIC_BULK -> {
                    val ctrlIdx = activeControlInterface?.id ?: 0
                    conn.controlTransfer(0x21, 0x23, durationMs, ctrlIdx, null, 0, CONTROL_TIMEOUT_MS)
                    Thread.sleep(durationMs.toLong())
                    conn.controlTransfer(0x21, 0x23, 0x0000, ctrlIdx, null, 0, CONTROL_TIMEOUT_MS)
                }
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    // =========================================================================
    // Bulk TX Write + Background Bulk RX Reader (with FTDI 2-byte status strip)
    // =========================================================================
    private fun writeBytes(data: ByteArray): Boolean {
        val conn = activeConnection ?: return false
        val epOut = bulkOutEndpoint ?: return false
        synchronized(writeLock) {
            var offset = 0
            val maxChunk = epOut.maxPacketSize.coerceAtLeast(64)
            while (offset < data.size) {
                val len = minOf(maxChunk, data.size - offset)
                val slice = if (offset == 0 && len == data.size) data else data.copyOfRange(offset, offset + len)
                val written = conn.bulkTransfer(epOut, slice, slice.size, WRITE_TIMEOUT_MS)
                if (written < 0) return false
                offset += len
            }
            return true
        }
    }

    private fun startReadLoop(conn: UsbDeviceConnection, epIn: UsbEndpoint, chip: ChipFamily) {
        reading.set(true)
        val packetSize = epIn.maxPacketSize.coerceAtLeast(64)
        val bufSize = (packetSize * 8).coerceAtMost(4096)

        val worker = Thread({
            val buf = ByteArray(bufSize)
            var consecutiveErrors = 0
            while (reading.get()) {
                val n = try {
                    conn.bulkTransfer(epIn, buf, buf.size, READ_TIMEOUT_MS)
                } catch (_: Exception) {
                    -1
                }

                if (n > 0) {
                    consecutiveErrors = 0
                    val payload = if (chip == ChipFamily.FTDI) {
                        stripFtdiModemHeaders(buf, n, packetSize)
                    } else {
                        buf.copyOf(n)
                    }
                    if (payload.isNotEmpty()) {
                        mainHandler.post {
                            eventSink?.success(mapOf("type" to "data", "bytes" to payload))
                        }
                    }
                } else if (n < 0) {
                    // Timeout returns -1 on Android UsbDeviceConnection.bulkTransfer; check if device still attached
                    val dev = activeDevice
                    if (dev == null || !usbManager.deviceList.containsKey(dev.deviceName)) {
                        consecutiveErrors++
                        if (consecutiveErrors >= 2) {
                            disconnectInternal("USB Console Cable disconnected.")
                            break
                        }
                    }
                }
            }
        }, "UsbConsoleRxThread")
        worker.isDaemon = true
        worker.start()
        readThread = worker
    }

    /**
     * Every FTDI USB Bulk-IN sub-packet of length [maxPacketSize] begins with 2 modem status bytes.
     * Strip those 2 bytes from every chunk so clean RS-232 UART bytes reach the terminal.
     */
    private fun stripFtdiModemHeaders(raw: ByteArray, length: Int, maxPacketSize: Int): ByteArray {
        if (length <= 2) return ByteArray(0)
        val out = ByteArrayOutputStream(length)
        var offset = 0
        while (offset < length) {
            val chunkLen = minOf(maxPacketSize, length - offset)
            if (chunkLen > 2) {
                out.write(raw, offset + 2, chunkLen - 2)
            }
            offset += chunkLen
        }
        return out.toByteArray()
    }

    private fun disconnectInternal(reason: String?) {
        reading.set(false)
        val thread = readThread
        readThread = null
        if (thread != null && thread != Thread.currentThread()) {
            try {
                thread.join(350)
            } catch (_: Exception) {}
        }

        val conn = activeConnection
        val ctrlIface = activeControlInterface
        val dataIface = activeDataInterface
        val chip = activeChip

        activeConnection = null
        activeDevice = null
        activeControlInterface = null
        activeDataInterface = null
        bulkInEndpoint = null
        bulkOutEndpoint = null

        if (conn != null) {
            try {
                if (chip == ChipFamily.CP210X && dataIface != null) {
                    conn.controlTransfer(0x41, 0x00, 0x0000, dataIface.id, null, 0, 300)
                }
            } catch (_: Exception) {}
            try {
                if (dataIface != null) conn.releaseInterface(dataIface)
            } catch (_: Exception) {}
            try {
                if (ctrlIface != null && ctrlIface.id != dataIface?.id) conn.releaseInterface(ctrlIface)
            } catch (_: Exception) {}
            try {
                conn.close()
            } catch (_: Exception) {}
        }

        if (reason != null) {
            mainHandler.post {
                eventSink?.success(mapOf("type" to "disconnected", "reason" to reason))
            }
        }
    }

    fun dispose() {
        disconnectInternal(null)
        if (receiverRegistered) {
            try {
                context.unregisterReceiver(usbReceiver)
            } catch (_: Exception) {}
            receiverRegistered = false
        }
    }
}
