import 'dart:io';
import 'dart:typed_data';

import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/features/reports/domain/models/sync_status.dart';
import 'package:aspal/features/timeline/data/feed_local_data_source.dart';
import 'package:aspal/features/timeline/data/followup_local_data_source.dart';
import 'package:aspal/features/timeline/domain/models/feed_post.dart';
import 'package:aspal/features/timeline/domain/models/followup.dart';
import 'package:aspal/features/timeline/domain/models/road_condition.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'timeline_test_db.dart';

Future<Database> _openTestDb(String filePath, {int version = 3}) =>
    createTimelineTestStore(filePath, version: version).database;

FeedPost _post(
  String id, {
  String authorId = 'author-1',
  String category = 'Lubang',
  String severity = 'Parah',
  RoadCondition roadCondition = RoadCondition.masihRusak,
  String? thumbnailPath,
  required DateTime createdAt,
  DateTime? cachedAt,
}) => FeedPost(
  serverReportId: id,
  userId: authorId,
  displayName: 'Pelapor $authorId',
  category: category,
  severity: severity,
  description: 'Deskripsi $id',
  regionName: 'Padang',
  latitude: -0.9471,
  longitude: 100.3543,
  photoUrl: '/api/v1/media/$id',
  thumbnailPath: thumbnailPath,
  roadCondition: roadCondition,
  followupCount: 0,
  createdAt: createdAt,
  cachedAt: cachedAt ?? createdAt,
);

Followup _followup(
  String id, {
  String serverReportId = 'srv-1',
  String? serverFollowupId,
  String userId = 'A',
  RoadCondition? roadCondition = RoadCondition.sedangDiperbaiki,
  String? note,
  String? photoLocalPath,
  String? thumbnailPath,
  int? photoSizeBytes,
  SyncStatus syncStatus = SyncStatus.draft,
  DateTime? createdAt,
  DateTime? cachedAt,
}) {
  final time = createdAt ?? DateTime.utc(2026, 12, 11, 10);
  return Followup(
    followupId: id,
    serverReportId: serverReportId,
    serverFollowupId: serverFollowupId,
    userId: userId,
    displayName: 'User $userId',
    content: FollowupContent(
      roadCondition: roadCondition,
      note: note,
      photoLocalPath: photoLocalPath,
      thumbnailPath: thumbnailPath,
      photoSizeBytes: photoSizeBytes,
    ),
    syncStatus: syncStatus,
    createdAt: time,
    updatedAt: time,
    cachedAt: cachedAt,
  );
}

Future<File> _writeBytes(Directory dir, String name, int byteCount) async {
  final file = File(path.join(dir.path, name));
  await file.writeAsBytes(Uint8List(byteCount), flush: true);
  return file;
}

void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('aspal_timeline_');
    dbPath = path.join(tempDir.path, 'aspal.db');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Migration v3', () {
    test(
      'fresh install creates feed_posts, followups, indexes, and trigger',
      () async {
        final db = await _openTestDb(dbPath);
        addTearDown(db.close);

        expect(await db.getVersion(), AppDatabase.allocatedVersionDaffaV3);
        final schema = await db.query('sqlite_master', columns: ['name']);
        expect(
          schema.map((row) => row['name']),
          containsAll([
            'reports',
            'sync_attempts',
            'feed_posts',
            'followups',
            'feed_posts_owner_created',
            'feed_posts_owner_filters',
            'feed_posts_owner_cached',
            'followups_owner_user',
            'followups_owner_status',
            'followups_owner_due',
            'followups_owner_created',
            'followups_owner_parent',
            'followups_delete_attempts',
          ]),
        );
      },
    );

    test(
      'upgrade from v1 with existing report draft preserves data without loss',
      () async {
        final dbV1 = await _openTestDb(dbPath, version: 1);
        await dbV1.insert('reports', {
          'report_id': 'rpt-old-1',
          'user_id': 'A',
          'category': 'Lubang',
          'sync_status': 'DRAFT',
          'created_at': '2026-12-10T01:00:00.000Z',
          'updated_at': '2026-12-10T01:00:00.000Z',
        });
        await dbV1.close();

        final dbV3 = await _openTestDb(dbPath, version: 3);
        addTearDown(dbV3.close);

        expect(await dbV3.getVersion(), 3);
        final reports = await dbV3.query('reports');
        expect(reports.single['report_id'], 'rpt-old-1');
        expect(reports.single['category'], 'Lubang');
      },
    );
  });

  group('FeedLocalDataSource (cache, filter, isolation, eviction)', () {
    test('isolates cache per account, orders newest first, filters, and updates road condition', () async {
      final db = await _openTestDb(dbPath);
      addTearDown(db.close);
      final feed = FeedLocalDataSource(() async => db);

      final t1 = DateTime.utc(2026, 12, 11, 8);
      final t2 = DateTime.utc(2026, 12, 11, 9);
      final t3 = DateTime.utc(2026, 12, 11, 10);

      await feed.upsertPosts('A', [
        _post('srv-1', category: 'Lubang', severity: 'Ringan', createdAt: t1),
        _post(
          'srv-2',
          category: 'Retak',
          severity: 'Parah',
          roadCondition: RoadCondition.sedangDiperbaiki,
          createdAt: t3,
          cachedAt: DateTime.utc(2026, 12, 11, 12),
        ),
      ]);
      await feed.upsertPosts('B', [
        _post('srv-1', category: 'Amblas', severity: 'Berat', createdAt: t2),
      ]);

      final listA = await feed.listPosts('A');
      expect(listA.map((p) => p.serverReportId), ['srv-2', 'srv-1']);
      expect(await feed.getLatestCachedAt('A'), DateTime.utc(2026, 12, 11, 12));

      final filtered = await feed.listPosts(
        'A',
        category: 'Retak',
        severity: 'Parah',
        roadCondition: RoadCondition.sedangDiperbaiki,
      );
      expect(filtered.single.serverReportId, 'srv-2');

      await feed.updateRoadCondition(
        'A',
        'srv-1',
        RoadCondition.sudahDiperbaiki,
        followupCount: 2,
      );
      final updatedA = (await feed.getPostByServerId('A', 'srv-1'))!;
      expect(updatedA.roadCondition, RoadCondition.sudahDiperbaiki);
      expect(updatedA.followupCount, 2);

      // Account B's copy of srv-1 must remain untouched.
      final postB = (await feed.getPostByServerId('B', 'srv-1'))!;
      expect(postB.category, 'Amblas');
      expect(postB.roadCondition, RoadCondition.masihRusak);
    });

    test('evicts oldest cached posts, cached followups, and unused thumbnails by count and byte cap without touching own drafts', () async {
      final db = await _openTestDb(dbPath);
      addTearDown(db.close);
      final feed = FeedLocalDataSource(
        () async => db,
        maxPosts: 2,
        maxImageBytes: 250,
      );
      final followups = FollowupLocalDataSource(() async => db);

      final thumbOld = await _writeBytes(tempDir, 'thumb_old.jpg', 100);
      final thumbMid = await _writeBytes(tempDir, 'thumb_mid.jpg', 100);
      final thumbNew = await _writeBytes(tempDir, 'thumb_new.jpg', 100);
      final fuCachedThumb = await _writeBytes(tempDir, 'fu_cached.jpg', 100);
      final ownPhoto = await _writeBytes(tempDir, 'own_draft.jpg', 150);

      // Own draft attached to srv-old must NEVER be evicted by cache eviction.
      await followups.insert(
        _followup(
          'own-fu-1',
          serverReportId: 'srv-old',
          userId: 'A',
          photoLocalPath: ownPhoto.path,
          photoSizeBytes: 150,
          syncStatus: SyncStatus.draft,
        ),
      );

      await feed.upsertPosts('A', [
        _post(
          'srv-old',
          thumbnailPath: thumbOld.path,
          createdAt: DateTime.utc(2026, 12, 11, 1),
        ),
        _post(
          'srv-mid',
          thumbnailPath: thumbMid.path,
          createdAt: DateTime.utc(2026, 12, 11, 2),
        ),
      ]);
      await feed.upsertCachedFollowups('A', [
        _followup(
          'pub-fu-old',
          serverReportId: 'srv-old',
          userId: 'OTHER',
          thumbnailPath: fuCachedThumb.path,
          syncStatus: SyncStatus.terkirim,
          cachedAt: DateTime.utc(2026, 12, 11, 2),
        ),
      ]);

      // Inserting srv-new triggers count cap (maxPosts=2) -> evicts srv-old + pub-fu-old.
      await feed.upsertPosts('A', [
        _post(
          'srv-new',
          thumbnailPath: thumbNew.path,
          createdAt: DateTime.utc(2026, 12, 11, 3),
        ),
      ]);

      expect((await feed.listPosts('A')).map((p) => p.serverReportId), [
        'srv-new',
        'srv-mid',
      ]);
      expect(await thumbOld.exists(), isFalse);
      expect(await fuCachedThumb.exists(), isFalse);
      expect(await thumbMid.exists(), isTrue);
      expect(await thumbNew.exists(), isTrue);

      // Own draft & its local photo survive eviction untouched.
      final ownDraft = await followups.getById('A', 'own-fu-1');
      expect(ownDraft, isNotNull);
      expect(await ownPhoto.exists(), isTrue);

      // Adding a large cached image (200 bytes) pushes total > 250 bytes -> evicts srv-mid.
      final thumbHuge = await _writeBytes(tempDir, 'thumb_huge.jpg', 200);
      await feed.upsertPosts('A', [
        _post(
          'srv-huge',
          thumbnailPath: thumbHuge.path,
          createdAt: DateTime.utc(2026, 12, 11, 4),
        ),
      ]);

      expect((await feed.listPosts('A')).map((p) => p.serverReportId), [
        'srv-huge',
      ]);
      expect(await thumbMid.exists(), isFalse);
      expect(await thumbNew.exists(), isFalse);
      expect(await thumbHuge.exists(), isTrue);
    });

    test('upsertCachedFollowups never overwrites own unsent draft and lists chronological detail', () async {
      final db = await _openTestDb(dbPath);
      addTearDown(db.close);
      final feed = FeedLocalDataSource(() async => db);
      final followups = FollowupLocalDataSource(() async => db);

      await followups.insert(
        _followup(
          'fu-shared-id',
          serverReportId: 'srv-1',
          userId: 'A',
          note: 'Draft lokal A',
          createdAt: DateTime.utc(2026, 12, 11, 10),
        ),
      );
      await feed.upsertCachedFollowups('A', [
        _followup(
          'fu-shared-id',
          serverReportId: 'srv-1',
          userId: 'A',
          note: 'Versi server lama',
          syncStatus: SyncStatus.terkirim,
          createdAt: DateTime.utc(2026, 12, 11, 10),
          cachedAt: DateTime.utc(2026, 12, 11, 11),
        ),
        _followup(
          'fu-earlier',
          serverReportId: 'srv-1',
          userId: 'B',
          note: 'Lebih dulu',
          syncStatus: SyncStatus.terkirim,
          createdAt: DateTime.utc(2026, 12, 11, 9),
          cachedAt: DateTime.utc(2026, 12, 11, 11),
        ),
      ]);

      final detail = await feed.listPublicFollowups('A', 'srv-1');
      expect(detail.map((f) => f.followupId), ['fu-earlier', 'fu-shared-id']);
      expect(detail.last.content.note, 'Draft lokal A');
      expect(detail.last.syncStatus, SyncStatus.draft);
    });
  });

  group(
    'FollowupLocalDataSource (CRUD, isolation, atomic queue, retention)',
    () {
      test('enforces ownership, edit/delete locks per SyncStatus, and cleans sync_attempts trigger safely', () async {
        final db = await _openTestDb(dbPath);
        addTearDown(db.close);
        final ds = FollowupLocalDataSource(() async => db);

        for (final status in SyncStatus.values) {
          final id = 'fu-${status.databaseValue}';
          await ds.insert(_followup(id, userId: 'A'));
          await db.update(
            'followups',
            {'sync_status': status.databaseValue},
            where: 'cache_owner_user_id = ? AND followup_id = ?',
            whereArgs: ['A', id],
          );

          final editable =
              status == SyncStatus.draft || status == SyncStatus.gagalTerkirim;
          expect(
            await ds.update(
              'A',
              id,
              const FollowupContent(
                roadCondition: RoadCondition.sudahDiperbaiki,
                note: 'Edited',
              ),
            ),
            editable,
          );
          // Account B cannot read, edit, or delete A's followup.
          expect(await ds.getById('B', id), isNull);
          expect(
            await ds.update(
              'B',
              id,
              const FollowupContent(roadCondition: RoadCondition.masihRusak),
            ),
            isFalse,
          );
          expect(await ds.delete('B', id), isFalse);
          expect(await ds.delete('A', id), editable);
        }

        // Remaining locked rows for A: MENUNGGU_SINYAL, MENGIRIM, TERKIRIM.
        expect(await ds.countUnsent('A'), 2);
        expect(await ds.countPending('A'), 1);

        // Verify delete trigger cleans only followup attempts, never report attempts.
        final extra = _followup('fu-trigger', userId: 'A');
        await ds.insert(extra);
        await db.insert('sync_attempts', {
          'entity_type': 'followup',
          'entity_id': 'fu-trigger',
          'attempt_no': 1,
          'attempted_at': '2026-12-11T10:00:00.000Z',
          'trigger': 'manual',
          'result': 'failed',
        });
        await db.insert('sync_attempts', {
          'entity_type': 'report',
          'entity_id': 'fu-trigger',
          'attempt_no': 1,
          'attempted_at': '2026-12-11T10:00:00.000Z',
          'trigger': 'manual',
          'result': 'failed',
        });
        expect(await ds.delete('A', 'fu-trigger'), isTrue);
        final attempts = await db.query('sync_attempts');
        expect(attempts.single['entity_type'], 'report');
      });

      test('atomic claimDue, stale lease guard, markSent photo retention, retry/release/recover, and restore', () async {
        final db = await _openTestDb(dbPath);
        addTearDown(db.close);
        final ds = FollowupLocalDataSource(() async => db);

        final origPhoto = await _writeBytes(tempDir, 'orig_fu.jpg', 300);
        final thumbPhoto = await _writeBytes(tempDir, 'thumb_fu.jpg', 50);

        await ds.insert(
          _followup(
            'fu-q1',
            userId: 'A',
            roadCondition: RoadCondition.sudahDiperbaiki,
            photoLocalPath: origPhoto.path,
            thumbnailPath: thumbPhoto.path,
            photoSizeBytes: 300,
            syncStatus: SyncStatus.menungguSinyal,
          ),
        );

        final now = DateTime.utc(2026, 12, 11, 10, 0);
        final claimed = await ds.claimDue(
          'A',
          now: now,
          leaseId: 'lease-1',
          leaseDuration: const Duration(minutes: 2),
          sessionGeneration: 1,
        );
        expect(claimed?.followupId, 'fu-q1');
        expect(claimed?.syncStatus, SyncStatus.mengirim);

        // Second claim must return null (atomic claim lock).
        expect(
          await ds.claimDue(
            'A',
            now: now,
            leaseId: 'lease-2',
            leaseDuration: const Duration(minutes: 2),
            sessionGeneration: 1,
          ),
          isNull,
        );

        // Stale sessionGeneration / leaseId callback is rejected safely.
        expect(
          await ds.markSent(
            userId: 'A',
            followupId: 'fu-q1',
            leaseId: 'wrong-lease',
            sessionGeneration: 1,
            serverFollowupId: 'srv-fu-1',
            syncedAt: now,
            trigger: 'auto',
            httpStatus: 201,
          ),
          isFalse,
        );
        expect(await origPhoto.exists(), isTrue);

        // Release claim (offline/session pause) does not increment retryCount.
        expect(
          await ds.releaseClaim(
            userId: 'A',
            followupId: 'fu-q1',
            leaseId: 'lease-1',
            sessionGeneration: 1,
            now: now.add(const Duration(seconds: 5)),
          ),
          isTrue,
        );
        final released = (await ds.getById('A', 'fu-q1'))!;
        expect(released.syncStatus, SyncStatus.menungguSinyal);
        expect(released.retryCount, 0);

        // Claim again, fail temporarily -> retry scheduled 30s later.
        await ds.claimDue(
          'A',
          now: now.add(const Duration(seconds: 10)),
          leaseId: 'lease-2',
          leaseDuration: const Duration(minutes: 1),
          sessionGeneration: 2,
        );
        final nextRetry = now.add(const Duration(seconds: 40));
        expect(
          await ds.markRetry(
            userId: 'A',
            followupId: 'fu-q1',
            leaseId: 'lease-2',
            sessionGeneration: 2,
            nextRetryAt: nextRetry,
            errorCode: 'SERVER_ERROR',
            errorMessage: '503 Service Unavailable',
            trigger: 'auto',
            httpStatus: 503,
            attemptedAt: now.add(const Duration(seconds: 11)),
          ),
          isTrue,
        );
        // Not due yet at +20s.
        expect(
          await ds.claimDue(
            'A',
            now: now.add(const Duration(seconds: 20)),
            leaseId: 'lease-3',
            leaseDuration: const Duration(minutes: 1),
            sessionGeneration: 2,
          ),
          isNull,
        );
        // Due at +40s, then simulate crash -> recoverExpiredClaims restores MENGIRIM.
        final reclaimed = await ds.claimDue(
          'A',
          now: nextRetry,
          leaseId: 'lease-3',
          leaseDuration: const Duration(seconds: 30),
          sessionGeneration: 2,
        );
        expect(reclaimed?.retryCount, 1);
        expect(
          await ds.recoverExpiredClaims(
            'A',
            nextRetry.add(const Duration(seconds: 31)),
          ),
          1,
        );

        // Final claim -> markSent persists receipt, logs attempt, deletes orig photo, keeps thumbnail.
        await ds.claimDue(
          'A',
          now: nextRetry.add(const Duration(seconds: 35)),
          leaseId: 'lease-4',
          leaseDuration: const Duration(minutes: 1),
          sessionGeneration: 2,
        );
        expect(
          await ds.markSent(
            userId: 'A',
            followupId: 'fu-q1',
            leaseId: 'lease-4',
            sessionGeneration: 2,
            serverFollowupId: 'srv-fu-99',
            syncedAt: nextRetry.add(const Duration(seconds: 36)),
            photoRemoteUrl: '/api/v1/media/fu-99',
            thumbnailPath: thumbPhoto.path,
            trigger: 'auto',
            httpStatus: 201,
          ),
          isTrue,
        );
        final sent = (await ds.getById('A', 'fu-q1'))!;
        expect(sent.syncStatus, SyncStatus.terkirim);
        expect(sent.serverFollowupId, 'srv-fu-99');
        expect(sent.content.photoLocalPath, isNull);
        expect(sent.content.thumbnailPath, thumbPhoto.path);
        expect(await origPhoto.exists(), isFalse);
        expect(await thumbPhoto.exists(), isTrue);

        final attempts = await db.query(
          'sync_attempts',
          where: 'entity_type = ? AND entity_id = ?',
          whereArgs: ['followup', 'fu-q1'],
        );
        expect(attempts.length, 2);

        // Restore after reinstall inserts new TERKIRIM without overwriting local DRAFT.
        await ds.insert(_followup('fu-draft-local', userId: 'A', note: 'Keep'));
        await ds.upsertRestoredSent('A', [
          _followup(
            'fu-draft-local',
            userId: 'A',
            note: 'Should NOT overwrite',
            syncStatus: SyncStatus.terkirim,
          ),
          _followup(
            'fu-restored-1',
            userId: 'A',
            serverFollowupId: 'srv-fu-restored',
            note: 'From server',
            syncStatus: SyncStatus.terkirim,
          ),
        ]);
        expect((await ds.getById('A', 'fu-draft-local'))!.content.note, 'Keep');
        expect(
          (await ds.getById('A', 'fu-restored-1'))!.syncStatus,
          SyncStatus.terkirim,
        );

        // Permanent failure -> GAGAL_TERKIRIM -> manual requeue keeps UUID and resets retry.
        await ds.insert(
          _followup(
            'fu-fail-1',
            userId: 'A',
            roadCondition: RoadCondition.masihRusak,
            syncStatus: SyncStatus.menungguSinyal,
          ),
        );
        await ds.claimDue(
          'A',
          now: now,
          leaseId: 'lease-fail',
          leaseDuration: const Duration(minutes: 1),
          sessionGeneration: 2,
        );
        expect(
          await ds.markFailed(
            userId: 'A',
            followupId: 'fu-fail-1',
            leaseId: 'lease-fail',
            sessionGeneration: 2,
            errorCode: 'HTTP_422',
            errorMessage: 'Data ditolak server',
            trigger: 'auto',
            httpStatus: 422,
            attemptedAt: now,
          ),
          isTrue,
        );
        final failed = (await ds.getById('A', 'fu-fail-1'))!;
        expect(failed.syncStatus, SyncStatus.gagalTerkirim);
        expect(failed.lastErrorMessage, 'Data ditolak server');
        expect(
          await ds.update(
            'A',
            'fu-fail-1',
            const FollowupContent(
              roadCondition: RoadCondition.sedangDiperbaiki,
            ),
            queue: true,
          ),
          isTrue,
        );
        final requeued = (await ds.getById('A', 'fu-fail-1'))!;
        expect(requeued.followupId, 'fu-fail-1');
        expect(requeued.syncStatus, SyncStatus.menungguSinyal);
        expect(requeued.retryCount, 0);
        expect(requeued.lastErrorMessage, isNull);
      });

      test('clearUserData removes only target account followups, cache, and local photos', () async {
        final db = await _openTestDb(dbPath);
        addTearDown(db.close);
        final ds = FollowupLocalDataSource(() async => db);
        final feed = FeedLocalDataSource(() async => db);

        final photoA = await _writeBytes(tempDir, 'a.jpg', 100);
        final photoB = await _writeBytes(tempDir, 'b.jpg', 100);

        await ds.insert(
          _followup(
            'fu-a',
            userId: 'A',
            photoLocalPath: photoA.path,
            photoSizeBytes: 100,
          ),
        );
        await ds.insert(
          _followup(
            'fu-b',
            userId: 'B',
            photoLocalPath: photoB.path,
            photoSizeBytes: 100,
          ),
        );
        await feed.upsertPosts('A', [
          _post('srv-1', createdAt: DateTime.utc(2026, 12, 11)),
        ]);
        await feed.upsertPosts('B', [
          _post('srv-1', createdAt: DateTime.utc(2026, 12, 11)),
        ]);

        await ds.clearUserData('A');
        await feed.clearAccountCache('A');

        expect(await ds.listOwned('A'), isEmpty);
        expect(await feed.listPosts('A'), isEmpty);
        expect(await photoA.exists(), isFalse);

        expect((await ds.listOwned('B')).single.followupId, 'fu-b');
        expect((await feed.listPosts('B')).single.serverReportId, 'srv-1');
        expect(await photoB.exists(), isTrue);
      });
    },
  );
}
