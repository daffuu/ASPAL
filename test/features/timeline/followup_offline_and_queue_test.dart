import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/features/reports/data/report_photos.dart';
import 'package:aspal/features/timeline/data/feed_local_data_source.dart';
import 'package:aspal/features/timeline/data/followup_local_data_source.dart';
import 'package:aspal/features/timeline/data/followup_queue_adapter.dart';
import 'package:aspal/features/timeline/data/followup_repository_impl.dart';
import 'package:aspal/features/timeline/domain/models/feed_post.dart';
import 'package:aspal/features/timeline/domain/models/followup.dart';
import 'package:aspal/features/timeline/domain/models/road_condition.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';
import 'timeline_test_db.dart';

/// Quota fake yang bisa menolak reservasi untuk menguji batas 100 item / 500 MB.
class _CappedQuotaPort extends FakeStorageQuotaPort {
  static const int maxItems = 100;
  static const int maxBytes = 500000000;
  int activeReservations = 0;

  @override
  Future<String> reserve(String userId, {int items = 1, int bytes = 0}) async {
    final current = await usage(userId);
    if (current.itemCount + items > maxItems ||
        current.byteCount + bytes > maxBytes) {
      throw StateError('Batas kuota penyimpanan lokal tercapai.');
    }
    activeReservations++;
    return super.reserve(userId, items: items, bytes: bytes);
  }

  @override
  Future<void> commitReservation(String reservationId) async {
    activeReservations--;
    return super.commitReservation(reservationId);
  }

  @override
  Future<void> releaseReservation(String reservationId) async {
    activeReservations--;
    return super.releaseReservation(reservationId);
  }
}

Future<Uint8List> _samplePngBytes() async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    const ui.Rect.fromLTWH(0, 0, 8, 8),
    ui.Paint()..color = const ui.Color(0xFF1E3A8A),
  );
  final image = await recorder.endRecording().toImage(8, 8);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late AppDatabase store;
  late FollowupLocalDataSource local;
  late FeedLocalDataSource feed;
  late FakeSessionPort session;
  late FakeSyncPort sync;
  late _CappedQuotaPort quota;
  late FakeClock clock;
  late FollowupRepositoryImpl repo;
  late FollowupQueueAdapter adapter;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('aspal_m4c_');
    store = createTimelineTestStore(path.join(tempDir.path, 'aspal.db'));
    local = FollowupLocalDataSource(() => store.database);
    feed = FeedLocalDataSource(() => store.database);
    session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserB(generation: 1),
    );
    sync = FakeSyncPort();
    quota = _CappedQuotaPort();
    clock = FakeClock(TestFixtures.baseTime);
    repo = FollowupRepositoryImpl(
      local: local,
      session: session,
      quota: quota,
      sync: sync,
      photos: ReportPhotos(supportDirectory: () async => tempDir),
      now: clock.now,
    );
    adapter = FollowupQueueAdapter(
      local: local,
      feed: feed,
      session: session,
      now: clock.now,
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
    'FollowupRepositoryImpl (M4-C offline CRUD, photo, quota, ownership)',
    () {
      test('creates offline draft with stable UUID, edits, submits, triggers sync, and locks', () async {
        final draft = await repo.createDraft('srv-rpt-001');
        expect(
          draft.followupId,
          matches(
            RegExp(
              r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
            ),
          ),
        );
        expect(draft.syncStatus, SyncStatus.draft);
        expect(draft.userId, TestFixtures.userBId);
        expect(sync.triggeredUsers, isEmpty);

        // Draft tanpa roadCondition tidak bisa dikirim.
        await expectLater(
          repo.submitFollowup(
            'srv-rpt-001',
            const FollowupContent(note: 'Belum pilih kondisi'),
            followupId: draft.followupId,
          ),
          throwsFormatException,
        );

        // Simpan foto opsional melalui helper foto bersama.
        final savedPhoto = await repo.prepareAndPersistPhoto(
          await _samplePngBytes(),
        );
        expect(savedPhoto.sizeBytes, greaterThan(0));
        expect(savedPhoto.sizeBytes, lessThanOrEqualTo(2000000));
        expect(await File(savedPhoto.path).exists(), isTrue);

        // Submit draft memakai UUID sama -> MENUNGGU_SINYAL & trigger sync.
        final submitted = await repo.submitFollowup(
          'srv-rpt-001',
          FollowupContent(
            roadCondition: RoadCondition.sedangDiperbaiki,
            note: 'Sedang ditambal',
            photoLocalPath: savedPhoto.path,
            photoSizeBytes: savedPhoto.sizeBytes,
          ),
          followupId: draft.followupId,
        );
        expect(submitted.followupId, draft.followupId);
        expect(submitted.syncStatus, SyncStatus.menungguSinyal);
        expect(sync.triggeredUsers, [TestFixtures.userBId]);

        // Terkunci saat MENUNGGU_SINYAL: tidak bisa edit atau hapus.
        expect(
          await repo.updateFollowup(
            draft.followupId,
            const FollowupContent(roadCondition: RoadCondition.sudahDiperbaiki),
          ),
          isFalse,
        );
        expect(await repo.deleteFollowup(draft.followupId), isFalse);

        final usage = await repo.getUnsentUsage(TestFixtures.userBId);
        expect(usage.itemCount, 1);
        expect(usage.byteCount, greaterThan(savedPhoto.sizeBytes));

        // Provider kuota gabungan yang kompatibel dengan ReportQuota (Hasyfi).
        final quotaItems = await followupQuotaItems(
          await store.database,
          TestFixtures.userBId,
        );
        expect(quotaItems.single.payload['followup_id'], draft.followupId);
        expect(quotaItems.single.files[savedPhoto.path], savedPhoto.sizeBytes);
      });

      test('rejects creation when shared StorageQuotaPort item or byte cap is reached without deleting drafts', () async {
        final existing = await repo.createDraft('srv-rpt-001');
        quota.setUsage(TestFixtures.userBId, 100, 1024);

        await expectLater(repo.createDraft('srv-rpt-002'), throwsStateError);
        expect(quota.activeReservations, 0);

        // Uji batas 500 MB (500.000.000 byte) saat item masih di bawah 100.
        quota.setUsage(TestFixtures.userBId, 10, 500000000);
        await expectLater(repo.createDraft('srv-rpt-003'), throwsStateError);
        expect(quota.activeReservations, 0);
        expect(
          (await repo.getFollowupsByUser()).single.followupId,
          existing.followupId,
        );
      });

      test(
        'isolates accounts on session switch and blocks sessionless access',
        () async {
          final fuB = await repo.createDraft('srv-rpt-001');

          session.emitSession(TestFixtures.sessionUserA());
          expect(await repo.getFollowupById(fuB.followupId), isNull);
          expect(await repo.getFollowupsByUser(), isEmpty);
          expect(await repo.deleteFollowup(fuB.followupId), isFalse);

          await session.signOut();
          await expectLater(repo.createDraft('srv-rpt-001'), throwsStateError);
          await expectLater(repo.getFollowupsByUser(), throwsStateError);
        },
      );

      test(
        're-queuing a failed followup calls SyncPort.retry and keeps UUID',
        () async {
          final submitted = await repo.submitFollowup(
            'srv-rpt-001',
            const FollowupContent(roadCondition: RoadCondition.masihRusak),
          );
          final claim = (await adapter.claimNextDue(
            TestFixtures.userBId,
            clock.now(),
            const Duration(minutes: 2),
            1,
          ))!;
          await adapter.markFailed(claim, TestFixtures.validation422);

          final retried = await repo.submitFollowup(
            'srv-rpt-001',
            const FollowupContent(
              roadCondition: RoadCondition.sedangDiperbaiki,
              note: 'Perbaikan payload',
            ),
            followupId: submitted.followupId,
          );
          expect(retried.followupId, submitted.followupId);
          expect(retried.syncStatus, SyncStatus.menungguSinyal);
          expect(sync.retriedItems, [
            (SyncKind.followup, submitted.followupId),
          ]);
        },
      );
    },
  );

  group('FollowupQueueAdapter (P0 QueueAdapter contract)', () {
    test('satisfies claimDue, claimNextDue, recoverExpiredClaims, releaseClaim, markRetry, markSent, and cache update', () async {
      await feed.upsertPosts(TestFixtures.userBId, [
        FeedPost(
          serverReportId: 'srv-rpt-001',
          userId: TestFixtures.userAId,
          displayName: 'Hasyfi',
          category: 'Lubang',
          severity: 'Parah',
          latitude: -0.9471,
          longitude: 100.3543,
          roadCondition: RoadCondition.masihRusak,
          createdAt: clock.now(),
          cachedAt: clock.now(),
        ),
      ]);

      final photoFile = File(path.join(tempDir.path, 'fu_orig.photo'));
      await photoFile.writeAsBytes(Uint8List(128), flush: true);
      final thumbFile = File(path.join(tempDir.path, 'fu_thumb.jpg'));
      await thumbFile.writeAsBytes(Uint8List(32), flush: true);

      final queued = await repo.submitFollowup(
        'srv-rpt-001',
        FollowupContent(
          roadCondition: RoadCondition.sudahDiperbaiki,
          note: 'Selesai diaspal',
          photoLocalPath: photoFile.path,
          thumbnailPath: thumbFile.path,
          photoSizeBytes: 128,
        ),
      );

      expect(adapter.kind, SyncKind.followup);
      expect(await adapter.countPending(TestFixtures.userBId), 1);

      final dueList = await adapter.claimDue(
        TestFixtures.userBId,
        clock.now(),
        const Duration(minutes: 2),
      );
      expect(dueList.single.clientUuid, queued.followupId);
      expect(dueList.single.payload.containsKey('user_id'), isFalse);

      final claim1 = (await adapter.claimNextDue(
        TestFixtures.userBId,
        clock.now(),
        const Duration(minutes: 2),
        1,
      ))!;
      expect(claim1.item.syncStatus, SyncStatus.mengirim);
      expect(
        await adapter.claimNextDue(
          TestFixtures.userBId,
          clock.now(),
          const Duration(minutes: 2),
          1,
        ),
        isNull,
      );

      // Lease kedaluwarsa -> pulih ke MENUNGGU_SINYAL tanpa kurangi jatah retry.
      clock.advance(const Duration(minutes: 3));
      expect(
        await adapter.recoverExpiredClaims(TestFixtures.userBId, clock.now()),
        1,
      );
      expect((await repo.getFollowupById(queued.followupId))!.retryCount, 0);

      // Release claim (offline/sesi) juga tidak mengurangi jatah retry.
      session.emitSession(TestFixtures.sessionUserB(generation: 2));
      expect(
        await adapter.claimNextDue(
          TestFixtures.userBId,
          clock.now(),
          const Duration(minutes: 2),
          1,
        ),
        isNull,
      );
      final claim2 = (await adapter.claimNextDue(
        TestFixtures.userBId,
        clock.now(),
        const Duration(minutes: 2),
        2,
      ))!;
      await adapter.releaseClaim(claim2);
      expect((await repo.getFollowupById(queued.followupId))!.retryCount, 0);

      // Transient error -> markRetry 30 detik.
      final claim3 = (await adapter.claimNextDue(
        TestFixtures.userBId,
        clock.now(),
        const Duration(minutes: 2),
        2,
      ))!;
      final retryAt = clock.now().add(const Duration(seconds: 30));
      await adapter.markRetry(
        claim3,
        TestFixtures.serverUnavailable503,
        retryAt,
      );
      expect(
        await adapter.claimNextDue(
          TestFixtures.userBId,
          clock.now().add(const Duration(seconds: 10)),
          const Duration(minutes: 2),
          2,
        ),
        isNull,
      );

      // Setelah 30 detik -> claim lagi -> markSent sukses + hapus foto asli + update feed_posts.
      clock.advance(const Duration(seconds: 30));
      final claim4 = (await adapter.claimNextDue(
        TestFixtures.userBId,
        clock.now(),
        const Duration(minutes: 2),
        2,
      ))!;
      await adapter.markSent(
        claim4,
        SyncReceipt(
          clientUuid: queued.followupId,
          serverId: 'srv-fu-77',
          syncedAt: clock.now(),
          photoRemoteUrl: '/api/v1/media/fu-77',
          thumbnailUrl: '/cache/fu-77-thumb.jpg',
          roadCondition: 'SUDAH_DIPERBAIKI',
        ),
      );

      final sent = (await repo.getFollowupById(queued.followupId))!;
      expect(sent.syncStatus, SyncStatus.terkirim);
      expect(sent.serverFollowupId, 'srv-fu-77');
      expect(sent.content.thumbnailPath, thumbFile.path);
      expect(await photoFile.exists(), isFalse);
      expect(await thumbFile.exists(), isTrue);
      expect(await adapter.countPending(TestFixtures.userBId), 0);

      final post = (await feed.getPostByServerId(
        TestFixtures.userBId,
        'srv-rpt-001',
      ))!;
      expect(post.roadCondition, RoadCondition.sudahDiperbaiki);
    });
  });
}
