import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_modules.dart';

import '../core/contracts/contracts.dart';
import '../features/auth/auth_module.dart';
import '../routes/app_routes.dart';
import '../theme/app_theme.dart';
import 'change_password_screen.dart';
import 'edit_profile_screen.dart';

class SettingsTab extends StatefulWidget {
  const SettingsTab({
    super.key,
    this.controller,
    this.notificationService,
    this.connectivityPort,
    this.storageQuotaPort,
    this.apiBaseUrl,
    this.isMockMode = false,
    this.deviceIdProvider,
    this.onBeforeLogout,
  });

  final AuthController? controller;
  final NotificationService? notificationService;
  final ConnectivityPort? connectivityPort;
  final StorageQuotaPort? storageQuotaPort;
  final String? apiBaseUrl;
  final bool isMockMode;
  final Future<String?> Function()? deviceIdProvider;
  final Future<void> Function()? onBeforeLogout;

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  bool _logoutPending = false;
  bool _offlineDialogPending = false;
  bool? _notificationsEnabled;

  AuthController _getController() {
    return widget.controller ??
        context.maybeAuthController ??
        AuthModule.controller;
  }

  @override
  void initState() {
    super.initState();
    // Cache-first: UI langsung membaca cache yang ada di AuthController.
    // Kemudian secara asinkron memperbarui profil jika online.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _getController().refreshProfile();
      _refreshNotificationStatus();
    });
  }

  Future<void> _refreshNotificationStatus() async {
    final service = widget.notificationService;
    if (service == null) return;
    final enabled = await service.areNotificationsEnabled();
    if (mounted) {
      setState(() => _notificationsEnabled = enabled);
    }
  }

  Future<void> _showOfflineAndQuotaDialog(AuthController controller) async {
    if (_offlineDialogPending) return;
    _offlineDialogPending = true;
    try {
      final userId = controller.currentUser?.userId;
      final reachable = widget.connectivityPort != null
          ? await widget.connectivityPort!.isServerReachable()
          : !controller.isOffline;
      QuotaUsage? quota;
      if (userId != null && widget.storageQuotaPort != null) {
        try {
          quota = await widget.storageQuotaPort!.usage(userId);
        } catch (_) {
          quota = null;
        }
      }
      if (!mounted) return;
      final mbUsed = quota == null
          ? '-'
          : (quota.byteCount / (1000 * 1000)).toStringAsFixed(2);
      final expiresAt = controller.currentSession?.offlineSessionExpiresAt
          .toLocal();
      final expiresLabel = expiresAt == null
          ? '-'
          : '${expiresAt.day.toString().padLeft(2, '0')}/'
                '${expiresAt.month.toString().padLeft(2, '0')}/'
                '${expiresAt.year}';
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Mode Offline & Penyimpanan'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Koneksi server: ${reachable ? 'Terjangkau (Online)' : 'Tidak terjangkau (Offline)'}',
              ),
              const SizedBox(height: 8),
              Text('Masa sesi offline hingga: $expiresLabel'),
              const SizedBox(height: 8),
              Text(
                quota == null
                    ? 'Batas antrean lokal: maks. 100 item / 500 MB.'
                    : 'Antrean belum terkirim: ${quota.itemCount} / 100 item ($mbUsed / 500 MB).',
              ),
              const SizedBox(height: 8),
              const Text(
                'ASPAL otomatis menyimpan draf dan tindak lanjut di perangkat saat offline lalu menyinkronkannya ketika server terjangkau.',
                style: TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Tutup'),
            ),
          ],
        ),
      );
    } finally {
      _offlineDialogPending = false;
    }
  }

  Future<void> _showPhotoQualityDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Kualitas & Retensi Foto'),
        content: const Text(
          'Setiap foto laporan dan tindak lanjut otomatis dikompresi maksimal 2 MB (2.000.000 byte) sebelum disimpan lokal.\n\n'
          'Setelah terkirim dan receipt server tersimpan, foto asli di perangkat dibersihkan otomatis sementara thumbnail (maks. 320 px) tetap dipertahankan untuk riwayat.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Mengerti'),
          ),
        ],
      ),
    );
  }

  Future<void> _handleNotificationTileTap() async {
    final service = widget.notificationService;
    if (service == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Notifikasi lokal berjalan untuk sync dan tindak lanjut.',
          ),
        ),
      );
      return;
    }
    final status = await service.ensurePermission(force: true);
    final enabled = await service.areNotificationsEnabled();
    if (!mounted) return;
    setState(() => _notificationsEnabled = enabled);
    final msg = switch (status) {
      NotificationPermissionStatus.granted => 'Izin notifikasi lokal aktif.',
      NotificationPermissionStatus.denied =>
        'Izin notifikasi ditolak. Sinkronisasi tetap berjalan normal.',
      NotificationPermissionStatus.unavailable =>
        'Notifikasi runtime tidak tersedia pada perangkat ini.',
      _ => 'Status notifikasi diperbarui.',
    };
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _showAboutDialog() async {
    String? deviceId;
    try {
      deviceId = await widget.deviceIdProvider?.call();
    } catch (_) {
      deviceId = null;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Tentang ASPAL'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'ASPAL v1.0.0\nAplikasi Survei Pelaporan Akses Lalu-lintas (Offline-First).',
            ),
            const SizedBox(height: 10),
            Text(
              'Mode Backend: ${widget.isMockMode ? 'Mock Lokal' : (widget.apiBaseUrl ?? 'Server ASPAL')}',
              style: const TextStyle(fontSize: 12),
            ),
            if (deviceId != null && deviceId.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                'Device ID (audit): $deviceId',
                style: const TextStyle(
                  fontSize: 11,
                  color: AppColors.textMuted,
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Tutup'),
          ),
        ],
      ),
    );
  }

  Future<void> _handleLogout(
    BuildContext context,
    AuthController controller,
  ) async {
    if (_logoutPending) return;
    setState(() => _logoutPending = true);
    try {
      await _checkQueueAndLogout(context, controller);
    } finally {
      if (mounted) setState(() => _logoutPending = false);
    }
  }

  Future<void> _checkQueueAndLogout(
    BuildContext context,
    AuthController controller,
  ) async {
    // 1. Periksa jumlah item (laporan dan tindak lanjut) yang belum terkirim
    final int unsentCount;
    try {
      unsentCount = await controller.getUnsentItemCount();
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Gagal memeriksa antrean. Coba keluar lagi.'),
        ),
      );
      return;
    }

    if (!context.mounted) return;

    if (unsentCount > 0) {
      // 2. Tampilkan dialog peringatan FR-03 jika ada item belum terkirim
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) {
          return AlertDialog(
            key: const Key('logout-warning-dialog'),
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: AppColors.danger),
                SizedBox(width: 8),
                Text(
                  'Perhatian',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ],
            ),
            content: Text(
              'Terdapat $unsentCount laporan / tindak lanjut yang belum terkirim ke server '
              '(status Draft, Menunggu Sinyal, Mengirim, atau Gagal Terkirim).\n\n'
              'Jika Anda keluar sekarang, data lokal tersebut akan dihapus secara permanen dari perangkat.',
              style: const TextStyle(height: 1.4, fontSize: 14),
            ),
            actions: [
              TextButton(
                key: const Key('cancel-logout-btn'),
                onPressed: () => Navigator.pop(dialogCtx, false),
                child: const Text('Batal'),
              ),
              FilledButton(
                key: const Key('confirm-logout-btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.danger,
                ),
                onPressed: () => Navigator.pop(dialogCtx, true),
                child: const Text('Tetap Keluar & Hapus'),
              ),
            ],
          );
        },
      );

      // Jika pengguna membatalkan, jangan ubah sesi atau data
      if (confirmed != true) {
        return;
      }
    }

    if (!context.mounted) return;

    // 3. Lakukan logout dan pembersihan data lokal akun
    final LogoutResult result;
    try {
      await widget.onBeforeLogout?.call();
      result = await controller.logout();
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Pembersihan data lokal gagal. Coba keluar lagi.'),
        ),
      );
      return;
    }

    if (!context.mounted) return;

    // Jika pencabutan sesi di server belum terkonfirmasi (misal saat offline)
    if (result.hasUnconfirmedServerRevocation) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Keluar secara lokal berhasil. Pencabutan token di server belum terkonfirmasi (sedang offline).',
          ),
          backgroundColor: AppColors.warning,
        ),
      );
    }

    Navigator.pushNamedAndRemoveUntil(
      context,
      AppRoutes.login,
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _getController();

    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final user = controller.currentUser;
        final displayName = user?.displayName.isNotEmpty == true
            ? user!.displayName
            : 'Pengguna ASPAL';
        final email = user?.email.isNotEmpty == true ? user!.email : '-';

        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
          child: Column(
            children: [
              Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.border),
                ),
                child: Column(
                  children: [
                    // Item Profil Pengguna (Edit Nama)
                    _SettingsItem(
                      key: const Key('settings-profile-item'),
                      icon: Icons.person_outline,
                      label: 'Profil Pengguna',
                      sub: '$displayName · $email',
                      onTap: () async {
                        await Navigator.push(
                          context,
                          MaterialPageRoute<bool>(
                            builder: (_) => EditProfileScreen(
                              controller: widget.controller,
                            ),
                          ),
                        );
                      },
                    ),
                    const Divider(height: 1, color: AppColors.border),

                    // Item Ubah Kata Sandi
                    _SettingsItem(
                      key: const Key('settings-change-password-item'),
                      icon: Icons.lock_outline,
                      label: 'Ubah Kata Sandi',
                      sub: 'Perbarui kata sandi akun Anda',
                      onTap: () async {
                        await Navigator.push(
                          context,
                          MaterialPageRoute<bool>(
                            builder: (_) => ChangePasswordScreen(
                              controller: widget.controller,
                            ),
                          ),
                        );
                      },
                    ),
                    const Divider(height: 1, color: AppColors.border),

                    // Item Pengaturan Tambahan (aktif dengan info & aksi nyata)
                    ValueListenableBuilder<String?>(
                      valueListenable: AppModules.fcm.installationId,
                      builder: (_, id, _) => _SettingsItem(
                        icon: Icons.phonelink_outlined,
                        label: 'Firebase Installation ID',
                        sub: id ?? 'Belum terdaftar',
                        actionIcon: id == null ? null : Icons.copy_outlined,
                        onTap: id == null
                            ? null
                            : () async {
                                await Clipboard.setData(
                                  ClipboardData(text: id),
                                );
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Installation ID disalin'),
                                    ),
                                  );
                                }
                              },
                      ),
                    ),
                    const Divider(height: 1, color: AppColors.border),
                    _SettingsItem(
                      icon: Icons.cloud_off_outlined,
                      label: 'Mode Offline',
                      sub: controller.isOffline
                          ? 'Offline (Sesi lokal valid)'
                          : 'Offline-first & kuota penyimpanan lokal',
                      onTap: () => _showOfflineAndQuotaDialog(controller),
                    ),
                    const Divider(height: 1, color: AppColors.border),

                    _SettingsItem(
                      icon: Icons.photo_camera_outlined,
                      label: 'Kualitas Foto',
                      sub: 'Otomatis kompresi ≤ 2 MB & thumbnail',
                      onTap: _showPhotoQualityDialog,
                    ),
                    const Divider(height: 1, color: AppColors.border),

                    _SettingsItem(
                      icon: Icons.notifications_none_outlined,
                      label: 'Notifikasi',
                      sub: _notificationsEnabled == null
                          ? 'Ketuk untuk periksa izin notifikasi'
                          : (_notificationsEnabled!
                                ? 'Aktif (Sync & tindak lanjut)'
                                : 'Nonaktif (Ketuk untuk aktifkan)'),
                      onTap: _handleNotificationTileTap,
                    ),
                    const Divider(height: 1, color: AppColors.border),

                    _SettingsItem(
                      icon: Icons.info_outline,
                      label: 'Tentang Aplikasi',
                      sub: widget.isMockMode
                          ? 'ASPAL v1.0.0 (Mode Mock)'
                          : 'ASPAL v1.0.0 (Terintegrasi)',
                      onTap: _showAboutDialog,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              // Tombol Logout dengan penanganan konfirmasi data antrean (FR-03)
              SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  key: const Key('settings-logout-btn'),
                  onPressed: _logoutPending
                      ? null
                      : () => _handleLogout(context, controller),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.danger,
                    backgroundColor: const Color(0xFFFEF2F2),
                    side: const BorderSide(color: Color(0xFFFECACA)),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    textStyle: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                  child: const Text('Keluar dari Akun'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SettingsItem extends StatelessWidget {
  const _SettingsItem({
    super.key,
    required this.icon,
    required this.label,
    required this.sub,
    required this.onTap,
    this.actionIcon = Icons.chevron_right,
  });

  final IconData icon;
  final String label;
  final String sub;
  final VoidCallback? onTap;
  final IconData? actionIcon;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Icon(icon, size: 20, color: AppColors.primary),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: AppColors.text,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    sub,
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            if (actionIcon != null)
              Icon(actionIcon, size: 18, color: AppColors.textMuted),
          ],
        ),
      ),
    );
  }
}
