import 'dart:io';
import 'dart:typed_data';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/features/auth/data/datasources/composite_account_local_data_gateway.dart';
import 'package:aspal/features/timeline/data/combined_history_service.dart';
import 'package:aspal/features/timeline/data/feed_local_data_source.dart';
import 'package:aspal/features/timeline/data/followup_account_data_adapter.dart';
import 'package:aspal/features/timeline/data/followup_history_adapter.dart';
import 'package:aspal/features/timeline/data/followup_local_data_source.dart';
import 'package:aspal/features/timeline/domain/models/feed_post.dart';
import 'package:aspal/features/timeline/domain/models/followup.dart';
import 'package:aspal/features/timeline/domain/models/road_condition.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';
import 'timeline_test_db.dart';

class _OrderRecordingSyncPort extends FakeSyncPort {
  final List<String> events = [];

  @override
  Future<void> pauseAndDrain(String userId) async {
    events.add('pause:$userId');
    await super.pauseAndDrain(userId);
  }

  @override
  Future<void> retry(SyncKind kind, String clientUuid) async {
    events.add('retry:${kind.name}:$clientUuid');
    await super.retry(kind, clientUuid);
  }

  @override
  Future<void> resume(String userId) async {
    events.add('resume:$userId');
    await super.resume(userId);
  }

  @override
  Future<void> trigger(String userId) async {
    events.add('trigger:$userId');
    await super.trigger(userId);
  }
}

Followup _followup(
  String id, {
  required String userId,
  String serverReportId = 'srv-rpt-001',
  String? serverFollowupId,
  RoadCondition? roadCondition = RoadCondition.sedangDiperbaiki,
  String? note,
  String? photoLocalPath,
  int? photoSizeBytes,
  SyncStatus syncStatus = SyncStatus.draft,
  DateTime? createdAt,
  String? lastErrorMessage,
}) {
  final time = createdAt ?? TestFixtures.baseTime;
  return Followup(
    followupId: id,
    serverReportId: serverReportId,
    serverFollowupId: serverFollowupId,
    userId: userId,
    content: FollowupContent(
      roadCondition: roadCondition,
      note: note,
      photoLocalPath: photoLocalPath,
      photoSizeBytes: photoSizeBytes,
    ),
    syncStatus: syncStatus,
    createdAt: time,
    updatedAt: time,
    lastErrorMessage: lastErrorMessage,
  );
}

Future<File> _writeFile(Directory dir, String name, int bytes) async {
  final file = File(path.join(dir.path, name));
  await file.writeAsBytes(Uint8List(bytes), flush: true);
  return file;
}

void main() {
  late Directory tempDir;
  late AppDatabase store;
  late FollowupLocalDataSource local;
  late FeedLocalDataSource feed;
  late FakeSessionPort session;
  late FakeApiClient api;
  late FakeSyncPort sync;
  late FollowupAccountDataAdapter accountAdapter;
  late FollowupHistoryAdapter historyAdapter;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('aspal_m4d_');
    store = createTimelineTestStore(path.join(tempDir.path, 'aspal.db'));
    local = FollowupLocalDataSource(() => store.database);
    feed = FeedLocalDataSource(() => store.database);
    session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserB(generation: 1),
    );
    api = FakeApiClient();
    sync = FakeSyncPort();
    accountAdapter = FollowupAccountDataAdapter(followups: local, feed: feed);
    historyAdapter = FollowupHistoryAdapter(
      local: local,
      api: api,
      session: session,
    );
  });

  tearDown(() async {
    await store.close();
    await session.dispose();
    await sync.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group(
    'FollowupAccountDataAdapter (AccountDataPort & AccountLocalDataGateway)',
    () {
      test('counts only target account unsent followups and clears own followups, photos, and cache cleanly', () async {
        final photoA = await _writeFile(tempDir, 'fu_a.jpg', 100);
        final thumbA = await _writeFile(tempDir, 'feed_a.jpg', 80);
        final photoB = await _writeFile(tempDir, 'fu_b.jpg', 100);
        final thumbB = await _writeFile(tempDir, 'feed_b.jpg', 80);

        await local.insert(
          _followup(
            'fu-a-draft',
            userId: TestFixtures.userAId,
            photoLocalPath: photoA.path,
            photoSizeBytes: 100,
            syncStatus: SyncStatus.draft,
          ),
        );
        await local.insert(
          _followup(
            'fu-a-sent',
            userId: TestFixtures.userAId,
            syncStatus: SyncStatus.terkirim,
          ),
        );
        await local.insert(
          _followup(
            'fu-b-queued',
            userId: TestFixtures.userBId,
            photoLocalPath: photoB.path,
            photoSizeBytes: 100,
            syncStatus: SyncStatus.menungguSinyal,
          ),
        );
        await feed.upsertPosts(TestFixtures.userAId, [
          FeedPost(
            serverReportId: 'srv-1',
            userId: TestFixtures.userBId,
            displayName: 'Daffa',
            category: 'Lubang',
            severity: 'Parah',
            latitude: -0.94,
            longitude: 100.35,
            thumbnailPath: thumbA.path,
            createdAt: TestFixtures.baseTime,
            cachedAt: TestFixtures.baseTime,
          ),
        ]);
        await feed.upsertCachedFollowups(TestFixtures.userAId, [
          _followup(
            'pub-cached-other',
            userId: TestFixtures.userBId,
            syncStatus: SyncStatus.terkirim,
          ),
        ]);
        await feed.upsertPosts(TestFixtures.userBId, [
          FeedPost(
            serverReportId: 'srv-1',
            userId: TestFixtures.userAId,
            displayName: 'Hasyfi',
            category: 'Lubang',
            severity: 'Parah',
            latitude: -0.94,
            longitude: 100.35,
            thumbnailPath: thumbB.path,
            createdAt: TestFixtures.baseTime,
            cachedAt: TestFixtures.baseTime,
          ),
        ]);

        // Integrasi ke CompositeAccountLocalDataGateway milik modul Auth Zaki.
        final composite = CompositeAccountLocalDataGateway([
          MockAccountLocalDataGateway(
            initialUnsentCounts: {TestFixtures.userAId: 2},
          ),
          accountAdapter,
        ]);

        expect(await accountAdapter.countUnsent(TestFixtures.userAId), 1);
        expect(await composite.getUnsentItemCount(TestFixtures.userAId), 3);

        await composite.clearUserData(TestFixtures.userAId);

        expect(await accountAdapter.countUnsent(TestFixtures.userAId), 0);
        expect(await local.listOwned(TestFixtures.userAId), isEmpty);
        expect(await feed.listPosts(TestFixtures.userAId), isEmpty);
        expect(await photoA.exists(), isFalse);
        expect(await thumbA.exists(), isFalse);

        // Data dan cache akun B tidak tersentuh.
        expect(await accountAdapter.countUnsent(TestFixtures.userBId), 1);
        expect((await feed.listPosts(TestFixtures.userBId)).length, 1);
        expect(await photoB.exists(), isTrue);
        expect(await thumbB.exists(), isTrue);
      });
    },
  );

  group('FollowupHistoryAdapter (P0 HistoryPort)', () {
    test('listLocal filters by SyncStatus, surfaces error subtitle, and getDetail enforces active session isolation', () async {
      await local.insert(
        _followup(
          'fu-b-1',
          userId: TestFixtures.userBId,
          roadCondition: RoadCondition.masihRusak,
          note: 'Belum diperbaiki',
          syncStatus: SyncStatus.draft,
          createdAt: TestFixtures.baseTime,
        ),
      );
      await local.insert(
        _followup(
          'fu-b-2',
          userId: TestFixtures.userBId,
          roadCondition: RoadCondition.sudahDiperbaiki,
          syncStatus: SyncStatus.gagalTerkirim,
          lastErrorMessage: 'Server 503',
          createdAt: TestFixtures.baseTime.add(const Duration(minutes: 5)),
        ),
      );
      await local.insert(
        _followup(
          'fu-a-secret',
          userId: TestFixtures.userAId,
          note: 'Milik A',
          syncStatus: SyncStatus.draft,
        ),
      );

      expect(historyAdapter.kind, SyncKind.followup);

      final allB = await historyAdapter.listLocal(TestFixtures.userBId);
      expect(allB.map((i) => i.clientUuid), ['fu-b-2', 'fu-b-1']);
      expect(allB.first.title, 'Sudah Diperbaiki');
      expect(allB.first.subtitle, 'Server 503');

      final failedB = await historyAdapter.listLocal(
        TestFixtures.userBId,
        filter: SyncStatus.gagalTerkirim,
      );
      expect(failedB.single.clientUuid, 'fu-b-2');

      expect((await historyAdapter.getDetail('fu-b-1'))?.clientUuid, 'fu-b-1');
      // Akun B tidak boleh membaca detail milik Akun A.
      expect(await historyAdapter.getDetail('fu-a-secret'), isNull);

      await session.signOut();
      expect(await historyAdapter.getDetail('fu-b-1'), isNull);
    });

    test('restorePage imports TERKIRIM followups for target user, ignores reports/other users, and preserves local drafts', () async {
      await local.insert(
        _followup(
          'fu-local-draft',
          userId: TestFixtures.userBId,
          note: 'Draft lokal jangan ditimpa',
          syncStatus: SyncStatus.draft,
        ),
      );

      api.onRequest = (method, reqPath) {
        expect(method, 'GET');
        expect(reqPath, kHistoryRestorePath);
        return const ApiResponse(
          statusCode: 200,
          data: {
            'items': [
              {
                'kind': 'report',
                'report_id': 'rpt-ignore-1',
                'user_id': TestFixtures.userBId,
                'created_at': '2026-12-11T09:00:00Z',
              },
              {
                'kind': 'followup',
                'followup_id': 'fu-local-draft',
                'server_report_id': 'srv-rpt-001',
                'server_followup_id': 'srv-fu-old',
                'user_id': TestFixtures.userBId,
                'road_condition': 'SUDAH_DIPERBAIKI',
                'note': 'Jangan timpa draft lokal',
                'created_at': '2026-12-11T10:00:00Z',
              },
              {
                'kind': 'followup',
                'followup_id': 'fu-other-user',
                'server_report_id': 'srv-rpt-001',
                'server_followup_id': 'srv-fu-other',
                'user_id': TestFixtures.userAId,
                'road_condition': 'MASIH_RUSAK',
                'created_at': '2026-12-11T10:01:00Z',
              },
              {
                'kind': 'followup',
                'followup_id': 'fu-restored-99',
                'server_report_id': 'srv-rpt-002',
                'server_followup_id': 'srv-fu-99',
                'user_id': TestFixtures.userBId,
                'display_name': 'Daffa',
                'road_condition': 'SEDANG_DIPERBAIKI',
                'note': 'Dipulihkan setelah reinstall',
                'photo_remote_url': '/api/v1/media/fu-99',
                'created_at': '2026-12-11T10:02:00Z',
                'synced_at': '2026-12-11T10:03:00Z',
              },
            ],
            'next_cursor': 'cur-page-2',
          },
        );
      };

      final nextCursor = await historyAdapter.restorePage(
        TestFixtures.userBId,
        cursor: 'cur-page-1',
      );
      expect(nextCursor, 'cur-page-2');

      final localDraft = (await local.getById(
        TestFixtures.userBId,
        'fu-local-draft',
      ))!;
      expect(localDraft.syncStatus, SyncStatus.draft);
      expect(localDraft.content.note, 'Draft lokal jangan ditimpa');

      expect(
        await local.getById(TestFixtures.userBId, 'fu-other-user'),
        isNull,
      );

      final restored = (await local.getById(
        TestFixtures.userBId,
        'fu-restored-99',
      ))!;
      expect(restored.syncStatus, SyncStatus.terkirim);
      expect(restored.serverFollowupId, 'srv-fu-99');
      expect(restored.photoRemoteUrl, '/api/v1/media/fu-99');
    });
  });

  group(
    'CombinedHistoryService (M4-D combined history & queue aggregation)',
    () {
      test('merges report and followup histories newest-first, filters, retries, and sums unsent queue counts', () async {
        final fakeReportHistory = FakeHistoryPort(
          SyncKind.report,
          items: [
            HistoryItem(
              kind: SyncKind.report,
              clientUuid: 'rpt-1',
              syncStatus: SyncStatus.terkirim,
              timestamp: TestFixtures.baseTime.add(const Duration(minutes: 10)),
              serverId: 'srv-rpt-001',
              title: 'Lubang',
            ),
            HistoryItem(
              kind: SyncKind.report,
              clientUuid: 'rpt-2',
              syncStatus: SyncStatus.gagalTerkirim,
              timestamp: TestFixtures.baseTime.add(const Duration(minutes: 2)),
              title: 'Retak',
              subtitle: 'Timeout',
            ),
          ],
        );
        final fakeReportAccountData = FakeAccountDataPort()
          ..unsentByUser[TestFixtures.userBId] = 3;

        await local.insert(
          _followup(
            'fu-b-mid',
            userId: TestFixtures.userBId,
            roadCondition: RoadCondition.sedangDiperbaiki,
            syncStatus: SyncStatus.gagalTerkirim,
            lastErrorMessage: '503',
            createdAt: TestFixtures.baseTime.add(const Duration(minutes: 5)),
          ),
        );

        final service = CombinedHistoryService(
          reportHistory: fakeReportHistory,
          followupHistory: historyAdapter,
          session: session,
          sync: sync,
          accountDataPorts: [fakeReportAccountData, accountAdapter],
        );

        final merged = await service.listCombined();
        expect(merged.map((i) => i.clientUuid), ['rpt-1', 'fu-b-mid', 'rpt-2']);

        final onlyFailed = await service.listCombined(
          status: SyncStatus.gagalTerkirim,
        );
        expect(onlyFailed.map((i) => i.clientUuid), ['fu-b-mid', 'rpt-2']);

        final onlyFollowups = await service.listCombined(
          kind: SyncKind.followup,
        );
        expect(onlyFollowups.single.clientUuid, 'fu-b-mid');

        expect(
          (await service.getDetail(SyncKind.report, 'rpt-1'))?.title,
          'Lubang',
        );
        expect(
          (await service.getDetail(SyncKind.followup, 'fu-b-mid'))?.subtitle,
          '503',
        );

        expect(await service.countTotalUnsent(), 4);

        await service.retryItem(SyncKind.followup, 'fu-b-mid');
        await service.triggerSyncAll();
        expect(sync.retriedItems, [(SyncKind.followup, 'fu-b-mid')]);
        expect(sync.triggeredUsers, [TestFixtures.userBId]);

        api.onRequest = (_, _) => const ApiResponse(
          statusCode: 200,
          data: {'items': <Object>[], 'next_cursor': 'cur-next'},
        );
        final cursors = await service.restoreAll();
        expect(cursors.reportCursor, isNull);
        expect(cursors.followupCursor, 'cur-next');

        final states = <QueueState>[];
        final sub = service.queueStateChanges.listen(states.add);
        sync.emitState(const QueueState(pendingCount: 2, failedCount: 1));
        await Future<void>.delayed(Duration.zero);
        expect(states.single.totalUnsent, 3);
        await sub.cancel();

        await session.signOut();
        await expectLater(service.listCombined(), throwsStateError);
      });

      test('retryItems requeues all selected failed items before triggering a single batch sync', () async {
        final orderedSync = _OrderRecordingSyncPort();
        addTearDown(orderedSync.dispose);
        final service = CombinedHistoryService(
          reportHistory: FakeHistoryPort(SyncKind.report),
          followupHistory: historyAdapter,
          session: session,
          sync: orderedSync,
          accountDataPorts: [accountAdapter],
        );

        final selected = [
          HistoryItem(
            kind: SyncKind.report,
            clientUuid: 'rpt-fail-1',
            syncStatus: SyncStatus.gagalTerkirim,
            timestamp: TestFixtures.baseTime,
          ),
          HistoryItem(
            kind: SyncKind.followup,
            clientUuid: 'fu-fail-2',
            syncStatus: SyncStatus.gagalTerkirim,
            timestamp: TestFixtures.baseTime,
          ),
        ];

        await service.retryItems(selected);

        expect(orderedSync.events, [
          'pause:${TestFixtures.userBId}',
          'retry:report:rpt-fail-1',
          'retry:followup:fu-fail-2',
          'resume:${TestFixtures.userBId}',
          'trigger:${TestFixtures.userBId}',
        ]);
        expect(orderedSync.pausedUsers, isEmpty);
      });
    },
  );
}
