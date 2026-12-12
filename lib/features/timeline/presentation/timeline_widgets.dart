import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/contracts/contracts.dart';
import '../../../core/network/api_config.dart';
import '../../../theme/app_theme.dart';
import '../../../widgets/severity.dart';
import '../../reports/presentation/report_presentation.dart';
import '../domain/models/road_condition.dart';

/// Badge kondisi jalan read-only dari server (berbeda jelas dari status sync).
class RoadConditionBadge extends StatelessWidget {
  const RoadConditionBadge({
    super.key,
    required this.condition,
    this.large = false,
  });

  final RoadCondition condition;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final (bg, fg, icon) = switch (condition) {
      RoadCondition.masihRusak => (
        AppColors.dangerBg,
        AppColors.dangerText,
        Icons.warning_amber_rounded,
      ),
      RoadCondition.sedangDiperbaiki => (
        AppColors.warningBg,
        AppColors.warningText,
        Icons.construction,
      ),
      RoadCondition.sudahDiperbaiki => (
        AppColors.successBg,
        AppColors.successText,
        Icons.verified_outlined,
      ),
    };

    return Container(
      padding: large
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 6)
          : const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(large ? 8 : 6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: large ? 14 : 12, color: fg),
          const SizedBox(width: 5),
          Text(
            condition.label.toUpperCase(),
            style: TextStyle(
              color: fg,
              fontSize: large ? 12 : 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
        ],
      ),
    );
  }
}

/// Badge status sinkronisasi domain [SyncStatus] dengan gaya konsisten [StatusBadge].
class SyncStatusBadge extends StatelessWidget {
  const SyncStatusBadge({super.key, required this.status, this.large = false});

  final SyncStatus status;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final (bg, fg) = switch (status) {
      SyncStatus.draft => (const Color(0xFFF1F5F9), const Color(0xFF475569)),
      SyncStatus.menungguSinyal => (AppColors.warningBg, AppColors.warningText),
      SyncStatus.mengirim => (const Color(0xFFDBEAFE), const Color(0xFF1E40AF)),
      SyncStatus.gagalTerkirim => (AppColors.dangerBg, AppColors.dangerText),
      SyncStatus.terkirim => (AppColors.successBg, AppColors.successText),
    };

    return Container(
      padding: large
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 6)
          : const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(large ? 8 : 6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(status.icon, size: large ? 14 : 12, color: fg),
          const SizedBox(width: 5),
          Text(
            status.label.toUpperCase(),
            style: TextStyle(
              color: fg,
              fontSize: large ? 12 : 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
        ],
      ),
    );
  }
}

/// Chip tingkat keparahan berbasis label string dari API/SQLite.
class SeverityBadge extends StatelessWidget {
  const SeverityBadge({super.key, required this.severity});

  final String severity;

  static int _severityIndex(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (var i = 0; i < severityLabels.length; i++) {
      if (severityLabels[i].toLowerCase() == normalized) return i;
    }
    if (normalized == 'berat') return 2;
    return 1;
  }

  @override
  Widget build(BuildContext context) {
    final idx = _severityIndex(severity);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: severityBgColors[idx],
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        severity,
        style: TextStyle(
          color: severityTextColors[idx],
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

/// Penampil foto: prioritas file lokal -> thumbnail lokal -> URL server -> placeholder.
class TimelinePhoto extends StatelessWidget {
  const TimelinePhoto({
    super.key,
    this.localPath,
    this.thumbnailPath,
    this.remoteUrl,
    this.authHeaders,
    this.mediaBaseUrl,
    this.width,
    this.height = 180,
    this.borderRadius = 12,
    this.compact = false,
  });

  final String? localPath;
  final String? thumbnailPath;
  final String? remoteUrl;
  final Map<String, String>? authHeaders;
  final String? mediaBaseUrl;
  final double? width;
  final double height;
  final double borderRadius;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final placeholder = Container(
      color: AppColors.surfaceDim,
      alignment: Alignment.center,
      child: compact
          ? const Icon(Icons.image_outlined, color: AppColors.textMuted)
          : const Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.image_outlined,
                  size: 32,
                  color: AppColors.textMuted,
                ),
                SizedBox(height: 6),
                Text(
                  'Foto belum tersedia',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                ),
              ],
            ),
    );

    Widget networkFallback(Widget fallback) {
      final raw = remoteUrl?.trim();
      if (raw == null || raw.isEmpty) return fallback;
      final base = mediaBaseUrl?.trim();
      final url = (base != null && base.isNotEmpty)
          ? ApiConfig.resolveMediaUrl(raw, baseUrl: base)
          : raw;
      if (url == null || url.isEmpty) return fallback;
      final safeHeaders =
          (base != null &&
              base.isNotEmpty &&
              !ApiConfig.isSameOrigin(url, base))
          ? null
          : authHeaders;
      return Image.network(
        url,
        fit: BoxFit.cover,
        headers: safeHeaders,
        errorBuilder: (_, error, stack) => fallback,
        loadingBuilder: (_, child, progress) =>
            progress == null ? child : Container(color: AppColors.surfaceDim),
      );
    }

    Widget fileOr(String? path, Widget fallback) {
      final trimmed = path?.trim();
      if (trimmed == null || trimmed.isEmpty) return fallback;
      return Image.file(
        File(trimmed),
        fit: BoxFit.cover,
        cacheWidth: compact ? 200 : 960,
        errorBuilder: (_, error, stack) => fallback,
      );
    }

    final child = fileOr(
      localPath,
      fileOr(thumbnailPath, networkFallback(placeholder)),
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: SizedBox(
        width: width ?? double.infinity,
        height: height,
        child: child,
      ),
    );
  }
}

/// Banner penanda tampilan cache offline beserta waktu pembaruan terakhir (FR-22).
class OfflineCacheBanner extends StatelessWidget {
  const OfflineCacheBanner({super.key, this.lastSyncedAt});

  final DateTime? lastSyncedAt;

  @override
  Widget build(BuildContext context) {
    final text = lastSyncedAt == null
        ? 'Mode offline · Menampilkan cache terakhir'
        : 'Mode offline · Cache diperbarui ${reportTime(lastSyncedAt!)}';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.warningBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.warning.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.cloud_off_outlined,
            size: 16,
            color: AppColors.warningText,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppColors.warningText,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String formatCoordinates(double latitude, double longitude) =>
    'Lat: ${latitude.toStringAsFixed(4)}, Lng: ${longitude.toStringAsFixed(4)}';

String formatErrorMessage(
  Object error, {
  String fallback = 'Terjadi kesalahan. Silakan coba lagi.',
}) {
  if (error is ApiFailure) {
    return sanitizeUserError(error.message, fallback: fallback);
  }
  return sanitizeUserError(error.toString(), fallback: fallback);
}

String sanitizeUserError(String? raw, {String fallback = 'Pengiriman gagal.'}) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return fallback;
  final cleaned = trimmed
      .replaceFirst(RegExp(r'^(Bad state|FormatException|Exception):\s*'), '')
      .split('\n')
      .first
      .trim();
  if (cleaned.isEmpty ||
      RegExp(
        r'StackTrace|#\d+\s|package:|https?://',
        caseSensitive: false,
      ).hasMatch(cleaned)) {
    return fallback;
  }
  return cleaned;
}
