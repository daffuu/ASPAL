import 'dart:convert';
import 'dart:typed_data';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/features/timeline/timeline_module.dart';
import 'package:aspal/theme/app_theme.dart';
import 'package:aspal/widgets/state_views.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_ports.dart';

class _MemoryTiles extends TileProvider {
  final _image = MemoryImage(
    base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC',
    ),
  );

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      _image;
}

class _FakeTimelineRepository implements TimelineRepository {
  final List<({TimelineFilter filter, String? cursor, int limit})>
  timelineCalls = [];
  Future<TimelinePage> Function(
    TimelineFilter filter,
    String? cursor,
    int limit,
  )?
  onFetchTimeline;
  Future<ReportPublicDetail?> Function(String serverReportId)? onFetchDetail;
  DateTime? lastSyncAt;

  @override
  Future<TimelinePage> fetchTimeline({
    TimelineFilter filter = const TimelineFilter(),
    String? cursor,
    int limit = 10,
  }) async {
    timelineCalls.add((filter: filter, cursor: cursor, limit: limit));
    if (onFetchTimeline != null) {
      return onFetchTimeline!(filter, cursor, limit);
    }
    return const TimelinePage(items: [], fromCache: false);
  }

  @override
  Future<ReportPublicDetail?> fetchReportDetail(String serverReportId) async {
    if (onFetchDetail != null) {
      return onFetchDetail!(serverReportId);
    }
    return null;
  }

  @override
  Future<DateTime?> getLastFeedSyncAt() async => lastSyncAt;
}

class _FakeFollowupRepository implements FollowupRepository {
  final Map<String, Followup> items = {};
  final List<({String serverReportId, FollowupContent content})> createdDrafts =
      [];
  final List<
    ({String serverReportId, FollowupContent content, String? followupId})
  >
  submitted = [];
  final List<({String followupId, FollowupContent content})> updated = [];
  final List<String> deletedIds = [];
  Object? nextError;
  int _seq = 0;

  @override
  Future<Followup> createDraft(
    String serverReportId, [
    FollowupContent content = const FollowupContent(),
  ]) async {
    if (nextError != null) {
      final err = nextError!;
      nextError = null;
      throw err;
    }
    createdDrafts.add((serverReportId: serverReportId, content: content));
    final now = DateTime.utc(2026, 12, 12, 8, 0);
    final item = Followup(
      followupId: 'fu-draft-${++_seq}',
      serverReportId: serverReportId,
      userId: 'user-a',
      content: content,
      syncStatus: SyncStatus.draft,
      createdAt: now,
      updatedAt: now,
    );
    items[item.followupId] = item;
    return item;
  }

  @override
  Future<Followup> submitFollowup(
    String serverReportId,
    FollowupContent content, {
    String? followupId,
  }) async {
    if (nextError != null) {
      final err = nextError!;
      nextError = null;
      throw err;
    }
    validateFollowupSubmission(serverReportId, content);
    submitted.add((
      serverReportId: serverReportId,
      content: content,
      followupId: followupId,
    ));
    final now = DateTime.utc(2026, 12, 12, 8, 5);
    final id = followupId ?? 'fu-sub-${++_seq}';
    final item = Followup(
      followupId: id,
      serverReportId: serverReportId,
      userId: 'user-a',
      content: content,
      syncStatus: SyncStatus.menungguSinyal,
      createdAt: now,
      updatedAt: now,
    );
    items[id] = item;
    return item;
  }

  @override
  Future<Followup?> getFollowupById(String followupId) async =>
      items[followupId];

  @override
  Future<List<Followup>> getFollowupsByUser() async => items.values.toList();

  @override
  Future<List<Followup>> getFollowupsByStatus(SyncStatus status) async =>
      items.values.where((f) => f.syncStatus == status).toList();

  @override
  Future<bool> updateFollowup(
    String followupId,
    FollowupContent content,
  ) async {
    if (nextError != null) {
      final err = nextError!;
      nextError = null;
      throw err;
    }
    updated.add((followupId: followupId, content: content));
    final existing = items[followupId];
    if (existing == null) return false;
    items[followupId] = Followup(
      followupId: existing.followupId,
      serverReportId: existing.serverReportId,
      userId: existing.userId,
      content: content,
      syncStatus: existing.syncStatus,
      createdAt: existing.createdAt,
      updatedAt: DateTime.utc(2026, 12, 12, 9, 0),
    );
    return true;
  }

  @override
  Future<bool> deleteFollowup(String followupId) async {
    deletedIds.add(followupId);
    return items.remove(followupId) != null;
  }

  @override
  Future<({String path, int sizeBytes})> prepareAndPersistPhoto(
    Uint8List bytes,
  ) async {
    if (nextError != null) {
      final err = nextError!;
      nextError = null;
      throw err;
    }
    return (path: '/tmp/followup-photo-${++_seq}.jpg', sizeBytes: bytes.length);
  }

  @override
  Future<QuotaUsage> getUnsentUsage(String userId) async =>
      QuotaUsage(itemCount: items.length, byteCount: 0);
}

class _CountingHistoryPort extends FakeHistoryPort {
  _CountingHistoryPort(super.kind, {super.items});

  int restoreCalls = 0;
  Object? nextRestoreError;
  String? nextCursor;

  @override
  Future<String?> restorePage(String userId, {String? cursor}) async {
    restoreCalls++;
    if (nextRestoreError != null) {
      final err = nextRestoreError!;
      nextRestoreError = null;
      throw err;
    }
    return nextCursor;
  }
}

FeedPost _samplePost({
  required String id,
  String category = 'Lubang',
  String severity = 'Parah',
  String? regionName = 'Jl. Sudirman, Padang',
  String displayName = 'Budi Santoso',
  RoadCondition roadCondition = RoadCondition.masihRusak,
  int followupCount = 2,
  String? description = 'Lubang dalam di tengah lajur kiri.',
}) {
  final t = DateTime.utc(2026, 12, 12, 7, 30);
  return FeedPost(
    serverReportId: id,
    userId: 'user-owner',
    displayName: displayName,
    category: category,
    severity: severity,
    description: description,
    regionName: regionName,
    latitude: -0.9471,
    longitude: 100.3543,
    roadCondition: roadCondition,
    followupCount: followupCount,
    createdAt: t,
    cachedAt: t,
  );
}

Widget _wrapApp(Widget child) {
  return MaterialApp(theme: AppTheme.light, home: child);
}

void main() {
  group('M4-B TimelineTab', () {
    testWidgets(
      'renders FR-21 fields, coordinate fallback, offline banner, pagination, and filters',
      (tester) async {
        final timelineRepo = _FakeTimelineRepository();
        final followupRepo = _FakeFollowupRepository();

        final post1 = _samplePost(
          id: 'srv-1',
          category: 'Lubang',
          severity: 'Parah',
          regionName: 'Jl. Sudirman, Padang',
          displayName: 'Budi Santoso',
          roadCondition: RoadCondition.sedangDiperbaiki,
          followupCount: 3,
        );
        final post2 = _samplePost(
          id: 'srv-2',
          category: 'Retak',
          severity: 'Ringan',
          regionName: null,
          displayName: 'Siti Aminah',
          roadCondition: RoadCondition.masihRusak,
          followupCount: 0,
        );
        final post3 = _samplePost(
          id: 'srv-3',
          category: 'Amblas',
          severity: 'Sangat Parah',
          regionName: 'Jl. Khatib Sulaiman',
          displayName: 'Andi Wijaya',
          roadCondition: RoadCondition.sudahDiperbaiki,
          followupCount: 1,
        );

        timelineRepo.onFetchTimeline = (filter, cursor, limit) async {
          if (filter.category == 'Lubang') {
            return TimelinePage(items: [post1], fromCache: false);
          }
          if (cursor == 'cursor-p2') {
            return TimelinePage(
              items: [post3],
              nextCursor: null,
              fromCache: false,
            );
          }
          return TimelinePage(
            items: [post1, post2],
            nextCursor: 'cursor-p2',
            fromCache: true,
            lastSyncedAt: DateTime.utc(2026, 12, 12, 6, 0),
          );
        };

        await tester.pumpWidget(
          _wrapApp(
            Scaffold(
              body: TimelineTab(
                timelineRepository: timelineRepo,
                followupRepository: followupRepo,
                currentUserId: 'user-a',
                tileProvider: _MemoryTiles(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Offline cache banner (FR-22)
        expect(find.textContaining('Mode offline'), findsOneWidget);

        // FR-21 card fields & coordinate fallback when regionName is null
        expect(find.text('Lubang'), findsOneWidget);
        expect(find.text('Parah'), findsOneWidget);
        expect(find.text('Jl. Sudirman, Padang'), findsOneWidget);
        expect(find.textContaining('Budi Santoso'), findsOneWidget);
        expect(find.text('SEDANG DIPERBAIKI'), findsOneWidget);
        expect(find.text('3 tindak lanjut'), findsOneWidget);

        expect(find.text('Retak'), findsOneWidget);
        expect(find.textContaining('-0.9471'), findsOneWidget);

        // Pagination (FR-21)
        await tester.ensureVisible(find.text('Muat lebih banyak'));
        await tester.tap(find.text('Muat lebih banyak'));
        await tester.pumpAndSettle();

        expect(find.text('Amblas'), findsOneWidget);
        expect(
          timelineRepo.timelineCalls.any((c) => c.cursor == 'cursor-p2'),
          isTrue,
        );

        // Filter category (FR-24)
        await tester.tap(
          find.byKey(const ValueKey('timeline-filter-category')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lubang').last);
        await tester.pumpAndSettle();

        expect(
          timelineRepo.timelineCalls.last.filter.category,
          equals('Lubang'),
        );
        expect(find.text('Retak'), findsNothing);
        expect(find.text('Reset'), findsOneWidget);

        // Reset filter
        await tester.tap(find.text('Reset'));
        await tester.pumpAndSettle();
        expect(timelineRepo.timelineCalls.last.filter.category, isNull);

        // Tap card opens PublicReportDetailScreen (FR-23)
        timelineRepo.onFetchDetail = (id) async => ReportPublicDetail(
          post: post1,
          followups: const [],
          fromCache: false,
        );
        await tester.tap(find.text('Jl. Sudirman, Padang'));
        await tester.pumpAndSettle();
        expect(find.byType(PublicReportDetailScreen), findsOneWidget);
      },
    );

    testWidgets('shows ErrorView on failure and retries cleanly', (
      tester,
    ) async {
      final timelineRepo = _FakeTimelineRepository();
      final followupRepo = _FakeFollowupRepository();
      var attempts = 0;

      timelineRepo.onFetchTimeline = (filter, cursor, limit) async {
        attempts++;
        if (attempts == 1) {
          throw const ApiFailure(
            code: 'NO_NETWORK',
            message: 'Tidak ada koneksi dan cache kosong.',
            kind: ApiFailureKind.transient,
          );
        }
        return TimelinePage(
          items: [_samplePost(id: 'srv-retry')],
          fromCache: false,
        );
      };

      await tester.pumpWidget(
        _wrapApp(
          Scaffold(
            body: TimelineTab(
              timelineRepository: timelineRepo,
              followupRepository: followupRepo,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ErrorView), findsOneWidget);
      await tester.tap(find.text('Coba Lagi'));
      await tester.pumpAndSettle();

      expect(find.text('Lubang'), findsOneWidget);
    });
  });

  group('FR-23 PublicReportDetailScreen', () {
    testWidgets(
      'displays map, read-only road condition, chronological followups, edit gating, and add button',
      (tester) async {
        final timelineRepo = _FakeTimelineRepository();
        final followupRepo = _FakeFollowupRepository();
        final post = _samplePost(
          id: 'srv-detail',
          roadCondition: RoadCondition.sedangDiperbaiki,
        );

        final ownDraft = Followup(
          followupId: 'fu-own-draft',
          serverReportId: 'srv-detail',
          userId: 'user-a',
          displayName: 'Daffa',
          content: const FollowupContent(
            roadCondition: RoadCondition.sedangDiperbaiki,
            note: 'Sedang ditambal aspal.',
          ),
          syncStatus: SyncStatus.draft,
          createdAt: DateTime.utc(2026, 12, 12, 8, 0),
          updatedAt: DateTime.utc(2026, 12, 12, 8, 0),
        );
        final otherSent = Followup(
          followupId: 'fu-other',
          serverReportId: 'srv-detail',
          serverFollowupId: 'srv-fu-1',
          userId: 'user-b',
          displayName: 'Rina',
          content: const FollowupContent(
            roadCondition: RoadCondition.masihRusak,
            note: 'Masih berlubang besar.',
          ),
          syncStatus: SyncStatus.terkirim,
          createdAt: DateTime.utc(2026, 12, 12, 7, 45),
          updatedAt: DateTime.utc(2026, 12, 12, 7, 45),
          cachedAt: DateTime.utc(2026, 12, 12, 8, 10),
        );

        timelineRepo.onFetchDetail = (id) async => ReportPublicDetail(
          post: post,
          followups: [otherSent, ownDraft],
          fromCache: false,
        );

        await tester.pumpWidget(
          _wrapApp(
            PublicReportDetailScreen(
              serverReportId: 'srv-detail',
              timelineRepository: timelineRepo,
              followupRepository: followupRepo,
              currentUserId: 'user-a',
              tileProvider: _MemoryTiles(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Detail Laporan Publik'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('Lubang dalam di tengah lajur kiri.'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('Lubang dalam di tengah lajur kiri.'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('Tindak Lanjut (2)'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('Tindak Lanjut (2)'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('Sedang ditambal aspal.'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('Masih berlubang besar.'), findsOneWidget);
        expect(find.text('Sedang ditambal aspal.'), findsOneWidget);

        // Only own editable draft gets an Edit button (FR-27)
        expect(
          find.byKey(const ValueKey('edit-followup-fu-own-draft')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('edit-followup-fu-other')),
          findsNothing,
        );

        // Add followup CTA opens FollowupFormScreen (FR-25)
        await tester.tap(find.text('Tambah Tindak Lanjut'));
        await tester.pumpAndSettle();
        expect(find.byType(FollowupFormScreen), findsOneWidget);
      },
    );
  });

  group('M4-C FollowupFormScreen', () {
    testWidgets(
      'saves incomplete draft offline, validates road condition on submit, attaches optional photo, and handles quota errors',
      (tester) async {
        final followupRepo = _FakeFollowupRepository();

        // 1) Incomplete draft save allowed offline (FR-25)
        await tester.pumpWidget(
          _wrapApp(
            FollowupFormScreen(
              serverReportId: 'srv-1',
              followupRepository: followupRepo,
              pickPhotoBytes: (_) async => Uint8List.fromList([1, 2, 3, 4]),
            ),
          ),
        );

        await tester.enterText(
          find.byKey(const ValueKey('followup-note-field')),
          'Draft sementara tanpa kondisi',
        );
        await tester.ensureVisible(find.text('Simpan Draft'));
        await tester.tap(find.text('Simpan Draft'));
        await tester.pumpAndSettle();

        expect(followupRepo.createdDrafts, hasLength(1));
        expect(followupRepo.createdDrafts.first.content.roadCondition, isNull);
        expect(
          followupRepo.createdDrafts.first.content.note,
          equals('Draft sementara tanpa kondisi'),
        );

        // 2) Submit requires RoadCondition + supports photo + quota error keeps draft safe
        await tester.pumpWidget(
          _wrapApp(
            FollowupFormScreen(
              key: const ValueKey('form-submit-case'),
              serverReportId: 'srv-1',
              followupRepository: followupRepo,
              pickPhotoBytes: (_) async => Uint8List.fromList([9, 8, 7, 6]),
            ),
          ),
        );

        await tester.ensureVisible(find.text('Kirim Tindak Lanjut'));
        await tester.tap(find.text('Kirim Tindak Lanjut'));
        await tester.pumpAndSettle();
        expect(find.byType(ErrorBanner), findsOneWidget);
        expect(followupRepo.submitted, isEmpty);

        // Select RoadCondition + attach photo from gallery
        await tester.ensureVisible(find.text('Sudah Diperbaiki'));
        await tester.tap(find.text('Sudah Diperbaiki'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Galeri'));
        await tester.tap(find.text('Galeri'));
        await tester.pumpAndSettle();

        // Simulate quota exceeded on first submit -> ErrorBanner shown, user stays on form
        followupRepo.nextError = StateError(
          'Kuota penyimpanan lokal penuh (maks 100 item / 500 MB).',
        );
        await tester.ensureVisible(find.text('Kirim Tindak Lanjut'));
        await tester.tap(find.text('Kirim Tindak Lanjut'));
        await tester.pumpAndSettle();
        expect(find.byType(ErrorBanner), findsOneWidget);
        expect(
          find.textContaining('Kuota penyimpanan lokal penuh'),
          findsOneWidget,
        );

        // Retry submit succeeds
        await tester.ensureVisible(find.text('Kirim Tindak Lanjut'));
        await tester.tap(find.text('Kirim Tindak Lanjut'));
        await tester.pumpAndSettle();
        expect(followupRepo.submitted, hasLength(1));
        expect(
          followupRepo.submitted.first.content.roadCondition,
          equals(RoadCondition.sudahDiperbaiki),
        );
        expect(followupRepo.submitted.first.content.photoLocalPath, isNotNull);
      },
    );

    testWidgets(
      'supports edit and confirmed delete for editable followup and locks sent followup',
      (tester) async {
        final followupRepo = _FakeFollowupRepository();
        final existing = Followup(
          followupId: 'fu-edit-1',
          serverReportId: 'srv-1',
          userId: 'user-a',
          content: const FollowupContent(
            roadCondition: RoadCondition.masihRusak,
            note: 'Catatan lama',
          ),
          syncStatus: SyncStatus.gagalTerkirim,
          createdAt: DateTime.utc(2026, 12, 12, 8, 0),
          updatedAt: DateTime.utc(2026, 12, 12, 8, 0),
          lastErrorMessage: 'Timeout server',
        );
        followupRepo.items[existing.followupId] = existing;

        await tester.pumpWidget(
          _wrapApp(
            FollowupFormScreen(
              serverReportId: 'srv-1',
              followupRepository: followupRepo,
              initialFollowup: existing,
            ),
          ),
        );

        // Tap Hapus -> Cancel keeps item
        await tester.ensureVisible(find.text('Hapus Tindak Lanjut'));
        await tester.tap(find.text('Hapus Tindak Lanjut'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Batal'));
        await tester.pumpAndSettle();
        expect(followupRepo.deletedIds, isEmpty);

        // Tap Hapus -> Confirm deletes item
        await tester.tap(find.text('Hapus Tindak Lanjut'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Hapus'));
        await tester.pumpAndSettle();
        expect(followupRepo.deletedIds, equals(['fu-edit-1']));

        // Locked followup cannot be edited or deleted (FR-27)
        final locked = Followup(
          followupId: 'fu-locked',
          serverReportId: 'srv-1',
          userId: 'user-a',
          content: const FollowupContent(
            roadCondition: RoadCondition.masihRusak,
          ),
          syncStatus: SyncStatus.menungguSinyal,
          createdAt: DateTime.utc(2026, 12, 12, 8, 0),
          updatedAt: DateTime.utc(2026, 12, 12, 8, 0),
        );
        await tester.pumpWidget(
          _wrapApp(
            FollowupFormScreen(
              key: const ValueKey('form-locked-case'),
              serverReportId: 'srv-1',
              followupRepository: followupRepo,
              initialFollowup: locked,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('tidak dapat diubah'), findsOneWidget);
        expect(find.text('Hapus Tindak Lanjut'), findsNothing);
      },
    );
  });

  group('M4-D CombinedHistoryScreen', () {
    testWidgets(
      'merges reports and followups, filters by status/kind, updates queue indicator, and requires checkbox+confirmation for failed batch retry',
      (tester) async {
        final session = FakeSessionPort(
          initialSession: SessionSnapshot(
            userId: 'user-a',
            accessTokenExpiresAt: DateTime.utc(2026, 12, 12, 10, 0),
            offlineSessionExpiresAt: DateTime.utc(2027, 1, 10, 10, 0),
            sessionGeneration: 1,
          ),
        );
        final sync = FakeSyncPort();
        final accountPort = FakeAccountDataPort()..unsentByUser['user-a'] = 2;

        final reportHistory = _CountingHistoryPort(
          SyncKind.report,
          items: [
            HistoryItem(
              kind: SyncKind.report,
              clientUuid: 'rep-1',
              syncStatus: SyncStatus.menungguSinyal,
              timestamp: DateTime.utc(2026, 12, 12, 9, 0),
              title: 'Lubang · Parah',
              subtitle: 'Menunggu koneksi stabil',
            ),
          ],
        );
        final followupHistory = _CountingHistoryPort(
          SyncKind.followup,
          items: [
            HistoryItem(
              kind: SyncKind.followup,
              clientUuid: 'fu-fail-1',
              syncStatus: SyncStatus.gagalTerkirim,
              timestamp: DateTime.utc(2026, 12, 12, 10, 0),
              title: 'Tindak Lanjut · Masih Rusak',
              subtitle: 'Server timeout setelah 3 percobaan',
            ),
            HistoryItem(
              kind: SyncKind.followup,
              clientUuid: 'fu-sent-1',
              syncStatus: SyncStatus.terkirim,
              timestamp: DateTime.utc(2026, 12, 12, 8, 0),
              serverId: 'srv-fu-1',
              title: 'Tindak Lanjut · Sudah Diperbaiki',
            ),
          ],
        );

        final service = CombinedHistoryService(
          reportHistory: reportHistory,
          followupHistory: followupHistory,
          session: session,
          sync: sync,
          accountDataPorts: [accountPort],
        );

        await tester.pumpWidget(
          _wrapApp(Scaffold(body: CombinedHistoryScreen(service: service))),
        );
        await tester.pumpAndSettle();

        // Shows merged items + unsent queue count (FR-17, FR-20)
        expect(find.text('Lubang · Parah'), findsOneWidget);
        expect(find.text('Tindak Lanjut · Masih Rusak'), findsOneWidget);
        expect(find.text('Server timeout setelah 3 percobaan'), findsOneWidget);
        expect(find.textContaining('2 belum terkirim'), findsOneWidget);

        // Live queue stream update
        sync.emitState(
          const QueueState(pendingCount: 1, sendingCount: 1, failedCount: 1),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('3 belum terkirim'), findsOneWidget);

        // "Kirim Semua" triggers sync.trigger WITHOUT retrying failed items automatically
        await tester.tap(find.text('Kirim Semua'));
        await tester.pumpAndSettle();
        expect(sync.triggeredUsers, equals(['user-a']));
        expect(sync.retriedItems, isEmpty);

        // Failed item batch retry requires checkbox + confirmation (Keputusan Teknis line 69)
        await tester.tap(find.byKey(const ValueKey('select-failed-fu-fail-1')));
        await tester.pumpAndSettle();
        expect(find.text('Kirim Ulang Terpilih (1)'), findsOneWidget);

        await tester.tap(find.text('Kirim Ulang Terpilih (1)'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Batal'));
        await tester.pumpAndSettle();
        expect(sync.retriedItems, isEmpty);

        await tester.tap(find.text('Kirim Ulang Terpilih (1)'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Ya, Kirim Ulang'));
        await tester.pumpAndSettle();
        expect(sync.retriedItems, equals([(SyncKind.followup, 'fu-fail-1')]));

        // Single-item manual retry button on failed item (FR-15)
        await tester.tap(find.byKey(const ValueKey('retry-failed-fu-fail-1')));
        await tester.pumpAndSettle();
        expect(sync.retriedItems, hasLength(2));

        // Filter by kind: Laporan only
        await tester.tap(find.byKey(const ValueKey('history-kind-report')));
        await tester.pumpAndSettle();
        expect(find.text('Lubang · Parah'), findsOneWidget);
        expect(find.text('Tindak Lanjut · Masih Rusak'), findsNothing);

        // Reset kind to Semua, filter by status Terkirim (FR-18)
        await tester.tap(find.byKey(const ValueKey('history-kind-all')));
        await tester.pumpAndSettle();
        final sentChip = find.byKey(const ValueKey('history-status-TERKIRIM'));
        await tester.ensureVisible(sentChip);
        await tester.tap(sentChip);
        await tester.pumpAndSettle();
        expect(find.text('Tindak Lanjut · Sudah Diperbaiki'), findsOneWidget);
        expect(find.text('Lubang · Parah'), findsNothing);

        // Pull-to-refresh offline error keeps local items intact and shows notice
        reportHistory.nextRestoreError = const ApiFailure(
          code: 'NO_NETWORK',
          message: 'Tidak ada koneksi internet.',
          kind: ApiFailureKind.transient,
        );
        await tester.drag(find.byType(ListView).first, const Offset(0, 300));
        await tester.pumpAndSettle();
        expect(reportHistory.restoreCalls, equals(1));
        expect(find.text('Tindak Lanjut · Sudah Diperbaiki'), findsOneWidget);
        expect(find.byType(ErrorBanner), findsOneWidget);

        await session.dispose();
        await sync.dispose();
      },
    );
  });
}
