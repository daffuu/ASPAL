import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:image_picker/image_picker.dart';

import '../../../data/report_repository.dart' show kCategories, kSeverityLabels;
import '../../../theme/app_theme.dart';
import '../../../widgets/state_views.dart';
import '../../reports/presentation/report_presentation.dart';
import '../domain/models/feed_post.dart';
import '../domain/models/road_condition.dart';
import '../domain/models/timeline_models.dart';
import '../domain/repositories/followup_repository.dart';
import '../domain/repositories/timeline_repository.dart';
import 'public_report_detail_screen.dart';
import 'timeline_widgets.dart';

/// Tab beranda timeline laporan publik (M4-B: FR-21, FR-22, FR-24).
class TimelineTab extends StatefulWidget {
  const TimelineTab({
    super.key,
    required this.timelineRepository,
    required this.followupRepository,
    this.currentUserId,
    this.getAccessToken,
    this.tileProvider,
    this.pickPhotoBytes,
    this.onOpenDetail,
    this.active = true,
  });

  final TimelineRepository timelineRepository;
  final FollowupRepository followupRepository;
  final String? currentUserId;
  final Future<String?> Function()? getAccessToken;
  final TileProvider? tileProvider;
  final Future<Uint8List?> Function(ImageSource source)? pickPhotoBytes;
  final void Function(FeedPost post)? onOpenDetail;
  final bool active;

  @override
  State<TimelineTab> createState() => _TimelineTabState();
}

class _TimelineTabState extends State<TimelineTab> {
  static const _pageLimit = 10;

  List<FeedPost> _posts = [];
  String? _nextCursor;
  bool _fromCache = false;
  DateTime? _lastSyncedAt;
  bool _loading = true;
  bool _loadingMore = false;
  bool _openingDetail = false;
  int _requestSeq = 0;
  String? _error;
  String? _loadMoreError;
  Map<String, String>? _authHeaders;

  String? _category;
  String? _severity;
  RoadCondition? _roadCondition;

  TimelineFilter get _filter => TimelineFilter(
    category: _category,
    severity: _severity,
    roadCondition: _roadCondition,
  );

  bool get _hasActiveFilter =>
      _category != null || _severity != null || _roadCondition != null;

  @override
  void initState() {
    super.initState();
    if (widget.active) {
      _loadFirstPage();
    }
  }

  @override
  void didUpdateWidget(TimelineTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active &&
        (!oldWidget.active ||
            widget.timelineRepository != oldWidget.timelineRepository ||
            widget.currentUserId != oldWidget.currentUserId)) {
      _loadFirstPage();
    }
  }

  Future<Map<String, String>?> _fetchAuthHeaders() async {
    final provider = widget.getAccessToken;
    if (provider == null) return null;
    try {
      final token = await provider();
      if (token == null || token.isEmpty) return null;
      return {'Authorization': 'Bearer $token'};
    } catch (_) {
      return null;
    }
  }

  Future<void> _refreshAuthHeaders() async {
    if (widget.getAccessToken == null) return;
    final headers = await _fetchAuthHeaders();
    if (!mounted) return;
    _authHeaders = headers;
  }

  Future<void> _loadFirstPage() async {
    final seq = ++_requestSeq;
    if (_posts.isEmpty) {
      setState(() {
        _loading = true;
        _loadingMore = false;
        _error = null;
      });
    } else if (_loadingMore) {
      setState(() => _loadingMore = false);
    }
    try {
      await _refreshAuthHeaders();
      if (!mounted || seq != _requestSeq) return;
      final page = await widget.timelineRepository.fetchTimeline(
        filter: _filter,
        limit: _pageLimit,
      );
      if (!mounted || seq != _requestSeq) return;
      // Segarkan header setelah request selesai bila HttpApiClient merotasi JWT.
      await _refreshAuthHeaders();
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _posts = page.items;
        _nextCursor = page.nextCursor;
        _fromCache = page.fromCache;
        _lastSyncedAt = page.lastSyncedAt;
        _loading = false;
        _loadingMore = false;
        _error = null;
        _loadMoreError = null;
      });
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        _error = formatErrorMessage(
          e,
          fallback: 'Gagal memuat timeline laporan.',
        );
      });
    }
  }

  Future<void> _loadMore() async {
    final cursor = _nextCursor;
    if (cursor == null || _loadingMore) return;
    final seq = ++_requestSeq;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await widget.timelineRepository.fetchTimeline(
        filter: _filter,
        cursor: cursor,
        limit: _pageLimit,
      );
      if (!mounted || seq != _requestSeq) return;
      await _refreshAuthHeaders();
      if (!mounted || seq != _requestSeq) return;
      final existingIds = _posts.map((p) => p.serverReportId).toSet();
      final appended = [
        ..._posts,
        for (final item in page.items)
          if (existingIds.add(item.serverReportId)) item,
      ];
      setState(() {
        _posts = appended;
        _nextCursor = page.nextCursor;
        _fromCache = page.fromCache;
        _lastSyncedAt = page.lastSyncedAt ?? _lastSyncedAt;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _loadingMore = false;
        _loadMoreError = formatErrorMessage(
          e,
          fallback: 'Gagal memuat halaman berikutnya.',
        );
      });
    }
  }

  Future<void> _openDetail(FeedPost post) async {
    if (_openingDetail) return;
    if (widget.onOpenDetail != null) {
      widget.onOpenDetail!(post);
      return;
    }
    _openingDetail = true;
    try {
      await _refreshAuthHeaders();
      if (!mounted) return;
      await Navigator.push<void>(
        context,
        MaterialPageRoute<void>(
          builder: (_) => PublicReportDetailScreen(
            serverReportId: post.serverReportId,
            timelineRepository: widget.timelineRepository,
            followupRepository: widget.followupRepository,
            currentUserId: widget.currentUserId,
            initialPost: post,
            authHeaders: _authHeaders,
            loadAuthHeaders: widget.getAccessToken == null
                ? null
                : _fetchAuthHeaders,
            tileProvider: widget.tileProvider,
            pickPhotoBytes: widget.pickPhotoBytes,
          ),
        ),
      );
      if (mounted) {
        await _loadFirstPage();
      }
    } finally {
      _openingDetail = false;
    }
  }

  void _resetFilters() {
    setState(() {
      _category = null;
      _severity = null;
      _roadCondition = null;
      _posts = [];
      _nextCursor = null;
    });
    _loadFirstPage();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _FilterBar(
          category: _category,
          severity: _severity,
          roadCondition: _roadCondition,
          hasActiveFilter: _hasActiveFilter,
          onCategoryChanged: (value) {
            setState(() {
              _category = value;
              _posts = [];
              _nextCursor = null;
            });
            _loadFirstPage();
          },
          onSeverityChanged: (value) {
            setState(() {
              _severity = value;
              _posts = [];
              _nextCursor = null;
            });
            _loadFirstPage();
          },
          onRoadConditionChanged: (value) {
            setState(() {
              _roadCondition = value;
              _posts = [];
              _nextCursor = null;
            });
            _loadFirstPage();
          },
          onReset: _resetFilters,
        ),
        Expanded(child: _buildBody()),
      ],
    );
  }

  Widget _buildBody() {
    if (_loading && _posts.isEmpty) {
      return const LoadingView(message: 'Memuat timeline laporan...');
    }
    if (_error != null && _posts.isEmpty) {
      return ErrorView(message: _error!, onRetry: _loadFirstPage);
    }
    if (_posts.isEmpty) {
      return RefreshIndicator(
        onRefresh: _loadFirstPage,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(24),
          children: [
            if (_fromCache) ...[
              OfflineCacheBanner(lastSyncedAt: _lastSyncedAt),
              const SizedBox(height: 16),
            ],
            EmptyView(
              message: _hasActiveFilter
                  ? 'Tidak ada laporan yang cocok dengan filter.'
                  : 'Belum ada laporan di timeline.',
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _loadFirstPage,
      child: ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
        itemCount: _posts.length + 2,
        itemBuilder: (_, index) {
          if (index == 0) {
            return _buildListHeader();
          }
          if (index == _posts.length + 1) {
            return _buildPaginationFooter();
          }
          final post = _posts[index - 1];
          return Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: _TimelinePostCard(
              post: post,
              authHeaders: _authHeaders,
              onTap: () => _openDetail(post),
            ),
          );
        },
      ),
    );
  }

  Widget _buildListHeader() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_fromCache) ...[
          OfflineCacheBanner(lastSyncedAt: _lastSyncedAt),
          const SizedBox(height: 12),
        ] else if (_lastSyncedAt != null) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              'Diperbarui ${reportTime(_lastSyncedAt!)}',
              style: const TextStyle(fontSize: 11, color: AppColors.textMuted),
            ),
          ),
        ],
        if (_error != null) ...[
          ErrorBanner(message: _error!),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  Widget _buildPaginationFooter() {
    if (_loadingMore) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_loadMoreError != null) {
      return Column(
        children: [
          ErrorBanner(message: _loadMoreError!),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _loadMore,
            icon: const Icon(Icons.refresh, size: 16),
            label: const Text('Coba Muat Lagi'),
          ),
        ],
      );
    }
    if (_nextCursor == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 16),
      child: OutlinedButton(
        onPressed: _loadMore,
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.primary,
          padding: const EdgeInsets.symmetric(vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: const Text('Muat lebih banyak'),
      ),
    );
  }
}

class _FilterBar extends StatelessWidget {
  const _FilterBar({
    required this.category,
    required this.severity,
    required this.roadCondition,
    required this.hasActiveFilter,
    required this.onCategoryChanged,
    required this.onSeverityChanged,
    required this.onRoadConditionChanged,
    required this.onReset,
  });

  final String? category;
  final String? severity;
  final RoadCondition? roadCondition;
  final bool hasActiveFilter;
  final ValueChanged<String?> onCategoryChanged;
  final ValueChanged<String?> onSeverityChanged;
  final ValueChanged<RoadCondition?> onRoadConditionChanged;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.border)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            _FilterPopup<String>(
              pillKey: const ValueKey('timeline-filter-category'),
              label: category ?? 'Kategori',
              active: category != null,
              onSelected: (v) => onCategoryChanged(v.isEmpty ? null : v),
              items: [
                const PopupMenuItem(value: '', child: Text('Semua Kategori')),
                for (final item in kCategories)
                  PopupMenuItem(value: item, child: Text(item)),
              ],
            ),
            const SizedBox(width: 8),
            _FilterPopup<String>(
              pillKey: const ValueKey('timeline-filter-severity'),
              label: severity ?? 'Keparahan',
              active: severity != null,
              onSelected: (v) => onSeverityChanged(v.isEmpty ? null : v),
              items: [
                const PopupMenuItem(value: '', child: Text('Semua Keparahan')),
                for (final item in kSeverityLabels)
                  PopupMenuItem(value: item, child: Text(item)),
              ],
            ),
            const SizedBox(width: 8),
            _FilterPopup<String>(
              pillKey: const ValueKey('timeline-filter-condition'),
              label: roadCondition?.label ?? 'Kondisi Jalan',
              active: roadCondition != null,
              onSelected: (v) => onRoadConditionChanged(
                v.isEmpty ? null : RoadCondition.fromDatabase(v),
              ),
              items: [
                const PopupMenuItem(value: '', child: Text('Semua Kondisi')),
                for (final c in RoadCondition.values)
                  PopupMenuItem(value: c.databaseValue, child: Text(c.label)),
              ],
            ),
            if (hasActiveFilter) ...[
              const SizedBox(width: 8),
              TextButton.icon(
                onPressed: onReset,
                icon: const Icon(Icons.close, size: 15),
                label: const Text('Reset'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FilterPopup<T> extends StatelessWidget {
  const _FilterPopup({
    required this.pillKey,
    required this.label,
    required this.active,
    required this.items,
    required this.onSelected,
  });

  final Key pillKey;
  final String label;
  final bool active;
  final List<PopupMenuEntry<T>> items;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<T>(
      key: pillKey,
      onSelected: onSelected,
      itemBuilder: (_) => items,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: active
              ? AppColors.primary.withValues(alpha: 0.1)
              : AppColors.surfaceDim,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: active ? AppColors.primary : AppColors.border,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                color: active ? AppColors.primary : AppColors.text,
              ),
            ),
            const SizedBox(width: 4),
            Icon(
              Icons.keyboard_arrow_down,
              size: 16,
              color: active ? AppColors.primary : AppColors.textMuted,
            ),
          ],
        ),
      ),
    );
  }
}

class _TimelinePostCard extends StatelessWidget {
  const _TimelinePostCard({
    required this.post,
    this.authHeaders,
    required this.onTap,
  });

  final FeedPost post;
  final Map<String, String>? authHeaders;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final location = post.regionName?.trim().isNotEmpty == true
        ? post.regionName!.trim()
        : formatCoordinates(post.latitude, post.longitude);

    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TimelinePhoto(
                thumbnailPath: post.thumbnailPath,
                remoteUrl: post.thumbnailUrl ?? post.photoUrl,
                authHeaders: authHeaders,
                width: 84,
                height: 84,
                borderRadius: 12,
                compact: true,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            post.category,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: AppColors.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        SeverityBadge(severity: post.severity),
                      ],
                    ),
                    const SizedBox(height: 6),
                    _PostMetaRow(icon: Icons.place_outlined, text: location),
                    const SizedBox(height: 4),
                    _PostMetaRow(
                      icon: Icons.person_outline,
                      text:
                          '${post.displayName} · ${reportTime(post.createdAt)}',
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        RoadConditionBadge(condition: post.roadCondition),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.update,
                              size: 13,
                              color: AppColors.textMuted,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '${post.followupCount} tindak lanjut',
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: AppColors.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PostMetaRow extends StatelessWidget {
  const _PostMetaRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 13, color: AppColors.primary),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, color: AppColors.textMuted),
          ),
        ),
      ],
    );
  }
}
