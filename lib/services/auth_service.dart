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
  final String refreshToken;
  final DateTime signedInAt;

  const AppUser({
    required this.uid,
    required this.email,
    required this.displayName,
    required this.photoUrl,
    required this.idToken,
    this.refreshToken = '',
    required this.signedInAt,
  });

  AppUser copyWith({
    String? idToken,
    String? refreshToken,
  }) {
    return AppUser(
      uid: uid,
      email: email,
      displayName: displayName,
      photoUrl: photoUrl,
      idToken: idToken ?? this.idToken,
      refreshToken: refreshToken ?? this.refreshToken,
      signedInAt: signedInAt,
    );
  }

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
        'refreshToken': refreshToken,
        'signedInAt': signedInAt.toIso8601String(),
      };

  factory AppUser.fromMap(Map<String, dynamic> map) {
    return AppUser(
      uid: (map['uid'] ?? '').toString(),
      email: (map['email'] ?? '').toString(),
      displayName: (map['displayName'] ?? map['name'] ?? '').toString(),
      photoUrl: (map['photoUrl'] ?? map['photo'] ?? '').toString(),
      idToken: (map['idToken'] ?? map['token'] ?? '').toString(),
      refreshToken: (map['refreshToken'] ?? '').toString(),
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

  // Public HTTPS Portals (verified HTTP 200 & in Firebase authorizedDomains — zero 403, MIUI-safe)
  static const String primaryGoogleLoginPortal = 'https://netroute.ai.studio';
  static const String backupGoogleLoginPortal =
      'https://netroute-pptp-manager-92163536420.asia-southeast1.run.app';

  // Public Firebase Web Config (lofty-imprint-2pthm)
  static const String firebaseApiKey = 'AIzaSyCEe216oVF2WRpTJhPdxU_Zva9kz6lNXq4';
  static const String firebaseAuthDomain = 'lofty-imprint-2pthm.firebaseapp.com';
  static const String firebaseProjectId = 'lofty-imprint-2pthm';
  static const String firebaseAppId = '1:92163536420:web:97f840456799b6cd43cab1';
  static const String firestoreDatabaseId =
      'ai-studio-netroutepptpmana-ddcd486e-3af3-4cfe-81c4-98f797f991a7';

  static const String defaultRelayUrl = 'http://127.0.0.1:3000';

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

    // Check if app was launched or cold-started via universalwebui://auth?payload=...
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

  /// Opens the public HTTPS Cloud Run Portal (https://netroute.ai.studio) in Chrome
  /// for real Google Firebase Authentication. Unlike localhost servers or ais-dev URLs,
  /// this HTTPS portal never returns 403 and keeps working even if Android/MIUI suspends
  /// the background app while Chrome is open. On completion, Chrome returns to the app via
  /// universalwebui://auth?payload=...
  Future<String> startGoogleLogin({bool useBackup = false}) async {
    final basePortal = useBackup ? backupGoogleLoginPortal : primaryGoogleLoginPortal;
    final loginUrl =
        '$basePortal/?android_login=1&android_auth_callback=${Uri.encodeComponent('universalwebui://auth')}';
    await openExternalUrl(loginUrl);
    return loginUrl;
  }

  Future<AppUser?> _saveSignedInMap(Map<String, dynamic> map) async {
    final user = AppUser(
      uid: (map['uid'] ?? '').toString().trim(),
      email: (map['email'] ?? '').toString().trim(),
      displayName: (map['name'] ?? map['displayName'] ?? '').toString().trim(),
      photoUrl: (map['photo'] ?? map['photoUrl'] ?? '').toString().trim(),
      idToken: (map['token'] ?? map['idToken'] ?? '').toString().trim(),
      refreshToken: (map['refreshToken'] ?? '').toString().trim(),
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
  }

  Future<AppUser?> completeFromCallbackOrCode(String rawInput) async {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) return null;

    String payloadB64 = trimmed;
    if (trimmed.startsWith('universalwebui://') || trimmed.contains('payload=')) {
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
      return _saveSignedInMap(map);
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
    return defaultRelayUrl;
  }

  Future<void> setRelayServerUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    final clean = url.trim().replaceAll(RegExp(r'/+$'), '');
    await prefs.setString(_storageKeyRelayUrl, clean.isEmpty ? defaultRelayUrl : clean);
  }

  /// Refreshes the Firebase ID token using the saved refresh token when the 1-hour token expires.
  Future<String?> _refreshIdToken() async {
    final user = _currentUser;
    if (user == null || user.refreshToken.isEmpty) return null;

    final uri = Uri.parse(
      'https://securetoken.googleapis.com/v1/token?key=$firebaseApiKey',
    );
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
        charset: 'utf-8',
      );
      req.write(
        'grant_type=refresh_token&refresh_token=${Uri.encodeComponent(user.refreshToken)}',
      );
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;
      final body = await res.transform(utf8.decoder).join();
      final data = jsonDecode(body) as Map<String, dynamic>;
      final newIdToken = (data['id_token'] ?? '').toString().trim();
      final newRefresh = (data['refresh_token'] ?? user.refreshToken).toString().trim();
      if (newIdToken.isEmpty) return null;

      final updated = user.copyWith(idToken: newIdToken, refreshToken: newRefresh);
      _currentUser = updated;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_storageKeyUser, jsonEncode(updated.toMap()));
      return newIdToken;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Syncs the signed-in user's isolated Firestore PPTP/VPN profiles into local storage.
  Future<int> syncProfilesFromFirestore() async {
    final user = _currentUser;
    if (user == null || user.uid.isEmpty || user.idToken.isEmpty) return 0;

    final url = Uri.parse(
      'https://firestore.googleapis.com/v1/projects/$firebaseProjectId/databases/$firestoreDatabaseId/documents/users/${user.uid}/profiles',
    );

    Future<HttpClientResponse?> fetchWithToken(HttpClient client, String token) async {
      final req = await client.getUrl(url);
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      return req.close().timeout(const Duration(seconds: 12));
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      var res = await fetchWithToken(client, user.idToken);
      if (res != null && (res.statusCode == 401 || res.statusCode == 403)) {
        await res.drain<void>();
        final refreshed = await _refreshIdToken();
        if (refreshed != null && refreshed.isNotEmpty) {
          res = await fetchWithToken(client, refreshed);
        }
      }
      if (res == null || res.statusCode != 200) return 0;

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

        final protoRaw = readStr('protocol', 'pptp').toLowerCase();
        final proto = (protoRaw == 'l2tp' || protoRaw == 'sstp') ? protoRaw : 'pptp';

        final profile = PPTPProfile(
          id: id,
          ispName: readStr('ispName', 'ISP Router'),
          protocol: proto,
          host: host,
          port: readInt('port', proto == 'sstp' ? 443 : (proto == 'l2tp' ? 1701 : 1723)),
          username: readStr('username'),
          password: readStr('password'),
          targetSubnet: readStr('targetSubnet', '0.0.0.0/0'),
          routerIp: readStr('routerIp', '192.168.88.1'),
          sshPort: readInt('sshPort', 22),
          winboxPort: readInt('winboxPort', 8291),
          webPort: readInt('webPort', 80),
          apiPort: readInt('apiPort', 8728),
          mtu: readInt('mtu', 1360),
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

  /// Connects PPTP/L2TP/SSTP via a Linux VPS / WebUI Server Relay running server.ts + vpn_tunnel_daemon.py.
  Future<CloudRelayResult> connectViaCloudRelay(
    PPTPProfile profile, {
    String? customServerUrl,
    String? overrideProtocol,
  }) async {
    final base = (customServerUrl ?? await getRelayServerUrl())
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.tryParse('$base/api/vpn/connect');
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      return const CloudRelayResult(
        connected: false,
        message: 'Invalid VPS Relay Server URL',
        error: 'Set a valid http:// or https:// VPS URL in Edit VPS.',
      );
    }

    final proto = (overrideProtocol ?? profile.protocol).trim().toLowerCase();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      final payload = jsonEncode({
        'protocol': proto,
        'host': profile.host,
        'port': profile.port,
        'username': profile.username,
        'password': profile.password,
        'subnets': profile.sanitizedSubnets,
      });
      req.write(payload);

      final res = await req.close().timeout(const Duration(seconds: 30));
      final body = await res.transform(utf8.decoder).join();

      if (res.statusCode == 404 || res.statusCode == 302 || !body.trimLeft().startsWith('{')) {
        return CloudRelayResult(
          connected: false,
          message: 'Relay Server unavailable (HTTP ${res.statusCode})',
          error: 'Use "Native Android VPN" mode directly on phone, or configure your own Linux VPS Relay URL.',
        );
      }

      final data = jsonDecode(body) as Map<String, dynamic>;
      final ok = data['connected'] == true || data['pptpTunnelConnected'] == true;
      final gwReady = data['jumpGatewayReady'] == true;
      final err = data['error']?.toString();
      final ip = data['clientIp']?.toString() ??
          data['assignedIp']?.toString() ??
          data['localIp']?.toString();
      final gw = data['gatewayIp']?.toString();
      final msg = (data['message'] ?? data['detail'] ?? '').toString();

      if (ok || gwReady) {
        return CloudRelayResult(
          connected: ok,
          gatewayReady: gwReady,
          message: msg.isNotEmpty
              ? msg
              : (ok
                  ? 'VPS Relay ${proto.toUpperCase()} Connected${ip != null ? " ($ip -> ${gw ?? profile.host})" : ""}'
                  : 'MikroTik Gateway Reachable via Relay'),
          assignedIp: ip,
        );
      }
      return CloudRelayResult(
        connected: false,
        message: msg.isNotEmpty ? msg : 'Relay ${proto.toUpperCase()} connection failed',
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
    final uri = Uri.tryParse('$base/api/vpn/disconnect');
    if (uri == null) return;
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
