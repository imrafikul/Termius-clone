import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'models/pptp_profile.dart';
import 'services/auth_service.dart';
import 'services/update_service.dart';
import 'widgets/update_dialog.dart';
import 'screens/login_screen.dart';
import 'screens/device_webui_screen.dart';
import 'screens/terminal_screen.dart';
import 'screens/command_notepad_screen.dart';
import 'screens/dashboard_screen.dart';
import 'screens/diagnostics_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.white,
      statusBarIconBrightness: Brightness.dark,
      systemNavigationBarColor: Colors.white,
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );
  runApp(const UniversalNetworkWebUiApp());
}

class UniversalNetworkWebUiApp extends StatelessWidget {
  const UniversalNetworkWebUiApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Universal WebUI for Network Engineer',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.light,
      theme: ThemeData(
        brightness: Brightness.light,
        scaffoldBackgroundColor: Colors.white,
        primaryColor: Colors.black,
        colorScheme: const ColorScheme.light(
          primary: Colors.black,
          secondary: Color(0xFF0F172A),
          surface: Colors.white,
          error: Color(0xFFDC2626),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.white,
          foregroundColor: Colors.black,
          elevation: 0,
          iconTheme: IconThemeData(color: Colors.black),
          titleTextStyle: TextStyle(
            color: Colors.black,
            fontSize: 17,
            fontWeight: FontWeight.w800,
          ),
        ),
        fontFamily: 'Roboto',
      ),
      home: const AuthGate(),
    );
  }
}

class AuthGate extends StatefulWidget {
  const AuthGate({super.key});

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  final AuthService _auth = AuthService();
  final UpdateService _updater = UpdateService();
  AppUser? _user;
  bool _checking = true;
  bool _autoUpdateChecked = false;
  StreamSubscription<AppUser?>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = _auth.userStream.listen((u) {
      if (mounted) {
        setState(() {
          _user = u;
          _checking = false;
        });
      }
    });
    _bootAuth();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkAutoUpdate();
    });
  }

  Future<void> _bootAuth() async {
    final user = await _auth.initialize();
    if (mounted) {
      setState(() {
        _user = user;
        _checking = false;
      });
    }
  }

  Future<void> _checkAutoUpdate() async {
    if (_autoUpdateChecked) return;
    _autoUpdateChecked = true;
    await Future<void>.delayed(const Duration(milliseconds: 900));
    if (!mounted) return;
    final update = await _updater.checkForUpdate();
    if (mounted && update != null) {
      await showAppUpdateDialog(context, update);
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_checking) {
      return const Scaffold(
        backgroundColor: Colors.white,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(color: Colors.black, strokeWidth: 2.5),
              SizedBox(height: 12),
              Text(
                'Checking Google Session...',
                style: TextStyle(fontSize: 13, color: Colors.black54, fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
      );
    }

    if (_user == null) {
      return LoginScreen(
        onSignedIn: () {
          setState(() => _user = _auth.currentUser);
        },
      );
    }

    return UniversalAppShell(
      user: _user!,
      onLogout: () async {
        await _auth.signOut();
      },
    );
  }
}

class UniversalAppShell extends StatefulWidget {
  final AppUser user;
  final Future<void> Function() onLogout;

  const UniversalAppShell({
    super.key,
    required this.user,
    required this.onLogout,
  });

  @override
  State<UniversalAppShell> createState() => _UniversalAppShellState();
}

class _UniversalAppShellState extends State<UniversalAppShell> {
  int _tabIndex = 0;
  bool _syncing = false;
  bool _checkingUpdate = false;

  late final PPTPProfile _defaultProfile = PPTPProfile(
    id: 'default_noc',
    ispName: 'Core Router / OLT',
    host: '192.168.88.1',
    port: 1723,
    username: 'admin',
    password: '',
    targetSubnet: '192.168.88.0/24',
    routerIp: '192.168.88.1',
    sshPort: 22,
    winboxPort: 8291,
    webPort: 80,
    apiPort: 8728,
    mtu: 1400,
    mppeEnabled: true,
    createdAt: DateTime.now(),
  );

  Future<void> _syncNow() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    final count = await AuthService().syncProfilesFromFirestore();
    if (!mounted) return;
    setState(() => _syncing = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          count > 0
              ? 'Synced $count ISP profile(s) from your Google Cloud account'
              : 'Cloud check complete (no new profiles found)',
        ),
      ),
    );
  }

  Future<void> _checkForAppUpdate() async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    final updater = UpdateService();
    final update = await updater.checkForUpdate();
    final installed = await updater.getInstalledVersion();
    if (!mounted) return;
    setState(() => _checkingUpdate = false);
    if (update != null) {
      await showAppUpdateDialog(context, update);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'You are on the latest version${installed != null ? " (v${installed.versionName})" : ""}.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = <Widget>[
      DeviceWebUiScreen(
        onSaveToNotepad: (_, __, ___) {
          setState(() => _tabIndex = 2);
        },
      ),
      TerminalScreen(
        profile: _defaultProfile,
        initialProtocol: TerminalProtocol.telnet,
      ),
      const CommandNotepadScreen(),
      const DashboardScreen(),
      DiagnosticsScreen(profile: _defaultProfile),
    ];

    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            // Compact Signed-in Google Account Strip with Sync & Logout
            Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: const BoxDecoration(
                color: Colors.white,
                border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
              ),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 13,
                    backgroundColor: Colors.black,
                    child: Text(
                      widget.user.initials,
                      style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.user.email,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Colors.black87),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Check App Update',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                    icon: _checkingUpdate
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black),
                          )
                        : const Icon(Icons.system_update_alt_outlined, size: 19, color: Colors.black87),
                    onPressed: _checkForAppUpdate,
                  ),
                  IconButton(
                    tooltip: 'Sync Cloud Profiles',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                    icon: _syncing
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black),
                          )
                        : const Icon(Icons.cloud_sync_outlined, size: 19, color: Colors.black87),
                    onPressed: _syncNow,
                  ),
                  TextButton.icon(
                    onPressed: () => widget.onLogout(),
                    style: TextButton.styleFrom(
                      foregroundColor: const Color(0xFFDC2626),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.logout, size: 15),
                    label: const Text('Logout', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                  ),
                ],
              ),
            ),
            Expanded(
              child: IndexedStack(
                index: _tabIndex,
                children: pages,
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        backgroundColor: Colors.white,
        indicatorColor: const Color(0xFFE2E8F0),
        onDestinationSelected: (idx) => setState(() => _tabIndex = idx),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.public_outlined, color: Colors.black87),
            selectedIcon: Icon(Icons.public, color: Colors.black),
            label: 'WebUI',
          ),
          NavigationDestination(
            icon: Icon(Icons.terminal_outlined, color: Colors.black87),
            selectedIcon: Icon(Icons.terminal, color: Colors.black),
            label: 'Telnet/SSH',
          ),
          NavigationDestination(
            icon: Icon(Icons.description_outlined, color: Colors.black87),
            selectedIcon: Icon(Icons.description, color: Colors.black),
            label: 'Notepad',
          ),
          NavigationDestination(
            icon: Icon(Icons.vpn_lock_outlined, color: Colors.black87),
            selectedIcon: Icon(Icons.vpn_lock, color: Colors.black),
            label: 'VPN',
          ),
          NavigationDestination(
            icon: Icon(Icons.network_check_outlined, color: Colors.black87),
            selectedIcon: Icon(Icons.network_check, color: Colors.black),
            label: 'Ping/Scan',
          ),
        ],
      ),
    );
  }
}
