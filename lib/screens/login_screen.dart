import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/auth_service.dart';

class LoginScreen extends StatefulWidget {
  final VoidCallback onSignedIn;

  const LoginScreen({super.key, required this.onSignedIn});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final AuthService _auth = AuthService();
  final TextEditingController _codeCtrl = TextEditingController();
  final TextEditingController _portalCtrl = TextEditingController();
  bool _busy = false;
  bool _showManualCode = false;
  String? _statusMessage;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _loadPortal();
  }

  Future<void> _loadPortal() async {
    final saved = await _auth.getCustomPortalUrl();
    if (mounted && saved.isNotEmpty) {
      _portalCtrl.text = saved;
    }
  }

  @override
  void dispose() {
    _codeCtrl.dispose();
    _portalCtrl.dispose();
    super.dispose();
  }

  Future<void> _handleGoogleSignIn({bool useDevPortal = false}) async {
    setState(() {
      _busy = true;
      _errorMessage = null;
      _statusMessage = 'Checking live Google Sign-In portal...';
    });
    try {
      final openedBase = await _auth.startGoogleLogin(useDevPortal: useDevPortal);
      if (mounted) {
        setState(() {
          _statusMessage =
              'Opened Google Sign-In ($openedBase) in Chrome. Complete login to return automatically, or copy the Login Code from the Web App Account menu.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = 'Could not launch browser: $e';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _saveCustomPortal() async {
    await _auth.setCustomPortalUrl(_portalCtrl.text.trim());
    if (mounted) {
      setState(() {
        _statusMessage = _portalCtrl.text.trim().isEmpty
            ? 'Reset to automatic live portal detection.'
            : 'Saved custom Portal URL: ${_portalCtrl.text.trim()}';
        _errorMessage = null;
      });
    }
  }

  Future<void> _handleManualCodeSubmit() async {
    final raw = _codeCtrl.text.trim();
    if (raw.isEmpty) {
      setState(() => _errorMessage = 'Paste the Login Code copied from browser first.');
      return;
    }
    setState(() {
      _busy = true;
      _errorMessage = null;
    });
    final user = await _auth.completeFromCallbackOrCode(raw);
    if (!mounted) return;
    if (user != null) {
      setState(() => _busy = false);
      widget.onSignedIn();
    } else {
      setState(() {
        _busy = false;
        _errorMessage = 'Invalid Login Code. Please sign in with Google in Web App and copy the full code.';
      });
    }
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text != null && data!.text!.trim().isNotEmpty) {
      _codeCtrl.text = data.text!.trim();
      await _handleManualCodeSubmit();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Brand Header
              Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFCBD5E1)),
                    ),
                    child: const Icon(Icons.hub_outlined, color: Colors.black, size: 22),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Universal WebUI for Network Engineer',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: Colors.black,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 28),

              const Text(
                'Unified Web Interface · Multi-Vendor OLT, Router & Switch WebUI',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF64748B),
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                'Universal WebUI for Network Engineer',
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  color: Colors.black,
                  height: 1.15,
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Sign in with your Google Account to access your private Multi-Vendor OLT, Router & Switch workspace, synced VPN profiles, and CLI Notepad.',
                style: TextStyle(
                  fontSize: 14,
                  color: Color(0xFF475569),
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 24),

              if (_statusMessage != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFECFDF5),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFFA7F3D0)),
                  ),
                  child: Text(
                    _statusMessage!,
                    style: const TextStyle(fontSize: 12, color: Color(0xFF065F46), fontWeight: FontWeight.w600),
                  ),
                ),

              if (_errorMessage != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF2F2),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFFFECACA)),
                  ),
                  child: Text(
                    _errorMessage!,
                    style: const TextStyle(fontSize: 12, color: Color(0xFF991B1B), fontWeight: FontWeight.w600),
                  ),
                ),

              // Primary Google Login CTA
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton.icon(
                  onPressed: _busy ? null : () => _handleGoogleSignIn(),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.black,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    elevation: 0,
                  ),
                  icon: _busy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.login, size: 20),
                  label: Text(
                    _busy ? 'Opening Google Login...' : 'Login with Google Account',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(height: 10),

              // Telegram Link Button
              SizedBox(
                width: double.infinity,
                height: 46,
                child: OutlinedButton.icon(
                  onPressed: () => _auth.openExternalUrl('https://t.me/merafikul'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.black,
                    side: const BorderSide(color: Color(0xFFCBD5E1)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  icon: const Icon(Icons.send_outlined, size: 17),
                  label: const Text(
                    't.me/merafikul',
                    style: TextStyle(fontFamily: 'monospace', fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(height: 14),

              // Trust Strip
              const Row(
                children: [
                  Icon(Icons.verified_user_outlined, size: 16, color: Color(0xFF047857)),
                  SizedBox(width: 6),
                  Text(
                    'Secured by Google Firebase',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF1E293B)),
                  ),
                ],
              ),
              const SizedBox(height: 18),

              // Fallback Manual Login Code & Custom Portal URL
              InkWell(
                onTap: () => setState(() => _showManualCode = !_showManualCode),
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    children: [
                      Icon(
                        _showManualCode ? Icons.expand_less : Icons.expand_more,
                        size: 18,
                        color: const Color(0xFF475569),
                      ),
                      const SizedBox(width: 4),
                      const Expanded(
                        child: Text(
                          'Login Code পেস্ট করুন / Custom Portal URL সেট করুন',
                          style: TextStyle(fontSize: 12, color: Color(0xFF475569), fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              if (_showManualCode) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _codeCtrl,
                  maxLines: 2,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                  decoration: InputDecoration(
                    hintText: 'Paste Login Code from Web App Account Menu...',
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _busy ? null : _pasteFromClipboard,
                        icon: const Icon(Icons.content_paste, size: 16),
                        label: const Text('Paste & Sign In', style: TextStyle(fontSize: 12)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ElevatedButton(
                        onPressed: _busy ? null : _handleManualCodeSubmit,
                        style: ElevatedButton.styleFrom(backgroundColor: Colors.black, foregroundColor: Colors.white),
                        child: const Text('Verify Code', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _portalCtrl,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                        decoration: InputDecoration(
                          hintText: 'Optional custom Portal URL (https://...)',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _saveCustomPortal,
                      child: const Text('Save', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ],

              const SizedBox(height: 24),
              const Divider(color: Color(0xFFE2E8F0)),
              const SizedBox(height: 14),

              // Two clean architecture blocks matching PublicHomeScreen
              _infoCard(
                '01. Unified Web Interface',
                'Single sign-in workspace isolated per Google account and synced with your Cloud Firestore profiles.',
              ),
              const SizedBox(height: 10),
              _infoCard(
                '02. Multi-Vendor OLT, Router & Switch WebUI',
                'OLTs: Huawei · ZTE · BDCOM · VSOL · C-Data\nRouters: MikroTik · Cisco · Juniper · Palo Alto\nSwitches: Arista · Ruijie · TP-Link',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _infoCard(String title, String body) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: Colors.black),
          ),
          const SizedBox(height: 6),
          Text(
            body,
            style: const TextStyle(fontSize: 12, color: Color(0xFF475569), height: 1.45),
          ),
        ],
      ),
    );
  }
}
