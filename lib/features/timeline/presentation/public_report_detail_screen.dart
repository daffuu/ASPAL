import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/contracts/contracts.dart';
import '../../../theme/app_theme.dart';
import '../../../widgets/state_views.dart';
import '../../reports/presentation/report_location_map.dart';
import '../../reports/presentation/report_presentation.dart';
import '../domain/models/feed_post.dart';
import '../domain/models/followup.dart';
import '../domain/models/timeline_models.dart';
import '../domain/repositories/followup_repository.dart';
import '../domain/repositories/timeline_repository.dart';
import 'followup_form_screen.dart';
import 'timeline_widgets.dart';

/// Layar detail laporan publik + kronologi tindak lanjut (FR-23, FR-25, FR-27).
class PublicReportDetailScreen extends StatefulWidget {
  const PublicReportDetailScreen({
    super.key,
    required this.serverReportId,
    required this.timelineRepository,
    required this.followupRepository,
    this.currentUserId,
    this.initialPost,
    this.authHeaders,
    this.loadAuthHeaders,
    this.tileProvider,
    this.pickPhotoBytes,
  });

  final String serverReportId;
  final TimelineRepository timelineRepository;
  final FollowupRepository followupRepository;
  final String? currentUserId;
  final FeedPost? initialPost;
  final Map<String, String>? authHeaders;
  final Future<Map<String, String>?> Function()? loadAuthHeaders;
  final TileProvider? tileProvider;
  final Future<Uint8List?> Function(ImageSource source)? pickPhotoBytes;

  @override
  State<PublicReportDetailScreen> createState() =>
      _PublicReportDetailScreenState();
}

class _PublicReportDetailScreenState extends State<PublicReportDetailScreen> {
  ReportPublicDetail? _detail;
  Map<String, String>? _authHeaders;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _authHeaders = widget.authHeaders;
    _load();
  }

  @override
  void didUpdateWidget(PublicReportDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.authHeaders != oldWidget.authHeaders && _authHeaders == null) {
      _authHeaders = widget.authHeaders;
    }
  }

  Future<void> _load() async {
    if (_detail == null) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final result = await widget.timelineRepository.fetchReportDetail(
        widget.serverReportId,
      );
      Map<String, String>? refreshedHeaders = _authHeaders;
      if (widget.loadAuthHeaders != null) {
        try {
          refreshedHeaders = await widget.loadAuthHeaders!();
        } catch (_) {
          // Pertahankan header otorisasi terakhir jika pembacaan token gagal sementara.
        }
      }
      if (!mounted) return;
      setState(() {
        _detail = result;
        _authHeaders = refreshedHeaders ?? _authHeaders;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = formatErrorMessage(
          e,
          fallback: 'Detail laporan belum dapat dimuat.',
        );
      });
    }
  }

  Future<void> _openFollowupForm({Followup? editing}) async {
    final post = _detail?.post ?? widget.initialPost;
    final summary = post == null
        ? null
        : '${post.category} · ${post.regionName?.trim().isNotEmpty == true ? post.regionName! : formatCoordinates(post.latitude, post.longitude)}';
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute<bool>(
        builder: (_) => FollowupFormScreen(
          serverReportId: widget.serverReportId,
          followupRepository: widget.followupRepository,
          initialFollowup: editing,
          reportSummary: summary,
          pickPhotoBytes: widget.pickPhotoBytes,
        ),
      ),
    );
    if (changed == true && mounted) {
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final post = _detail?.post;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Detail Laporan Publik'),
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: 'Muat ulang',
            onPressed: _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _buildBody(),
      bottomNavigationBar: post != null && post.serverReportId.trim().isNotEmpty
          ? _BottomCta(onPressed: () => _openFollowupForm())
          : null,
    );
  }

  Widget _buildBody() {
    if (_loading && _detail == null) {
      return const LoadingView(message: 'Memuat detail laporan...');
    }
    if (_error != null && _detail == null) {
      return ErrorView(message: _error!, onRetry: _load);
    }
    final detail = _detail;
    if (detail == null) {
      return const EmptyView(message: 'Laporan tidak ditemukan.');
    }

    final post = detail.post;
    final locationLabel = post.regionName?.trim().isNotEmpty == true
        ? post.regionName!
        : formatCoordinates(post.latitude, post.longitude);

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        children: [
          if (detail.fromCache) ...[
            OfflineCacheBanner(lastSyncedAt: detail.lastSyncedAt),
            const SizedBox(height: 12),
          ],
          if (_error != null) ...[
            ErrorBanner(message: _error!),
            const SizedBox(height: 12),
          ],
          TimelinePhoto(
            thumbnailPath: post.thumbnailPath,
            remoteUrl: post.photoUrl ?? post.thumbnailUrl,
            authHeaders: _authHeaders,
            height: 220,
            borderRadius: 16,
            preferRemoteOverThumbnail: !detail.fromCache,
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              RoadConditionBadge(condition: post.roadCondition, large: true),
              SeverityBadge(severity: post.severity),
            ],
          ),
          const SizedBox(height: 16),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: _DetailInfoTile(
                    icon: Icons.warning_amber_rounded,
                    label: 'Jenis Kerusakan',
                    value: post.category,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _DetailInfoTile(
                    icon: Icons.schedule,
                    label: 'Waktu Laporan',
                    value: reportTime(post.createdAt),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _DetailInfoTile(
            icon: Icons.person_outline,
            label: 'Pelapor',
            value: post.displayName,
          ),
          const SizedBox(height: 16),
          const _SectionHeading('Lokasi'),
          Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ReportLocationMap(
                  latitude: post.latitude,
                  longitude: post.longitude,
                  tileProvider: widget.tileProvider,
                ),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        locationLabel,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: AppColors.text,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        formatCoordinates(post.latitude, post.longitude),
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          const _SectionHeading('Deskripsi'),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppColors.border),
            ),
            child: Text(
              post.description?.trim().isNotEmpty == true
                  ? post.description!.trim()
                  : 'Tidak ada deskripsi tambahan.',
              style: const TextStyle(
                fontSize: 14,
                height: 1.5,
                color: AppColors.text,
              ),
            ),
          ),
          const SizedBox(height: 20),
          _SectionHeading('Tindak Lanjut (${detail.followups.length})'),
          if (detail.followups.isEmpty)
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.border),
              ),
              child: const Text(
                'Belum ada tindak lanjut untuk laporan ini.',
                style: TextStyle(fontSize: 13, color: AppColors.textMuted),
              ),
            )
          else
            for (final followup in detail.followups) ...[
              _FollowupCard(
                followup: followup,
                canEdit:
                    widget.currentUserId != null &&
                    followup.canModifyBy(widget.currentUserId!),
                isOwn:
                    widget.currentUserId != null &&
                    followup.isOwnedBy(widget.currentUserId!),
                authHeaders: _authHeaders,
                fromCache: detail.fromCache,
                onEdit: () => _openFollowupForm(editing: followup),
              ),
              const SizedBox(height: 10),
            ],
        ],
      ),
    );
  }
}

class _FollowupCard extends StatelessWidget {
  const _FollowupCard({
    required this.followup,
    required this.canEdit,
    required this.isOwn,
    this.authHeaders,
    this.fromCache = false,
    required this.onEdit,
  });

  final Followup followup;
  final bool canEdit;
  final bool isOwn;
  final Map<String, String>? authHeaders;
  final bool fromCache;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final author = followup.displayName?.trim().isNotEmpty == true
        ? followup.displayName!.trim()
        : (isOwn ? 'Anda' : 'Pengguna');
    final hasPhoto =
        (followup.content.photoLocalPath?.trim().isNotEmpty ?? false) ||
        (followup.content.thumbnailPath?.trim().isNotEmpty ?? false) ||
        (followup.photoRemoteUrl?.trim().isNotEmpty ?? false);
    final showSyncBadge =
        followup.cachedAt == null && followup.syncStatus != SyncStatus.terkirim;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      author,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: AppColors.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      reportTime(followup.createdAt),
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              if (canEdit)
                TextButton.icon(
                  key: ValueKey('edit-followup-${followup.followupId}'),
                  onPressed: onEdit,
                  icon: const Icon(Icons.edit_outlined, size: 15),
                  label: const Text('Edit'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (followup.content.roadCondition != null)
                RoadConditionBadge(condition: followup.content.roadCondition!),
              if (showSyncBadge) SyncStatusBadge(status: followup.syncStatus),
            ],
          ),
          if (followup.content.note?.trim().isNotEmpty == true) ...[
            const SizedBox(height: 8),
            Text(
              followup.content.note!.trim(),
              style: const TextStyle(
                fontSize: 13,
                height: 1.45,
                color: AppColors.text,
              ),
            ),
          ],
          if (hasPhoto) ...[
            const SizedBox(height: 10),
            TimelinePhoto(
              localPath: followup.content.photoLocalPath,
              thumbnailPath: followup.content.thumbnailPath,
              remoteUrl: followup.photoRemoteUrl,
              authHeaders: authHeaders,
              height: 150,
              borderRadius: 10,
              preferRemoteOverThumbnail: !fromCache,
            ),
          ],
        ],
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w700,
          color: AppColors.textMuted,
        ),
      ),
    );
  }
}

class _DetailInfoTile extends StatelessWidget {
  const _DetailInfoTile({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: AppColors.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label.toUpperCase(),
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.6,
                    color: AppColors.textMuted,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            value,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: AppColors.text,
            ),
          ),
        ],
      ),
    );
  }
}

class _BottomCta extends StatelessWidget {
  const _BottomCta({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: FilledButton.icon(
            onPressed: onPressed,
            icon: const Icon(Icons.add_comment_outlined, size: 18),
            label: const Text('Tambah Tindak Lanjut'),
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              padding: const EdgeInsets.symmetric(vertical: 14),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
