import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/services.dart';

class UsbConsoleDevice {
  final int deviceId;
  final String deviceName;
  final int vid;
  final int pid;
  final String vidHex;
  final String pidHex;
  final String productName;
  final String manufacturerName;
  final String chipFamily;
  final bool hasPermission;

  const UsbConsoleDevice({
    required this.deviceId,
    required this.deviceName,
    required this.vid,
    required this.pid,
    required this.vidHex,
    required this.pidHex,
    required this.productName,
    required this.manufacturerName,
    required this.chipFamily,
    required this.hasPermission,
  });

  factory UsbConsoleDevice.fromMap(Map<dynamic, dynamic> map) {
    return UsbConsoleDevice(
      deviceId: (map['deviceId'] as num?)?.toInt() ?? 0,
      deviceName: map['deviceName']?.toString() ?? '',
      vid: (map['vid'] as num?)?.toInt() ?? 0,
      pid: (map['pid'] as num?)?.toInt() ?? 0,
      vidHex: map['vidHex']?.toString() ?? '0x0000',
      pidHex: map['pidHex']?.toString() ?? '0x0000',
      productName: map['productName']?.toString() ?? 'USB Console Cable',
      manufacturerName: map['manufacturerName']?.toString() ?? '',
      chipFamily: map['chipFamily']?.toString() ?? 'Universal USB-Serial',
      hasPermission: map['hasPermission'] == true,
    );
  }
}

/// Pure-Kotlin Driverless Android USB-OTG RS-232 / RJ45 Console Cable Engine.
///
/// Works WITHOUT external drivers for ALL console cable chips:
/// FTDI (FT232R/H/RNL), WCH CH340/CH341/CH9102/CH343, Silicon Labs CP210x,
/// Prolific PL2303 (HXA/TA/HXN/GL/GS), Cisco & Huawei USB Console, and Universal CDC-ACM.
class UsbSerialConsoleService {
  static const MethodChannel _methodChannel =
      MethodChannel('com.pptpsolution.app/usb_console');
  static const EventChannel _eventChannel =
      EventChannel('com.pptpsolution.app/usb_console_data');

  StreamSubscription<dynamic>? _eventSub;
  bool _connected = false;
  String? _deviceName;
  String? _chipFamily;
  String? _lastError;

  bool get isConnected => _connected;
  String get deviceName => _deviceName ?? 'USB-OTG Console';
  String get chipFamily => _chipFamily ?? 'Driverless USB-UART';
  String? get lastError => _lastError;

  static int recommendedBaudRate(String vendor) {
    if (vendor == 'MikroTik' || vendor == 'TP-Link') {
      return 115200;
    }
    return 9600;
  }

  /// List all attached USB-OTG console cables (auto-detects chip family & VID/PID).
  Future<List<UsbConsoleDevice>> listDevices() async {
    try {
      final raw = await _methodChannel.invokeMethod<List<dynamic>>('listDevices');
      if (raw == null) return [];
      return raw
          .whereType<Map<dynamic, dynamic>>()
          .map(UsbConsoleDevice.fromMap)
          .toList();
    } catch (e) {
      _lastError = e.toString();
      return [];
    }
  }

  /// Connect to the specified USB-OTG console cable without any external driver.
  /// Automatically requests Android USB permission if needed.
  Future<bool> connect({
    required UsbConsoleDevice device,
    int baudRate = 9600,
    int dataBits = 8,
    int stopBits = 1,
    int parity = 0, // 0 = None, 1 = Odd, 2 = Even
    required void Function(String chunk) onData,
    void Function(String reason)? onDisconnect,
  }) async {
    await disconnect();
    _lastError = null;

    _eventSub = _eventChannel.receiveBroadcastStream().listen(
      (dynamic event) {
        if (event is! Map) return;
        final type = event['type']?.toString();
        if (type == 'data') {
          final bytes = event['bytes'];
          if (bytes is Uint8List && bytes.isNotEmpty) {
            onData(utf8.decode(bytes, allowMalformed: true));
          } else if (bytes is List<int> && bytes.isNotEmpty) {
            onData(utf8.decode(bytes, allowMalformed: true));
          }
        } else if (type == 'disconnected') {
          _connected = false;
          final reason =
              event['reason']?.toString() ?? 'USB Console Cable unplugged.';
          onDisconnect?.call(reason);
        }
      },
      onError: (Object err) {
        _connected = false;
        _lastError = err.toString();
        onDisconnect?.call('USB Console read error: $err');
      },
    );

    try {
      final res = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>(
        'connect',
        <String, dynamic>{
          'deviceId': device.deviceId,
          'baudRate': baudRate,
          'dataBits': dataBits,
          'stopBits': stopBits,
          'parity': parity,
        },
      );

      if (res == null || res['ok'] != true) {
        _lastError = 'Failed to initialize USB-OTG console cable.';
        await disconnect();
        return false;
      }

      _connected = true;
      _deviceName = res['deviceName']?.toString() ?? device.productName;
      _chipFamily = res['chipFamily']?.toString() ?? device.chipFamily;

      // Wake router/switch/OLT console prompt cleanly
      await writeRaw('\r');
      return true;
    } on PlatformException catch (e) {
      _lastError = e.message ?? e.code;
      await disconnect();
      return false;
    } catch (e) {
      _lastError = e.toString();
      await disconnect();
      return false;
    }
  }

  Future<bool> setParameters({
    required int baudRate,
    int dataBits = 8,
    int stopBits = 1,
    int parity = 0,
  }) async {
    if (!_connected) return false;
    try {
      final ok = await _methodChannel.invokeMethod<bool>('setParameters', {
        'baudRate': baudRate,
        'dataBits': dataBits,
        'stopBits': stopBits,
        'parity': parity,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> sendBreak({int durationMs = 250}) async {
    if (!_connected) return false;
    try {
      final ok = await _methodChannel.invokeMethod<bool>('sendBreak', {
        'durationMs': durationMs,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> writeCommand(String command, {String lineEnding = '\r'}) async {
    await writeRaw('$command$lineEnding');
  }

  Future<void> writeRaw(String raw) async {
    if (!_connected || raw.isEmpty) return;
    try {
      await _methodChannel.invokeMethod<bool>('write', <String, dynamic>{
        'bytes': Uint8List.fromList(utf8.encode(raw)),
      });
    } catch (_) {}
  }

  Future<void> disconnect() async {
    _connected = false;
    await _eventSub?.cancel();
    _eventSub = null;
    try {
      await _methodChannel.invokeMethod<bool>('disconnect');
    } catch (_) {}
  }
}
