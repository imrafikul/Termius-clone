import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/pptp_profile.dart';
import 'storage_service.dart';

class AppUser {
  final String uid;
  final String email;
  final String displayName;
  final String photoUrl;
  final String idToken;
  final DateTime signedInAt;

  const AppUser({
    required this.uid,
    required this.email,
    required this.displayName,
    required this.photoUrl,
    required this.idToken,
    required this.signedInAt,
  });

  String get initials {
    final src = displayName.trim().isNotEmpty ? displayName.trim() : email.trim();
    if (src.isEmpty) return 'U';
    final parts = src.split(RegExp(r'\s+'));
    if (parts.length >= 2 && parts[0].isNotEmpty && parts[1].isNotEmpty) {
      return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
    }
    return src.substring(0, 1).toUpperCase();
  }

  Map<String, dynamic> toMap() => {
        'uid': uid,
        'email': email,
        'displayName': displayName,
        'photoUrl': photoUrl,
        'idToken': idToken,
        'signedInAt': signedInAt.toIso8601String(),
      };

  factory AppUser.fromMap(Map<String, dynamic> map) {
    return AppUser(
      uid: (map['uid'] ?? '').toString(),
      email: (map['email'] ?? '').toString(),
      displayName: (map['displayName'] ?? map['name'] ?? '').toString(),
      photoUrl: (map['photoUrl'] ?? map['photo'] ?? '').toString(),
      idToken: (map['idToken'] ?? map['token'] ?? '').toString(),
      signedInAt: map['signedInAt'] != null
          ? (DateTime.tryParse(map['signedInAt'].toString()) ?? DateTime.now())
          : DateTime.now(),
    );
  }
}

class CloudRelayResult {
  final bool connected;
  final bool gatewayReady;
  final String message;
  final String? assignedIp;
  final String? error;

  const CloudRelayResult({
    required this.connected,
    this.gatewayReady = false,
    required this.message,
    this.assignedIp,
    this.error,
  });
}

class AuthService {
  static const String _storageKeyUser = 'universal_webui_google_user_v1';
  static const String _storageKeyRelayUrl = 'universal_webui_relay_server_url_v1';

  static const String defaultPortalUrl =
      'https://ais-pre-asqdovr5velabzynznrur2-605117365928.asia-southeast1.run.app';
  static const String devPortalUrl =
      'https://ais-dev-asqdovr5velabzynznrur2-605117365928.asia-southeast1.run.app';
  static const String firebaseProjectId = 'lofty-imprint-2pthm';
  static const String firestoreDatabaseId =
      'ai-studio-netroutepptpmana-ddcd486e-3af3-4cfe-81c4-98f797f991a7';

  static const MethodChannel _bridgeChannel =
      MethodChannel('com.pptpsolution.app/app_bridge');
  static const EventChannel _authLinkChannel =
      EventChannel('com.pptpsolution.app/auth_links');

  static final AuthService _instance = AuthService._internal();
  factory AuthService() => _instance;
  AuthService._internal();

  final StreamController<AppUser?> _userController =
      StreamController<AppUser?>.broadcast();
  Stream<AppUser?> get userStream => _userController.stream;

  AppUser? _currentUser;
  AppUser? get currentUser => _currentUser;

  bool _listeningLinks = false;

  Future<AppUser?> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKeyUser);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        final user = AppUser.fromMap(decoded);
        if (user.uid.isNotEmpty && user.email.isNotEmpty) {
          _currentUser = user;
        }
      } catch (_) {
        await prefs.remove(_storageKeyUser);
      }
    }

    _attachDeepLinkListener();

    // Check if app was launched via universalwebui://auth?payload=...
    try {
      final initialLink =
          await _bridgeChannel.invokeMethod<String>('consumeInitialAuthLink');
      if (initialLink != null && initialLink.isNotEmpty) {
        final parsed = await completeFromCallbackOrCode(initialLink);
        if (parsed != null) {
          return parsed;
        }
      }
    } catch (_) {
      // Ignore if channel unavailable
    }

    _userController.add(_currentUser);
    return _currentUser;
  }

  void _attachDeepLinkListener() {
    if (_listeningLinks) return;
    _listeningLinks = true;
    try {
      _authLinkChannel.receiveBroadcastStream().listen((dynamic event) {
        if (event is String && event.isNotEmpty) {
          completeFromCallbackOrCode(event);
        }
      }, onError: (_) {});
    } catch (_) {}
  }

  Future<void> openExternalUrl(String url) async {
    await _bridgeChannel.invokeMethod<bool>('openExternalUrl', {'url': url});
  }

  Future<void> openAndroidVpnSettings() async {
    await _bridgeChannel.invokeMethod<bool>('openAndroidVpnSettings');
  }

  Future<void> startGoogleLogin({bool useDevPortal = false}) async {
    final base = useDevPortal ? devPortalUrl : defaultPortalUrl;
    final url =
        '$base/?android_auth_callback=${Uri.encodeComponent('universalwebui://auth')}';
    await openExternalUrl(url);
  }

  Future<AppUser?> completeFromCallbackOrCode(String rawInput) async {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) return null;

    String payloadB64 = trimmed;
    if (trimmed.startsWith('universalwebui://')) {
      final uri = Uri.tryParse(trimmed);
      final p = uri?.queryParameters['payload'];
      if (p == null || p.isEmpty) return null;
      payloadB64 = p;
    }

    try {
      String normalized = payloadB64.replaceAll('-', '+').replaceAll('_', '/');
      while (normalized.length % 4 != 0) {
        normalized += '=';
      }
      final jsonStr = utf8.decode(base64Decode(normalized));
      final map = jsonDecode(jsonStr) as Map<String, dynamic>;
      final user = AppUser(
        uid: (map['uid'] ?? '').toString().trim(),
        email: (map['email'] ?? '').toString().trim(),
        displayName: (map['name'] ?? map['displayName'] ?? '').toString().trim(),
        photoUrl: (map['photo'] ?? map['photoUrl'] ?? '').toString().trim(),
        idToken: (map['token'] ?? map['idToken'] ?? '').toString().trim(),
        signedInAt: DateTime.now(),
      );

      if (user.uid.isEmpty || user.email.isEmpty || user.idToken.isEmpty) {
        return null;
      }

      _currentUser = user;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_storageKeyUser, jsonEncode(user.toMap()));
      _userController.add(user);

      // Sync cloud profiles in background immediately after sign-in
      unawaited(syncProfilesFromFirestore());
      return user;
    } catch (_) {
      return null;
    }
  }

  Future<void> signOut() async {
    _currentUser = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_storageKeyUser);
    _userController.add(null);
  }

  Future<String> getRelayServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_storageKeyRelayUrl)?.trim();
    if (saved != null && saved.isNotEmpty) return saved;
    return defaultPortalUrl;
  }

  Future<void> setRelayServerUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    final clean = url.trim().replaceAll(RegExp(r'/+$'), '');
    await prefs.setString(_storageKeyRelayUrl, clean.isEmpty ? defaultPortalUrl : clean);
  }

  /// Syncs the signed-in user's isolated Firestore PPTP/VPN profiles into local storage.
  Future<int> syncProfilesFromFirestore() async {
    final user = _currentUser;
    if (user == null || user.uid.isEmpty || user.idToken.isEmpty) return 0;

    final url = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$firebaseProjectId/databases/$firestoreDatabaseId/documents/users/${user.uid}/profiles',
    );

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(url);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${user.idToken}');
      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) return 0;

      final body = await res.transform(utf8.decoder).join();
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      final docs = decoded['documents'] as List<dynamic>? ?? [];
      if (docs.isEmpty) return 0;

      final storage = StorageService();
      int imported = 0;
      for (final rawDoc in docs) {
        final docMap = rawDoc as Map<String, dynamic>;
        final fields = docMap['fields'] as Map<String, dynamic>?;
        if (fields == null) continue;

        String readStr(String k, [String fallback = '']) {
          final f = fields[k] as Map<String, dynamic>?;
          return (f?['stringValue'] ?? fallback).toString();
        }

        int readInt(String k, int fallback) {
          final f = fields[k] as Map<String, dynamic>?;
          if (f == null) return fallback;
          if (f['integerValue'] != null) {
            return int.tryParse(f['integerValue'].toString()) ?? fallback;
          }
          if (f['doubleValue'] != null) {
            return (f['doubleValue'] as num).toInt();
          }
          return fallback;
        }

        bool readBool(String k, bool fallback) {
          final f = fields[k] as Map<String, dynamic>?;
          if (f == null || f['booleanValue'] == null) return fallback;
          return f['booleanValue'] == true;
        }

        final id = readStr('id');
        final host = readStr('host');
        if (id.isEmpty || host.isEmpty) continue;

        final profile = PPTPProfile(
          id: id,
          ispName: readStr('ispName', 'ISP Router'),
          host: host,
          port: readInt('port', 1723),
          username: readStr('username'),
          password: readStr('password'),
          targetSubnet: readStr('targetSubnet', '0.0.0.0/0'),
          routerIp: readStr('routerIp', '192.168.88.1'),
          sshPort: readInt('sshPort', 22),
          winboxPort: readInt('winboxPort', 8291),
          webPort: readInt('webPort', 80),
          apiPort: readInt('apiPort', 8728),
          mtu: readInt('mtu', 1400),
          mppeEnabled: readBool('mppeEnabled', true),
          createdAt: DateTime.now(),
        );
        await storage.upsertProfile(profile);
        imported++;
      }
      return imported;
    } catch (_) {
      return 0;
    } finally {
      client.close(force: true);
    }
  }

  /// Connects PPTP/L2TP/SSTP via the WebUI/VPS Linux Server Relay (bypasses Android 12+ GRE Protocol 47 block).
  Future<CloudRelayResult> connectViaCloudRelay(
    PPTPProfile profile, {
    String? customServerUrl,
  }) async {
    final base = (customServerUrl ?? await getRelayServerUrl())
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.parse('$base/api/vpn/connect');

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      final payload = jsonEncode({
        'protocol': 'pptp',
        'host': profile.host,
        'port': profile.port,
        'username': profile.username,
        'password': profile.password,
        'targetSubnet': profile.targetSubnet,
        'routerIp': profile.routerIp,
        'sshPort': profile.sshPort,
        'winboxPort': profile.winboxPort,
        'mtu': profile.mtu,
        'mppeEnabled': profile.mppeEnabled,
        'routingMode': profile.targetSubnet.trim() == '0.0.0.0/0' ? 'full' : 'split',
      });
      req.write(payload);

      final res = await req.close().timeout(const Duration(seconds: 25));
      final body = await res.transform(utf8.decoder).join();
      final data = jsonDecode(body) as Map<String, dynamic>;

      final ok = data['connected'] == true || data['pptpTunnelConnected'] == true;
      final gwReady = data['jumpGatewayReady'] == true;
      final msg = (data['message'] ?? data['detail'] ?? '').toString();
      final err = data['error']?.toString();
      final ip = data['assignedIp']?.toString() ?? data['localIp']?.toString();

      if (ok || gwReady) {
        return CloudRelayResult(
          connected: ok,
          gatewayReady: gwReady,
          message: msg.isNotEmpty
              ? msg
              : (ok ? 'Cloud Relay PPTP Connected' : 'MikroTik Gateway Reachable via Relay'),
          assignedIp: ip,
        );
      }
      return CloudRelayResult(
        connected: false,
        message: msg.isNotEmpty ? msg : 'Relay PPTP connection failed',
        error: err ?? 'HTTP ${res.statusCode}',
      );
    } catch (e) {
      return CloudRelayResult(
        connected: false,
        message: 'Could not reach Relay Server ($base)',
        error: e.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> disconnectViaCloudRelay({String? customServerUrl}) async {
    final base = (customServerUrl ?? await getRelayServerUrl())
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.parse('$base/api/vpn/disconnect');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.write('{}');
      await req.close().timeout(const Duration(seconds: 8));
    } catch (_) {
      // Ignore disconnect errors
    } finally {
      client.close(force: true);
    }
  }
}
