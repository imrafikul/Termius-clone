import 'package:flutter/material.dart';
import '../services/update_service.dart';

Future<void> showAppUpdateDialog(
  BuildContext context,
  AppUpdateInfo updateInfo,
) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _AppUpdateDialog(updateInfo: updateInfo),
  );
}

class _AppUpdateDialog extends StatefulWidget {
  final AppUpdateInfo updateInfo;

  const _AppUpdateDialog({required this.updateInfo});

  @override
  State<_AppUpdateDialog> createState() => _AppUpdateDialogState();
}

class _AppUpdateDialogState extends State<_AppUpdateDialog> {
  final UpdateService _updater = UpdateService();

  bool _downloading = false;
  bool _needsInstallPermission = false;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String? _downloadedPath;
  String? _error;

  double? get _progress {
    if (!_downloading) return null;
    if (_totalBytes <= 0) return null;
    final ratio = _receivedBytes / _totalBytes;
    return ratio.clamp(0.0, 1.0);
  }

  String _formatMb(int bytes) {
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  Future<void> _startDownloadAndInstall() async {
    if (_downloading) return;

    // If APK was already downloaded and user just granted Unknown Sources permission, install directly
    if (_downloadedPath != null) {
      await _triggerInstall(_downloadedPath!);
      return;
    }

    setState(() {
      _downloading = true;
      _needsInstallPermission = false;
      _error = null;
      _receivedBytes = 0;
      _totalBytes = widget.updateInfo.apkSizeBytes;
    });

    try {
      final path = await _updater.downloadApk(
        widget.updateInfo,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _receivedBytes = received;
            if (total > 0) _totalBytes = total;
          });
        },
      );

      if (!mounted) return;
      setState(() {
        _downloading = false;
        _downloadedPath = path;
      });

      await _triggerInstall(path);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = 'Update download failed: $e';
      });
    }
  }

  Future<void> _triggerInstall(String path) async {
    try {
      final status = await _updater.installDownloadedApk(path);
      if (!mounted) return;
      if (status == 'PERMISSION_REQUIRED') {
        setState(() {
          _needsInstallPermission = true;
          _error = null;
        });
      } else {
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Could not launch installer: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = widget.updateInfo;
    final pct = _progress != null ? '${(_progress! * 100).round()}%' : '';

    return PopScope(
      canPop: !_downloading,
      child: AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
        contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
        title: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(
                Icons.system_update_alt,
                color: Colors.white,
                size: 20,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'New Update Available',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: Colors.black,
                    ),
                  ),
                  Text(
                    'v${info.currentVersionName}  →  v${info.latestVersionName} (${info.formattedSize})',
                    style: const TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF475569),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'অ্যাপের নতুন ভার্সন পাওয়া গেছে! নিচের Update Now বাটনে ক্লিক করলে অটোমেটিক ডাউনলোড হয়ে ইনস্টল শুরু হবে।',
              style: TextStyle(
                fontSize: 13,
                color: Color(0xFF1E293B),
                height: 1.45,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              'নোট: পুরোনো ভার্সন থেকে প্রথমবার আপডেটে "Package conflict" দেখালে শুধু একবার পুরোনো অ্যাপ Uninstall করে নতুন APK ইনস্টল করুন — এরপর থেকে সব আপডেট সরাসরি ১ ক্লিকেই হবে।',
              style: TextStyle(
                fontSize: 11,
                color: Color(0xFF64748B),
                height: 1.35,
              ),
            ),
            if (info.notes.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Text(
                  info.notes,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF334155),
                    height: 1.35,
                  ),
                ),
              ),
            ],
            if (_downloading) ...[
              const SizedBox(height: 14),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: _progress,
                  minHeight: 7,
                  backgroundColor: const Color(0xFFE2E8F0),
                  valueColor: const AlwaysStoppedAnimation<Color>(Colors.black),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _totalBytes > 0
                        ? '${_formatMb(_receivedBytes)} / ${_formatMb(_totalBytes)}'
                        : 'Downloading... ${_formatMb(_receivedBytes)}',
                    style: const TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: Color(0xFF334155),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (pct.isNotEmpty)
                    Text(
                      pct,
                      style: const TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        color: Colors.black,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                ],
              ),
            ],
            if (_needsInstallPermission) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFFBEB),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFDE68A)),
                ),
                child: const Text(
                  'APK ডাউনলোড হয়ে গেছে! Android Settings থেকে "Allow from this source" (Install unknown apps) অন করে ফিরে এসে "Install Now" বাটনে ট্যাপ করুন।',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF92400E),
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF2F2),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFECACA)),
                ),
                child: Text(
                  _error!,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF991B1B),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        actions: [
          TextButton(
            onPressed: _downloading ? null : () => Navigator.of(context).pop(),
            style: TextButton.styleFrom(foregroundColor: const Color(0xFF475569)),
            child: const Text(
              'Later',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
          ElevatedButton.icon(
            onPressed: _downloading ? null : _startDownloadAndInstall,
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
              elevation: 0,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            icon: _downloading
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : Icon(
                    _downloadedPath != null ? Icons.install_mobile : Icons.download,
                    size: 16,
                  ),
            label: Text(
              _downloading
                  ? 'Downloading...'
                  : (_downloadedPath != null ? 'Install Now' : 'Update Now'),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}
