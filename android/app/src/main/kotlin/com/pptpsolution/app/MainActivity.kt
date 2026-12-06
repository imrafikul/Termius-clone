package com.pptpsolution.app

import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    companion object {
        private const val METHOD_CHANNEL = "com.pptpsolution.app/vpn_control"
        private const val EVENT_CHANNEL = "com.pptpsolution.app/vpn_status"
        private const val BRIDGE_CHANNEL = "com.pptpsolution.app/app_bridge"
        private const val AUTH_LINK_CHANNEL = "com.pptpsolution.app/auth_links"
        private const val USB_CONSOLE_CHANNEL = "com.pptpsolution.app/usb_console"
        private const val USB_CONSOLE_EVENTS = "com.pptpsolution.app/usb_console_data"
        private const val VPN_PERMISSION_REQUEST_CODE = 10042
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null
    private var authLinkSink: EventChannel.EventSink? = null
    private var pendingAuthLink: String? = null
    private var pendingStartArgs: Map<String, Any?>? = null
    private var pendingMethodResult: MethodChannel.Result? = null
    private var usbConsoleBridge: UsbConsoleBridge? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        captureAuthIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureAuthIntent(intent)
    }

    private fun captureAuthIntent(intent: Intent?) {
        val data = intent?.data ?: return
        if (data.scheme == "universalwebui" && (data.host == "auth" || data.getQueryParameter("payload") != null)) {
            val link = data.toString()
            val sink = authLinkSink
            if (sink != null) {
                pendingAuthLink = null
                mainHandler.post {
                    sink.success(link)
                }
            } else {
                pendingAuthLink = link
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, AUTH_LINK_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    authLinkSink = events
                    val link = pendingAuthLink
                    if (link != null && events != null) {
                        pendingAuthLink = null
                        mainHandler.post {
                            events.success(link)
                        }
                    }
                }

                override fun onCancel(arguments: Any?) {
                    authLinkSink = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BRIDGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "openExternalUrl" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrBlank()) {
                            result.error("INVALID_URL", "Missing URL", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val browseIntent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(browseIntent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("OPEN_URL_FAILED", e.message ?: "Could not open browser", null)
                        }
                    }

                    "openAndroidVpnSettings" -> {
                        try {
                            val settingsIntent = Intent(Settings.ACTION_VPN_SETTINGS).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(settingsIntent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("VPN_SETTINGS_FAILED", e.message ?: "Could not open VPN settings", null)
                        }
                    }

                    "consumeInitialAuthLink" -> {
                        val link = pendingAuthLink
                        pendingAuthLink = null
                        result.success(link)
                    }

                    "getAppVersionInfo" -> {
                        try {
                            val pInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                packageManager.getPackageInfo(
                                    packageName,
                                    PackageManager.PackageInfoFlags.of(0)
                                )
                            } else {
                                @Suppress("DEPRECATION")
                                packageManager.getPackageInfo(packageName, 0)
                            }
                            val vCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                pInfo.longVersionCode.toInt()
                            } else {
                                @Suppress("DEPRECATION")
                                pInfo.versionCode
                            }
                            val updatesDir = File(cacheDir, "updates")
                            if (!updatesDir.exists()) updatesDir.mkdirs()
                            result.success(
                                mapOf(
                                    "versionName" to (pInfo.versionName ?: "2.0.0"),
                                    "versionCode" to vCode,
                                    "updatesDir" to updatesDir.absolutePath
                                )
                            )
                        } catch (e: Exception) {
                            result.error("VERSION_INFO_FAILED", e.message ?: "Could not read app version", null)
                        }
                    }

                    "installApk" -> {
                        val filePath = call.argument<String>("filePath")
                        if (filePath.isNullOrBlank()) {
                            result.error("INVALID_PATH", "Missing APK file path", null)
                            return@setMethodCallHandler
                        }
                        val apkFile = File(filePath)
                        if (!apkFile.exists()) {
                            result.error("FILE_NOT_FOUND", "APK file not found", null)
                            return@setMethodCallHandler
                        }
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                                !packageManager.canRequestPackageInstalls()
                            ) {
                                val permIntent = Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName")
                                ).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(permIntent)
                                result.success("PERMISSION_REQUIRED")
                                return@setMethodCallHandler
                            }

                            val apkUri = FileProvider.getUriForFile(
                                this,
                                "$packageName.fileprovider",
                                apkFile
                            )
                            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(apkUri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(installIntent)
                            result.success("STARTED")
                        } catch (e: Exception) {
                            result.error("INSTALL_APK_FAILED", e.message ?: "Could not launch APK installer", null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    PPTPVpnService.statusListener = { statusMap ->
                        mainHandler.post {
                            eventSink?.success(statusMap)
                        }
                    }
                    // Immediately emit current state on attach
                    mainHandler.post {
                        eventSink?.success(PPTPVpnService.currentStatusSnapshot())
                    }
                }

                override fun onCancel(arguments: Any?) {
                    PPTPVpnService.statusListener = null
                    eventSink = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startVpn" -> {
                        val args = call.arguments as? Map<String, Any?>
                        if (args == null) {
                            result.error("INVALID_ARGS", "Missing VPN configuration arguments", null)
                            return@setMethodCallHandler
                        }
                        val prepareIntent = VpnService.prepare(this)
                        if (prepareIntent != null) {
                            pendingStartArgs = args
                            pendingMethodResult = result
                            @Suppress("DEPRECATION")
                            startActivityForResult(prepareIntent, VPN_PERMISSION_REQUEST_CODE)
                        } else {
                            launchVpnService(args)
                            result.success(true)
                        }
                    }

                    "stopVpn" -> {
                        val stopIntent = Intent(this, PPTPVpnService::class.java).apply {
                            action = PPTPVpnService.ACTION_STOP
                        }
                        startService(stopIntent)
                        result.success(true)
                    }

                    "isVpnRunning" -> {
                        result.success(PPTPVpnService.isRunning.get())
                    }

                    else -> result.notImplemented()
                }
            }

        // Driverless All-Chip USB-OTG Serial Console Cable Engine
        val bridge = usbConsoleBridge ?: UsbConsoleBridge(applicationContext).also { usbConsoleBridge = it }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, USB_CONSOLE_EVENTS)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    bridge.setEventSink(events)
                }

                override fun onCancel(arguments: Any?) {
                    bridge.setEventSink(null)
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, USB_CONSOLE_CHANNEL)
            .setMethodCallHandler { call, result ->
                bridge.handleMethodCall(call, result)
            }
    }

    override fun onDestroy() {
        usbConsoleBridge?.dispose()
        usbConsoleBridge = null
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == VPN_PERMISSION_REQUEST_CODE) {
            val args = pendingStartArgs
            val res = pendingMethodResult
            pendingStartArgs = null
            pendingMethodResult = null

            if (resultCode == Activity.RESULT_OK && args != null) {
                launchVpnService(args)
                res?.success(true)
            } else {
                res?.error("VPN_DENIED", "User denied Android VPN permission", null)
            }
        }
    }

    private fun launchVpnService(args: Map<String, Any?>) {
        val rawSubnets = (args["targetSubnets"] as? List<*>)
            ?.mapNotNull { it?.toString()?.trim() }
            ?.filter { it.isNotEmpty() }
            ?: listOf("192.168.88.0/24")

        val fullTunnel = (args["fullTunnel"] as? Boolean) ?: true
        val intent = Intent(this, PPTPVpnService::class.java).apply {
            action = PPTPVpnService.ACTION_START
            putExtra(PPTPVpnService.EXTRA_PROTOCOL, args["protocol"]?.toString()?.lowercase() ?: "pptp")
            putExtra(PPTPVpnService.EXTRA_HOST, args["host"]?.toString() ?: "")
            putExtra(PPTPVpnService.EXTRA_PORT, (args["port"] as? Number)?.toInt() ?: 1723)
            putExtra(PPTPVpnService.EXTRA_USERNAME, args["username"]?.toString() ?: "")
            putExtra(PPTPVpnService.EXTRA_PASSWORD, args["password"]?.toString() ?: "")
            putExtra(PPTPVpnService.EXTRA_MTU, (args["mtu"] as? Number)?.toInt() ?: 1340)
            putExtra(PPTPVpnService.EXTRA_PROFILE_NAME, args["profileName"]?.toString() ?: "VPN Tunnel")
            putExtra(PPTPVpnService.EXTRA_FULL_TUNNEL, fullTunnel)
            putStringArrayListExtra(PPTPVpnService.EXTRA_SUBNETS, ArrayList(rawSubnets))
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }
}
