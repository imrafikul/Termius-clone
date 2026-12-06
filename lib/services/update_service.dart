import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';

class AppVersionInfo {
  final String versionName;
  final int versionCode;
  final String updatesDir;

  const AppVersionInfo({
    required this.versionName,
    required this.versionCode,
    required this.updatesDir,
  });
}

class AppUpdateInfo {
  final String currentVersionName;
  final int currentVersionCode;
  final String latestVersionName;
  final int latestVersionCode;
  final String apkUrl;
  final int apkSizeBytes;
  final String notes;
  final String builtAt;
  final String updatesDir;

  const AppUpdateInfo({
    required this.currentVersionName,
    required this.currentVersionCode,
    required this.latestVersionName,
    required this.latestVersionCode,
    required this.apkUrl,
    required this.apkSizeBytes,
    required this.notes,
    required this.builtAt,
    required this.updatesDir,
  });

  String get formattedSize {
    if (apkSizeBytes <= 0) return 'APK';
    final mb = apkSizeBytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }
}

class UpdateService {
  static const String manifestUrl =
      'https://github.com/imrafikul/Termius-clone/releases/download/latest/version.json';
  static const String fallbackApkUrl =
      'https://github.com/imrafikul/Termius-clone/releases/download/latest/app-release.apk';

  static const MethodChannel _bridgeChannel =
      MethodChannel('com.pptpsolution.app/app_bridge');

  static final UpdateService _instance = UpdateService._internal();
  factory UpdateService() => _instance;
  UpdateService._internal();

  Future<AppVersionInfo?> getInstalledVersion() async {
    try {
      final raw = await _bridgeChannel
          .invokeMapMethod<String, dynamic>('getAppVersionInfo');
      if (raw == null) return null;
      return AppVersionInfo(
        versionName: (raw['versionName'] ?? '2.0.0').toString(),
        versionCode: (raw['versionCode'] is num)
            ? (raw['versionCode'] as num).toInt()
            : int.tryParse((raw['versionCode'] ?? '1').toString()) ?? 1,
        updatesDir: (raw['updatesDir'] ?? '').toString(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Checks GitHub Releases latest/version.json and returns [AppUpdateInfo]
  /// if a newer versionCode is available than the currently installed APK.
  Future<AppUpdateInfo?> checkForUpdate() async {
    final installed = await getInstalledVersion();
    if (installed == null) return null;

    final ts = DateTime.now().millisecondsSinceEpoch;
    final uri = Uri.parse('$manifestUrl?t=$ts');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);

    try {
      final req = await client.getUrl(uri);
      req.followRedirects = true;
      req.maxRedirects = 6;
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache, no-store');
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      req.headers.set(HttpHeaders.userAgentHeader, 'UniversalWebUI-Android/${installed.versionName}');

      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        return null;
      }

      final body = await res.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) return null;

      final latestCode = (decoded['versionCode'] is num)
          ? (decoded['versionCode'] as num).toInt()
          : int.tryParse((decoded['versionCode'] ?? '0').toString()) ?? 0;

      if (latestCode <= installed.versionCode) {
        return null;
      }

      final latestName = (decoded['versionName'] ?? '2.0.$latestCode').toString().trim();
      final apkUrlRaw = (decoded['apkUrl'] ?? fallbackApkUrl).toString().trim();
      final apkSize = (decoded['apkSize'] is num)
          ? (decoded['apkSize'] as num).toInt()
          : int.tryParse((decoded['apkSize'] ?? '0').toString()) ?? 0;
      final notes = (decoded['notes'] ?? 'Bug fixes & performance improvements').toString().trim();
      final builtAt = (decoded['builtAt'] ?? '').toString().trim();

      return AppUpdateInfo(
        currentVersionName: installed.versionName,
        currentVersionCode: installed.versionCode,
        latestVersionName: latestName.isNotEmpty ? latestName : '2.0.$latestCode',
        latestVersionCode: latestCode,
        apkUrl: apkUrlRaw.isNotEmpty ? apkUrlRaw : fallbackApkUrl,
        apkSizeBytes: apkSize,
        notes: notes,
        builtAt: builtAt,
        updatesDir: installed.updatesDir,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads the release APK into the native FileProvider updates directory
  /// with live progress callbacks, removing older cached APKs first.
  Future<String> downloadApk(
    AppUpdateInfo info, {
    required void Function(int receivedBytes, int totalBytes) onProgress,
  }) async {
    if (info.updatesDir.isEmpty) {
      throw Exception('App updates directory unavailable.');
    }

    final dir = Directory(info.updatesDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    // Clean up older downloaded APKs
    try {
      await for (final entity in dir.list()) {
        if (entity is File && entity.path.endsWith('.apk')) {
          await entity.delete();
        }
      }
    } catch (_) {}

    final targetPath =
        '${dir.path}/app-release-${info.latestVersionCode}.apk';
    final tempFile = File('$targetPath.part');
    final finalFile = File(targetPath);

    final uri = Uri.parse(info.apkUrl);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    IOSink? sink;

    try {
      final req = await client.getUrl(uri);
      req.followRedirects = true;
      req.maxRedirects = 8;
      req.headers.set(HttpHeaders.userAgentHeader, 'UniversalWebUI-Android/${info.currentVersionName}');

      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        throw Exception('Download failed (HTTP ${res.statusCode})');
      }

      final totalBytes = res.contentLength > 0 ? res.contentLength : info.apkSizeBytes;
      sink = tempFile.openWrite();

      int received = 0;
      int lastEmitMs = 0;

      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastEmitMs >= 120 || (totalBytes > 0 && received >= totalBytes)) {
          lastEmitMs = now;
          onProgress(received, totalBytes);
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (received < 1024 * 1024) {
        throw Exception('Downloaded APK appears incomplete ($received bytes).');
      }

      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await tempFile.rename(finalFile.path);
      onProgress(received, totalBytes > 0 ? totalBytes : received);
      return finalFile.path;
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  /// Launches Android's native Package Installer via FileProvider.
  /// Returns `'STARTED'` or `'PERMISSION_REQUIRED'`.
  Future<String> installDownloadedApk(String filePath) async {
    final res = await _bridgeChannel.invokeMethod<String>(
      'installApk',
      {'filePath': filePath},
    );
    return res ?? 'STARTED';
  }
}
