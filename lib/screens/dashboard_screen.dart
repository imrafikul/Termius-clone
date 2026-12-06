import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/pptp_profile.dart';
import '../services/auth_service.dart';
import '../services/storage_service.dart';
import '../services/vpn_service.dart';
import 'terminal_screen.dart';
import 'diagnostics_screen.dart';

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  final StorageService _storageService = StorageService();
  final VpnService _vpnService = VpnService();
  final AuthService _authService = AuthService();

  List<PPTPProfile> _profiles = [];
  String? _activeProfileId;
  VpnStatusEvent _vpnStatus = const VpnStatusEvent(
    state: VpnState.disconnected,
    message: 'Disconnected',
  );
  bool _isLoading = true;
  // Default to Native Android VPN + Full Tunnel (0.0.0.0/0) so mobile Public IP changes to MikroTik IP
  bool _useCloudRelay = false;
  bool _fullTunnel = true;
  String _selectedProtocol = 'pptp'; // 'pptp' (Auto), 'l2tp', 'sstp'
  String _relayServerUrl = AuthService.defaultRelayUrl;
  String? _publicIp;
  bool _checkingPublicIp = false;
  bool _publicIpFailed = false;

  @override
  void initState() {
    super.initState();
    _loadData();
    _listenVpn();
    _refreshPublicIp();
  }

  Future<void> _refreshPublicIp() async {
    if (_checkingPublicIp) return;
    if (mounted) {
      setState(() {
        _checkingPublicIp = true;
        _publicIpFailed = false;
      });
    }
    String? detected;
    const endpoints = <String>[
      'https://api.ipify.org',
      'https://icanhazip.com',
      'http://api.ipify.org',
    ];
    for (final ep in endpoints) {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
      try {
        final req = await client.getUrl(Uri.parse(ep));
        req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        final res = await req.close().timeout(const Duration(seconds: 7));
        if (res.statusCode == 200) {
          final text = (await res.transform(utf8.decoder).join()).trim();
          if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(text)) {
            detected = text;
            break;
          }
        }
      } catch (_) {
        // Try next endpoint
      } finally {
        client.close(force: true);
      }
    }
    if (!mounted) return;
    setState(() {
      _checkingPublicIp = false;
      if (detected != null) {
        _publicIp = detected;
        _publicIpFailed = false;
      } else {
        _publicIpFailed = true;
      }
    });
  }

  Future<void> _loadData() async {
    final profiles = await _storageService.getProfiles();
    final activeId = await _storageService.getActiveProfileId();
    final relayUrl = await _authService.getRelayServerUrl();
    if (!mounted) return;
    final resolvedActiveId = activeId ?? (profiles.isNotEmpty ? profiles.first.id : null);
    PPTPProfile? activeProf;
    if (resolvedActiveId != null) {
      for (final p in profiles) {
        if (p.id == resolvedActiveId) {
          activeProf = p;
          break;
        }
      }
    }
    setState(() {
      _profiles = profiles;
      _activeProfileId = resolvedActiveId;
      if (activeProf != null) {
        _selectedProtocol = activeProf.protocol;
      }
      _relayServerUrl = relayUrl;
      _isLoading = false;
    });
  }

  void _listenVpn() {
    _vpnService.statusStream.listen((status) {
      final prevState = _vpnStatus.state;
      if (mounted) {
        setState(() {
          _vpnStatus = status;
        });
        if (status.state == VpnState.connected && prevState != VpnState.connected) {
          Future<void>.delayed(const Duration(milliseconds: 1500), () {
            if (mounted) _refreshPublicIp();
          });
        } else if (status.state == VpnState.disconnected && prevState == VpnState.connected) {
          Future<void>.delayed(const Duration(milliseconds: 1200), () {
            if (mounted) _refreshPublicIp();
          });
        }
      }
    });
  }

  PPTPProfile? get _activeProfile {
    try {
      return _profiles.firstWhere((p) => p.id == _activeProfileId);
    } catch (_) {
      return _profiles.isNotEmpty ? _profiles.first : null;
    }
  }

  Future<void> _toggleVpn(PPTPProfile profile) async {
    if (_vpnStatus.state == VpnState.connected ||
        _vpnStatus.state == VpnState.connecting ||
        _vpnStatus.state == VpnState.authenticating) {
      if (_useCloudRelay) {
        await _authService.disconnectViaCloudRelay(customServerUrl: _relayServerUrl);
        if (mounted) {
          setState(() {
            _vpnStatus = const VpnStatusEvent(
              state: VpnState.disconnected,
              message: 'VPS Relay VPN Disconnected',
            );
          });
        }
      } else {
        await _vpnService.disconnect();
      }
    } else {
      await _storageService.setActiveProfileId(profile.id);
      setState(() {
        _activeProfileId = profile.id;
      });
      if (_useCloudRelay) {
        setState(() {
          _vpnStatus = VpnStatusEvent(
            state: VpnState.connecting,
            message:
                'Dialing ${_selectedProtocol.toUpperCase()} ${profile.host}:${profile.port} via VPS Relay...',
          );
        });
        final res = await _authService.connectViaCloudRelay(
          profile,
          customServerUrl: _relayServerUrl,
          overrideProtocol: _selectedProtocol,
        );
        if (!mounted) return;
        setState(() {
          if (res.connected || res.gatewayReady) {
            _vpnStatus = VpnStatusEvent(
              state: VpnState.connected,
              message: res.message,
              assignedIp: res.assignedIp,
              gatewayIp: profile.host,
            );
          } else {
            _vpnStatus = VpnStatusEvent(
              state: VpnState.error,
              message: res.message,
              error: res.error,
            );
          }
        });
      } else {
        await _vpnService.connect(
          profile,
          overrideProtocol: _selectedProtocol,
          fullTunnel: _fullTunnel,
        );
      }
    }
  }

  void _editRelayServerDialog() {
    final ctrl = TextEditingController(text: _relayServerUrl);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF0F172A),
        title: const Text(
          'VPS / Cloud Relay Server URL',
          style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
        ),
        content: TextField(
          controller: ctrl,
          style: const TextStyle(color: Colors.white, fontFamily: 'monospace', fontSize: 12),
          decoration: _inputDecoration('Server Base URL', 'https://your-vps-or-webui-url'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.cyanAccent, foregroundColor: Colors.black),
            onPressed: () async {
              await _authService.setRelayServerUrl(ctrl.text);
              final updated = await _authService.getRelayServerUrl();
              if (mounted) setState(() => _relayServerUrl = updated);
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  void _showAddEditProfileDialog([PPTPProfile? existing]) {
    final formKey = GlobalKey<FormState>();
    final nameCtrl = TextEditingController(text: existing?.ispName ?? '');
    final hostCtrl = TextEditingController(text: existing?.host ?? '');
    final portCtrl = TextEditingController(text: (existing?.port ?? 1723).toString());
    final userCtrl = TextEditingController(text: existing?.username ?? '');
    final passCtrl = TextEditingController(text: existing?.password ?? '');
    final subnetCtrl = TextEditingController(text: existing?.targetSubnet ?? '192.168.88.0/24');
    final routerIpCtrl = TextEditingController(text: existing?.routerIp ?? '192.168.88.1');
    final sshPortCtrl = TextEditingController(text: (existing?.sshPort ?? 22).toString());
    final winboxPortCtrl = TextEditingController(text: (existing?.winboxPort ?? 8291).toString());
    String proto = existing?.protocol ?? 'pptp';
    bool mppe = existing?.mppeEnabled ?? true;
    bool obscurePass = true;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF0F172A),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            return Padding(
              padding: EdgeInsets.only(
                top: 24,
                left: 20,
                right: 20,
                bottom: MediaQuery.of(context).viewInsets.bottom + 24,
              ),
              child: Form(
                key: formKey,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            existing == null ? 'Add ISP VPN Profile' : 'Edit VPN Profile',
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close, color: Colors.white70),
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      // Protocol Selector
                      Row(
                        children: [
                          for (final item in const [
                            ('pptp', 'PPTP Auto', 1723),
                            ('l2tp', 'L2TP', 1701),
                            ('sstp', 'SSTP', 443),
                          ])
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 3),
                                child: ChoiceChip(
                                  label: Text(item.$2, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                                  selected: proto == item.$1,
                                  selectedColor: Colors.cyanAccent,
                                  backgroundColor: const Color(0xFF1E293B),
                                  labelStyle: TextStyle(color: proto == item.$1 ? Colors.black : Colors.white70),
                                  onSelected: (_) {
                                    setModalState(() {
                                      proto = item.$1;
                                      portCtrl.text = item.$3.toString();
                                    });
                                  },
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: nameCtrl,
                        style: const TextStyle(color: Colors.white),
                        decoration: _inputDecoration('ISP / Site Name', 'e.g. North POP · CCR2004'),
                        validator: (v) => v == null || v.isEmpty ? 'Name required' : null,
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextFormField(
                              controller: hostCtrl,
                              style: const TextStyle(color: Colors.white),
                              decoration: _inputDecoration('MikroTik Public IP / Host', '103.45.89.12'),
                              validator: (v) => v == null || v.isEmpty ? 'Host required' : null,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 1,
                            child: TextFormField(
                              controller: portCtrl,
                              keyboardType: TextInputType.number,
                              style: const TextStyle(color: Colors.white),
                              decoration: _inputDecoration('Port', '1723'),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextFormField(
                              controller: userCtrl,
                              style: const TextStyle(color: Colors.white),
                              decoration: _inputDecoration('PPP Username', 'vpnuser'),
                              validator: (v) => v == null || v.isEmpty ? 'User required' : null,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextFormField(
                              controller: passCtrl,
                              obscureText: obscurePass,
                              style: const TextStyle(color: Colors.white),
                              decoration: _inputDecoration('PPP Password', '••••••••').copyWith(
                                suffixIcon: IconButton(
                                  icon: Icon(
                                    obscurePass ? Icons.visibility_off : Icons.visibility,
                                    color: Colors.white54,
                                    size: 18,
                                  ),
                                  onPressed: () => setModalState(() => obscurePass = !obscurePass),
                                ),
                              ),
                              validator: (v) => v == null || v.isEmpty ? 'Password required' : null,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: subnetCtrl,
                        style: const TextStyle(color: Colors.white, fontFamily: 'monospace'),
                        decoration: _inputDecoration('Target Subnets (CIDRs or 0.0.0.0/0)', '192.168.88.0/24 or 0.0.0.0/0'),
                        validator: (v) => v == null || v.trim().isEmpty ? 'Subnet required' : null,
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            flex: 2,
                            child: TextFormField(
                              controller: routerIpCtrl,
                              style: const TextStyle(color: Colors.white, fontFamily: 'monospace'),
                              decoration: _inputDecoration('Router LAN IP', '192.168.88.1'),
                              validator: (v) => v == null || v.isEmpty ? 'LAN IP required' : null,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 1,
                            child: TextFormField(
                              controller: sshPortCtrl,
                              keyboardType: TextInputType.number,
                              style: const TextStyle(color: Colors.white),
                              decoration: _inputDecoration('SSH', '22'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 1,
                            child: TextFormField(
                              controller: winboxPortCtrl,
                              keyboardType: TextInputType.number,
                              style: const TextStyle(color: Colors.white),
                              decoration: _inputDecoration('Winbox', '8291'),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'MPPE 128-bit Encryption',
                            style: TextStyle(color: Colors.white, fontSize: 14),
                          ),
                          Switch(
                            value: mppe,
                            activeColor: Colors.cyanAccent,
                            onChanged: (val) => setModalState(() => mppe = val),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        height: 48,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.cyanAccent,
                            foregroundColor: const Color(0xFF0F172A),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          onPressed: () async {
                            if (!formKey.currentState!.validate()) return;
                            final newProfile = PPTPProfile(
                              id: existing?.id ?? 'prof_${DateTime.now().millisecondsSinceEpoch}',
                              ispName: nameCtrl.text.trim(),
                              protocol: proto,
                              host: hostCtrl.text.trim(),
                              port: int.tryParse(portCtrl.text) ?? 1723,
                              username: userCtrl.text.trim(),
                              password: passCtrl.text.trim(),
                              targetSubnet: subnetCtrl.text.trim(),
                              routerIp: routerIpCtrl.text.trim(),
                              sshPort: int.tryParse(sshPortCtrl.text) ?? 22,
                              winboxPort: int.tryParse(winboxPortCtrl.text) ?? 8291,
                              mppeEnabled: mppe,
                              createdAt: existing?.createdAt ?? DateTime.now(),
                            );
                            await _storageService.upsertProfile(newProfile);
                            await _loadData();
                            if (mounted) Navigator.pop(ctx);
                          },
                          child: Text(
                            existing == null ? 'Save Profile' : 'Update Profile',
                            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  InputDecoration _inputDecoration(String label, String hint) {
    return InputDecoration(
      labelText: label,
      labelStyle: const TextStyle(color: Colors.white60, fontSize: 13),
      hintText: hint,
      hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
      filled: true,
      fillColor: const Color(0xFF1E293B),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Color(0xFF334155)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: Colors.cyanAccent),
      ),
    );
  }

  Color _getStatusColor() {
    switch (_vpnStatus.state) {
      case VpnState.connected:
        return const Color(0xFF10B981);
      case VpnState.connecting:
      case VpnState.authenticating:
        return const Color(0xFFF59E0B);
      case VpnState.error:
        return const Color(0xFFEF4444);
      default:
        return const Color(0xFF64748B);
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = _activeProfile;
    final isConnected = _vpnStatus.state == VpnState.connected;
    final isPending = _vpnStatus.state == VpnState.connecting ||
        _vpnStatus.state == VpnState.authenticating;
    final hasMikrotikHint = (_vpnStatus.error ?? '').contains('l2tp-server');

    return Scaffold(
      backgroundColor: const Color(0xFF0B0F19),
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F172A),
        elevation: 0,
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: Colors.cyanAccent.withOpacity(0.15),
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Icon(Icons.hub_outlined, color: Colors.cyanAccent, size: 20),
            ),
            const SizedBox(width: 10),
            const Text(
              'VPN Manager',
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18, color: Colors.white),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.cloud_download_outlined, color: Colors.white70),
            tooltip: 'Sync Cloud Profiles',
            onPressed: () async {
              final count = await _authService.syncProfilesFromFirestore();
              await _loadData();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      count > 0 ? 'Synced $count profile(s) from Cloud' : 'Profiles up to date',
                    ),
                  ),
                );
              }
            },
          ),
          IconButton(
            icon: const Icon(Icons.add_circle_outline, color: Colors.cyanAccent),
            tooltip: 'Add Profile',
            onPressed: () => _showAddEditProfileDialog(),
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator(color: Colors.cyanAccent))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                // Active Connection Card
                Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: const Color(0xFF111827),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: isConnected ? const Color(0xFF10B981) : const Color(0xFF1F2937),
                      width: isConnected ? 1.5 : 1,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 10,
                                height: 10,
                                decoration: BoxDecoration(
                                  color: _getStatusColor(),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _vpnStatus.state.name.toUpperCase(),
                                style: TextStyle(
                                  color: _getStatusColor(),
                                  fontWeight: FontWeight.w700,
                                  fontSize: 13,
                                  letterSpacing: 0.8,
                                ),
                              ),
                            ],
                          ),
                          Text(
                            isConnected
                                ? (_vpnStatus.assignedIp != null
                                    ? 'IP ${_vpnStatus.assignedIp}'
                                    : 'tun0 active')
                                : 'idle',
                            style: TextStyle(
                              color: isConnected ? const Color(0xFF34D399) : Colors.white38,
                              fontFamily: 'monospace',
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        active?.ispName ?? 'No Profile Selected',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Host: ${active?.host ?? "—"} · User: ${active?.username ?? "—"}',
                        style: const TextStyle(color: Colors.white60, fontSize: 13),
                      ),
                      const SizedBox(height: 12),

                      // Protocol Selector Chips (PPTP Auto / L2TP / SSTP)
                      Row(
                        children: [
                          for (final item in const [
                            ('pptp', 'PPTP Auto'),
                            ('l2tp', 'L2TP (1701)'),
                            ('sstp', 'SSTP (443)'),
                          ])
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 2),
                                child: ChoiceChip(
                                  label: Text(
                                    item.$2,
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                                  ),
                                  selected: _selectedProtocol == item.$1,
                                  selectedColor: Colors.cyanAccent,
                                  backgroundColor: const Color(0xFF1E293B),
                                  labelStyle: TextStyle(
                                    color: _selectedProtocol == item.$1 ? Colors.black : Colors.white70,
                                  ),
                                  onSelected: isConnected || isPending
                                      ? null
                                      : (_) => setState(() => _selectedProtocol = item.$1),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),

                      // Engine Mode Switcher (Native Android VPN vs VPS Relay)
                      Row(
                        children: [
                          Expanded(
                            child: ChoiceChip(
                              label: const Text(
                                'Native Android VPN',
                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                              ),
                              selected: !_useCloudRelay,
                              selectedColor: const Color(0xFF10B981),
                              backgroundColor: const Color(0xFF1E293B),
                              labelStyle: TextStyle(color: !_useCloudRelay ? Colors.black : Colors.white70),
                              onSelected: isConnected || isPending
                                  ? null
                                  : (_) => setState(() => _useCloudRelay = false),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ChoiceChip(
                              label: const Text(
                                'VPS PPTP Relay',
                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                              ),
                              selected: _useCloudRelay,
                              selectedColor: Colors.amberAccent,
                              backgroundColor: const Color(0xFF1E293B),
                              labelStyle: TextStyle(color: _useCloudRelay ? Colors.black : Colors.white70),
                              onSelected: isConnected || isPending
                                  ? null
                                  : (_) => setState(() => _useCloudRelay = true),
                            ),
                          ),
                        ],
                      ),

                      if (_useCloudRelay) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'VPS: $_relayServerUrl',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white54, fontFamily: 'monospace', fontSize: 10),
                              ),
                            ),
                            TextButton(
                              onPressed: _editRelayServerDialog,
                              style: TextButton.styleFrom(
                                foregroundColor: Colors.cyanAccent,
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              child: const Text('Edit VPS', style: TextStyle(fontSize: 11)),
                            ),
                          ],
                        ),
                      ] else ...[
                        const SizedBox(height: 6),
                        Text(
                          _selectedProtocol == 'pptp'
                              ? 'PPTP Auto verifies TCP 1723 and builds a real Android tun0 tunnel via SSTP/L2TP using the same MikroTik PPP credentials.'
                              : 'Direct pure-Kotlin full-duplex ${_selectedProtocol.toUpperCase()} Android tun0 tunnel (PAP/CHAP/MS-CHAPv2 + IPCP).',
                          style: const TextStyle(color: Colors.white54, fontSize: 10),
                        ),
                      ],

                      const SizedBox(height: 8),
                      // Routing Mode Switcher (Full Tunnel -> Change Public IP vs Split LAN Only)
                      if (!_useCloudRelay) ...[
                        Row(
                          children: [
                            Expanded(
                              child: ChoiceChip(
                                label: const Text(
                                  'Full Tunnel (Change IP)',
                                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                                ),
                                selected: _fullTunnel,
                                selectedColor: const Color(0xFF38BDF8),
                                backgroundColor: const Color(0xFF1E293B),
                                labelStyle: TextStyle(
                                  color: _fullTunnel ? Colors.black : Colors.white70,
                                ),
                                onSelected: isConnected || isPending
                                    ? null
                                    : (_) => setState(() => _fullTunnel = true),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: ChoiceChip(
                                label: const Text(
                                  'Split LAN Only',
                                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                                ),
                                selected: !_fullTunnel,
                                selectedColor: Colors.white,
                                backgroundColor: const Color(0xFF1E293B),
                                labelStyle: TextStyle(
                                  color: !_fullTunnel ? Colors.black : Colors.white70,
                                ),
                                onSelected: isConnected || isPending
                                    ? null
                                    : (_) => setState(() => _fullTunnel = false),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                      ],

                      // Live Mobile Public IP Bar
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0F172A),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: isConnected && _fullTunnel
                                ? const Color(0xFF10B981)
                                : const Color(0xFF334155),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  Icons.public,
                                  size: 16,
                                  color: isConnected && _fullTunnel
                                      ? const Color(0xFF34D399)
                                      : Colors.cyanAccent,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _checkingPublicIp
                                        ? 'Checking Mobile Public IP...'
                                        : (_publicIpFailed
                                            ? 'Public IP unreachable (Check MikroTik NAT)'
                                            : 'Mobile Public IP: ${_publicIp ?? "Unknown"}'),
                                    style: TextStyle(
                                      color: _publicIpFailed
                                          ? Colors.amberAccent
                                          : (isConnected && _fullTunnel
                                              ? const Color(0xFF34D399)
                                              : Colors.white),
                                      fontFamily: 'monospace',
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Refresh Public IP',
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                  icon: _checkingPublicIp
                                      ? const SizedBox(
                                          width: 13,
                                          height: 13,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: Colors.cyanAccent,
                                          ),
                                        )
                                      : const Icon(Icons.refresh, size: 16, color: Colors.white70),
                                  onPressed: _refreshPublicIp,
                                ),
                              ],
                            ),
                            if (isConnected) ...[
                              const SizedBox(height: 4),
                              Text(
                                'Tunnel Traffic: TX ${_vpnStatus.txPackets} pkts · RX ${_vpnStatus.rxPackets} pkts',
                                style: const TextStyle(
                                  color: Colors.white60,
                                  fontFamily: 'monospace',
                                  fontSize: 10.5,
                                ),
                              ),
                            ],
                            if (isConnected && _fullTunnel && _publicIpFailed) ...[
                              const SizedBox(height: 6),
                              const Text(
                                'VPN কানেক্ট হয়েছে, কিন্তু MikroTik-এ VPN IP-এর জন্য NAT/Forward না থাকায় ইন্টারনেট পাচ্ছে না। নিচের কমান্ড MikroTik Terminal-এ দিন:',
                                style: TextStyle(color: Colors.amberAccent, fontSize: 10.5, height: 1.35),
                              ),
                              const SizedBox(height: 6),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.amberAccent,
                                  side: const BorderSide(color: Colors.amberAccent),
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                  minimumSize: Size.zero,
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                ),
                                icon: const Icon(Icons.copy, size: 13),
                                label: const Text(
                                  'Copy MikroTik Internet NAT Fix CLI',
                                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700),
                                ),
                                onPressed: () {
                                  final ip = _vpnStatus.assignedIp ?? '';
                                  final parts = ip.split('.');
                                  final subnet = parts.length == 4
                                      ? '${parts[0]}.${parts[1]}.${parts[2]}.0/24'
                                      : '0.0.0.0/0';
                                  final cli =
                                      '/ip firewall nat add chain=srcnat src-address=$subnet action=masquerade place-before=0 comment="VPN-Mobile-Internet"\n'
                                      '/ip firewall filter add chain=forward src-address=$subnet action=accept place-before=0 comment="Allow-VPN-Mobile"\n'
                                      '/ip firewall filter add chain=forward dst-address=$subnet connection-state=established,related action=accept place-before=0 comment="Allow-VPN-Return"';
                                  Clipboard.setData(ClipboardData(text: cli));
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Copied MikroTik NAT + Forward CLI! Paste into MikroTik Terminal.'),
                                    ),
                                  );
                                },
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),

                      // Route Summary
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1E293B),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.alt_route, size: 16, color: Colors.cyanAccent),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                isConnected && _vpnStatus.activeRoutes.isNotEmpty
                                    ? 'Active Routes: ${_vpnStatus.activeRoutes.join(", ")}'
                                    : (_fullTunnel && !_useCloudRelay
                                        ? 'Route: 0.0.0.0/0 (All Internet via VPN)'
                                        : 'Route: ${active?.targetSubnet ?? "None"}'),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),

                      if (_vpnStatus.message.isNotEmpty || _vpnStatus.error != null) ...[
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: _vpnStatus.state == VpnState.error
                                ? const Color(0xFF450A0A)
                                : const Color(0xFF0F172A),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: _vpnStatus.state == VpnState.error
                                  ? const Color(0xFFEF4444)
                                  : const Color(0xFF334155),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _vpnStatus.error != null && _vpnStatus.error!.isNotEmpty
                                    ? '${_vpnStatus.message}\n${_vpnStatus.error}'
                                    : _vpnStatus.message,
                                style: TextStyle(
                                  color: _vpnStatus.state == VpnState.error
                                      ? Colors.redAccent
                                      : Colors.white70,
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                ),
                              ),
                              if (hasMikrotikHint) ...[
                                const SizedBox(height: 8),
                                OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.cyanAccent,
                                    side: const BorderSide(color: Colors.cyanAccent),
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                    minimumSize: Size.zero,
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  icon: const Icon(Icons.copy, size: 14),
                                  label: const Text(
                                    'Copy MikroTik L2TP/SSTP Enable CLI',
                                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                                  ),
                                  onPressed: () {
                                    Clipboard.setData(const ClipboardData(
                                      text:
                                          '/interface l2tp-server server set enabled=yes use-ipsec=no\n/interface sstp-server server set enabled=yes',
                                    ));
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text('Copied MikroTik CLI! Paste into MikroTik Terminal.'),
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),

                      // Connect / Disconnect Button
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: isConnected
                                    ? const Color(0xFFDC2626)
                                    : (isPending ? const Color(0xFF475569) : Colors.cyanAccent),
                                foregroundColor: isConnected
                                    ? Colors.white
                                    : (isPending ? Colors.white70 : const Color(0xFF0F172A)),
                                padding: const EdgeInsets.symmetric(vertical: 14),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                              ),
                              icon: isPending
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                    )
                                  : Icon(isConnected ? Icons.power_settings_new : Icons.play_arrow),
                              label: Text(
                                isConnected
                                    ? 'Disconnect VPN'
                                    : (isPending
                                        ? 'Connecting...'
                                        : 'Connect ${_selectedProtocol.toUpperCase()}'),
                                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                              ),
                              onPressed: active == null ? null : () => _toggleVpn(active),
                            ),
                          ),
                        ],
                      ),
                      if (active != null) ...[
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.purpleAccent,
                                  side: const BorderSide(color: Color(0xFF334155)),
                                  padding: const EdgeInsets.symmetric(vertical: 10),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                icon: const Icon(Icons.terminal, size: 18),
                                label: const Text('Telnet / SSH', style: TextStyle(fontSize: 12)),
                                onPressed: () {
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => TerminalScreen(
                                        profile: active,
                                        initialProtocol: TerminalProtocol.telnet,
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.white70,
                                  side: const BorderSide(color: Color(0xFF334155)),
                                  padding: const EdgeInsets.symmetric(vertical: 10),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                icon: const Icon(Icons.network_check, size: 18),
                                label: const Text('Diagnostics', style: TextStyle(fontSize: 12)),
                                onPressed: () {
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => DiagnosticsScreen(profile: active),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                const Text(
                  'Saved ISP Profiles',
                  style: TextStyle(
                    color: Colors.white70,
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                    letterSpacing: 0.5,
                  ),
                ),
                const SizedBox(height: 10),
                ..._profiles.map((profile) {
                  final isCurrentActive = profile.id == _activeProfileId;
                  return Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF111827),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: isCurrentActive ? Colors.cyanAccent.withOpacity(0.5) : const Color(0xFF1F2937),
                      ),
                    ),
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                      title: Text(
                        '${profile.ispName}  [${profile.protocol.toUpperCase()}]',
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14),
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 4),
                          Text(
                            'Host: ${profile.host}:${profile.port} · User: ${profile.username}',
                            style: const TextStyle(color: Colors.white60, fontSize: 12),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Subnet: ${profile.targetSubnet}',
                            style: const TextStyle(color: Colors.cyanAccent, fontFamily: 'monospace', fontSize: 11),
                          ),
                        ],
                      ),
                      trailing: PopupMenuButton<String>(
                        icon: const Icon(Icons.more_vert, color: Colors.white54),
                        color: const Color(0xFF1E293B),
                        onSelected: (val) async {
                          if (val == 'select') {
                            await _storageService.setActiveProfileId(profile.id);
                            setState(() {
                              _activeProfileId = profile.id;
                              _selectedProtocol = profile.protocol;
                            });
                          } else if (val == 'edit') {
                            _showAddEditProfileDialog(profile);
                          } else if (val == 'delete') {
                            await _storageService.deleteProfile(profile.id);
                            await _loadData();
                          } else if (val == 'terminal') {
                            Navigator.push(
                              context,
                              MaterialPageRoute(builder: (_) => TerminalScreen(profile: profile)),
                            );
                          } else if (val == 'diag') {
                            Navigator.push(
                              context,
                              MaterialPageRoute(builder: (_) => DiagnosticsScreen(profile: profile)),
                            );
                          }
                        },
                        itemBuilder: (ctx) => [
                          const PopupMenuItem(value: 'select', child: Text('Set as Active', style: TextStyle(color: Colors.white))),
                          const PopupMenuItem(value: 'terminal', child: Text('Open Terminal', style: TextStyle(color: Colors.white))),
                          const PopupMenuItem(value: 'diag', child: Text('Run Diagnostics', style: TextStyle(color: Colors.white))),
                          const PopupMenuItem(value: 'edit', child: Text('Edit Profile', style: TextStyle(color: Colors.white))),
                          const PopupMenuItem(value: 'delete', child: Text('Delete Profile', style: TextStyle(color: Colors.redAccent))),
                        ],
                      ),
                      onTap: () async {
                        await _storageService.setActiveProfileId(profile.id);
                        setState(() {
                          _activeProfileId = profile.id;
                          _selectedProtocol = profile.protocol;
                        });
                      },
                    ),
                  );
                }),
              ],
            ),
    );
  }
}
