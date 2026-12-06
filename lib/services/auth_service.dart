import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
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

  // Public Firebase Web Config (lofty-imprint-2pthm — "localhost" is in authorizedDomains)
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
  HttpServer? _localAuthServer;
  String _activeNonce = '';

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

  String _generateNonce() {
    final rand = Random.secure();
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    return List<String>.generate(24, (_) => chars[rand.nextInt(chars.length)]).join();
  }

  Future<void> _stopLocalAuthServer() async {
    final srv = _localAuthServer;
    _localAuthServer = null;
    if (srv != null) {
      try {
        await srv.close(force: true);
      } catch (_) {}
    }
  }

  /// Starts an on-device localhost Firebase Google Sign-In bridge (zero 403/404, no AI Studio proxy)
  /// and opens Chrome directly to http://localhost:<port>/login.
  Future<String> startGoogleLogin() async {
    await _stopLocalAuthServer();

    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 48291, shared: true);
    } catch (_) {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: true);
    }

    _localAuthServer = server;
    _activeNonce = _generateNonce();
    final port = server.port;
    final nonce = _activeNonce;

    server.listen((HttpRequest req) async {
      try {
        final path = req.uri.path;
        if (req.method == 'GET' && (path == '/' || path == '/login')) {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.html;
          req.response.headers.set('Cache-Control', 'no-store');
          req.response.write(_buildLocalGoogleAuthHtml(nonce));
          await req.response.close();
          return;
        }

        if (req.method == 'POST' && path == '/complete') {
          final body = await utf8.decoder.bind(req).join();
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          final sentNonce = (decoded['nonce'] ?? '').toString();
          if (sentNonce != _activeNonce) {
            req.response.statusCode = HttpStatus.forbidden;
            req.response.write('Invalid auth session');
            await req.response.close();
            return;
          }

          final savedUser = await _saveSignedInMap(decoded);
          req.response.statusCode = savedUser != null ? HttpStatus.ok : HttpStatus.badRequest;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': savedUser != null}));
          await req.response.close();

          if (savedUser != null) {
            // Keep server up briefly so Chrome completes redirect to universalwebui://auth
            Future<void>.delayed(const Duration(seconds: 4), () {
              unawaited(_stopLocalAuthServer());
            });
          }
          return;
        }

        req.response.statusCode = HttpStatus.notFound;
        req.response.write('Not Found');
        await req.response.close();
      } catch (_) {
        try {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        } catch (_) {}
      }
    });

    final loginUrl = 'http://localhost:$port/login?s=$nonce';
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
      final saved = await _saveSignedInMap(map);
      if (saved != null) {
        unawaited(_stopLocalAuthServer());
      }
      return saved;
    } catch (_) {
      return null;
    }
  }

  Future<void> signOut() async {
    await _stopLocalAuthServer();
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

  /// Self-contained local HTML page served at http://localhost:<port>/login
  /// Authenticates directly with Firebase (lofty-imprint-2pthm) — completely independent of AI Studio URLs.
  String _buildLocalGoogleAuthHtml(String nonce) {
    const template = r'''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Google Sign-In · Universal WebUI</title>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0;
      min-height: 100vh;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #ffffff;
      color: #000000;
      display: flex;
      align-items: center;
      justify-content: center;
      padding: 20px;
    }
    .card {
      width: 100%;
      max-width: 400px;
      border: 1px solid #e2e8f0;
      border-radius: 18px;
      padding: 24px;
      box-shadow: 0 12px 30px rgba(0,0,0,0.06);
    }
    h1 { margin: 0 0 6px; font-size: 20px; font-weight: 800; }
    .sub { margin: 0 0 18px; font-size: 13px; color: #475569; line-height: 1.45; }
    .btn {
      width: 100%;
      padding: 14px 16px;
      border-radius: 12px;
      border: none;
      background: #000000;
      color: #ffffff;
      font-size: 15px;
      font-weight: 700;
      cursor: pointer;
      display: flex;
      align-items: center;
      justify-content: center;
      gap: 10px;
      text-decoration: none;
    }
    .btn:disabled { opacity: 0.6; }
    .btn-outline {
      margin-top: 10px;
      background: #f8fafc;
      color: #000000;
      border: 1px solid #cbd5e1;
      font-size: 13px;
      padding: 11px 14px;
    }
    .box {
      margin-bottom: 14px;
      padding: 12px;
      border-radius: 10px;
      font-size: 12px;
      line-height: 1.45;
      display: none;
    }
    .box.ok { background: #ecfdf5; border: 1px solid #a7f3d0; color: #065f46; display: block; }
    .box.err { background: #fef2f2; border: 1px solid #fecaca; color: #991b1b; display: block; }
    .box.info { background: #f8fafc; border: 1px solid #cbd5e1; color: #1e293b; display: block; }
    .foot { margin-top: 16px; text-align: center; font-size: 11px; color: #64748b; }
  </style>
  <script src="https://www.gstatic.com/firebasejs/10.14.1/firebase-app-compat.js"></script>
  <script src="https://www.gstatic.com/firebasejs/10.14.1/firebase-auth-compat.js"></script>
</head>
<body>
  <div class="card">
    <h1>Google Account Login</h1>
    <p class="sub">Universal WebUI for Network Engineer — আপনার Google অ্যাকাউন্ট দিয়ে লগইন করুন। সফল হলে অটোমেটিক Android অ্যাপে ফিরে যাবে।</p>

    <div id="statusBox" class="box"></div>

    <div id="loginActions">
      <button id="googleBtn" class="btn" type="button">
        <span>Continue with Google Account</span>
      </button>
    </div>

    <div id="doneActions" style="display:none;">
      <a id="returnLink" class="btn" href="#">Return to Android App</a>
      <button id="copyBtn" class="btn btn-outline" type="button">Copy Login Code (Fallback)</button>
      <button id="switchBtn" class="btn btn-outline" type="button">Use Another Google Account</button>
    </div>

    <div class="foot">Secured by Google Firebase · t.me/merafikul</div>
  </div>

  <script>
    (function () {
      var SESSION_NONCE = "__SESSION_NONCE__";
      var firebaseConfig = {
        apiKey: "__FIREBASE_API_KEY__",
        authDomain: "__FIREBASE_AUTH_DOMAIN__",
        projectId: "__FIREBASE_PROJECT_ID__",
        appId: "__FIREBASE_APP_ID__"
      };

      var statusBox = document.getElementById("statusBox");
      var loginActions = document.getElementById("loginActions");
      var doneActions = document.getElementById("doneActions");
      var googleBtn = document.getElementById("googleBtn");
      var returnLink = document.getElementById("returnLink");
      var copyBtn = document.getElementById("copyBtn");
      var switchBtn = document.getElementById("switchBtn");

      var latestCode = "";
      var finalizedUid = "";

      function showStatus(type, msg) {
        statusBox.className = "box " + type;
        statusBox.textContent = msg;
      }

      function encodeBase64UrlUtf8(str) {
        var bytes = new TextEncoder().encode(str);
        var bin = "";
        for (var i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
        return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
      }

      if (!window.firebase) {
        showStatus("err", "Firebase SDK load failed. Check internet connection and retry.");
        return;
      }

      firebase.initializeApp(firebaseConfig);
      var auth = firebase.auth();
      var provider = new firebase.auth.GoogleAuthProvider();
      provider.setCustomParameters({ prompt: "select_account" });

      function completeLoginForUser(user) {
        if (!user || finalizedUid === user.uid) return;
        finalizedUid = user.uid;
        showStatus("info", "Completing sign-in for " + (user.email || "Google Account") + "...");

        user.getIdToken(true).then(function (idToken) {
          var payloadObj = {
            nonce: SESSION_NONCE,
            uid: user.uid,
            email: user.email || "",
            name: user.displayName || user.email || "Network Engineer",
            photo: user.photoURL || "",
            token: idToken,
            refreshToken: user.refreshToken || "",
            ts: Date.now()
          };
          latestCode = encodeBase64UrlUtf8(JSON.stringify(payloadObj));
          var deepLink = "universalwebui://auth?payload=" + encodeURIComponent(latestCode);

          returnLink.href = deepLink;
          loginActions.style.display = "none";
          doneActions.style.display = "block";
          showStatus("ok", "Google Sign-In সফল হয়েছে (" + payloadObj.email + ")! Android অ্যাপে ফিরে যাচ্ছে...");

          // 1. Direct loopback POST to running Flutter app
          fetch("/complete", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(payloadObj)
          }).catch(function () {});

          // 2. Wake & return via universalwebui://auth deep link
          setTimeout(function () {
            window.location.href = deepLink;
          }, 250);
        }).catch(function (err) {
          finalizedUid = "";
          showStatus("err", "Token error: " + (err && err.message ? err.message : String(err)));
        });
      }

      function triggerGoogleSignIn(forcePicker) {
        if (!forcePicker && auth.currentUser) {
          completeLoginForUser(auth.currentUser);
          return;
        }
        googleBtn.disabled = true;
        showStatus("info", "Opening Google Account picker...");
        auth.signInWithPopup(provider).then(function (res) {
          googleBtn.disabled = false;
          if (res && res.user) {
            completeLoginForUser(res.user);
          }
        }).catch(function (err) {
          googleBtn.disabled = false;
          var code = err && err.code ? String(err.code) : "";
          if (code === "auth/popup-closed-by-user" || code === "auth/cancelled-popup-request") {
            showStatus("info", "Sign-in cancelled. Tap Continue with Google Account to try again.");
            return;
          }
          if (code === "auth/popup-blocked" || code === "auth/operation-not-supported-in-this-environment") {
            showStatus("info", "Redirecting to Google Sign-In...");
            auth.signInWithRedirect(provider).catch(function (re) {
              showStatus("err", "Redirect error: " + (re && re.message ? re.message : String(re)));
            });
            return;
          }
          showStatus("err", "Google Sign-In error (" + code + "): " + (err && err.message ? err.message : String(err)));
        });
      }

      googleBtn.addEventListener("click", function () { triggerGoogleSignIn(false); });

      copyBtn.addEventListener("click", function () {
        if (!latestCode) return;
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(latestCode).then(function () {
            copyBtn.textContent = "Login Code Copied — Paste in App";
          }).catch(function () {});
        }
      });

      switchBtn.addEventListener("click", function () {
        finalizedUid = "";
        doneActions.style.display = "none";
        loginActions.style.display = "block";
        auth.signOut().finally(function () {
          triggerGoogleSignIn(true);
        });
      });

      // Handle return from signInWithRedirect if fallback was used
      auth.getRedirectResult().then(function (res) {
        if (res && res.user) {
          completeLoginForUser(res.user);
        }
      }).catch(function (err) {
        if (err && err.message) {
          showStatus("err", "Redirect sign-in error: " + err.message);
        }
      });

      // If user already signed into Firebase on this browser, offer instant handoff
      auth.onAuthStateChanged(function (existingUser) {
        if (existingUser && !finalizedUid) {
          googleBtn.textContent = "Continue as " + (existingUser.email || "Google Account");
        }
      });
    })();
  </script>
</body>
</html>
''';

    return template
        .replaceAll('__SESSION_NONCE__', nonce)
        .replaceAll('__FIREBASE_API_KEY__', firebaseApiKey)
        .replaceAll('__FIREBASE_AUTH_DOMAIN__', firebaseAuthDomain)
        .replaceAll('__FIREBASE_PROJECT_ID__', firebaseProjectId)
        .replaceAll('__FIREBASE_APP_ID__', firebaseAppId);
  }
}
