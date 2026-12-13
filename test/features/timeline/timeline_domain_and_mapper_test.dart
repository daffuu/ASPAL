import 'package:aspal/features/reports/domain/models/sync_status.dart';
import 'package:aspal/features/timeline/data/timeline_mapper.dart';
import 'package:aspal/features/timeline/domain/models/feed_post.dart';
import 'package:aspal/features/timeline/domain/models/followup.dart';
import 'package:aspal/features/timeline/domain/models/followup_validation.dart';
import 'package:aspal/features/timeline/domain/models/road_condition.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RoadCondition', () {
    test('maps PRD database values and labels cleanly', () {
      expect(RoadCondition.values.map((c) => c.databaseValue), [
        'MASIH_RUSAK',
        'SEDANG_DIPERBAIKI',
        'SUDAH_DIPERBAIKI',
      ]);
      expect(RoadCondition.masihRusak.label, 'Masih Rusak');
      expect(RoadCondition.sedangDiperbaiki.label, 'Sedang Diperbaiki');
      expect(RoadCondition.sudahDiperbaiki.label, 'Sudah Diperbaiki');
      expect(
        RoadCondition.fromDatabase('SEDANG_DIPERBAIKI'),
        RoadCondition.sedangDiperbaiki,
      );
      expect(
        RoadCondition.fromDatabaseOrDefault(null),
        RoadCondition.masihRusak,
      );
      expect(
        () => RoadCondition.fromDatabase('UNKNOWN'),
        throwsFormatException,
      );
      expect(
        () => RoadCondition.fromDatabaseOrDefault('INVALID'),
        throwsFormatException,
      );
    });
  });

  group('Followup validation & ownership', () {
    test(
      'draft requires valid serverReportId and rejects invalid photo size',
      () {
        expect(
          () => validateFollowupDraft('   ', const FollowupContent()),
          throwsFormatException,
        );
        expect(
          () => validateFollowupDraft('srv-1', const FollowupContent()),
          returnsNormally,
        );
        expect(
          () => validateFollowupDraft(
            'srv-1',
            const FollowupContent(
              photoLocalPath: 'p.jpg',
              photoSizeBytes: kMaxFollowupPhotoBytes,
            ),
          ),
          returnsNormally,
        );
        expect(
          () => validateFollowupDraft(
            'srv-1',
            const FollowupContent(
              photoLocalPath: 'p.jpg',
              photoSizeBytes: kMaxFollowupPhotoBytes + 1,
            ),
          ),
          throwsFormatException,
        );
        expect(
          () => validateFollowupDraft(
            'srv-1',
            const FollowupContent(photoLocalPath: 'p.jpg'),
          ),
          throwsFormatException,
        );
        expect(
          () => validateFollowupDraft(
            'srv-1',
            const FollowupContent(photoSizeBytes: 0),
          ),
          throwsFormatException,
        );
      },
    );

    test('submission requires serverReportId and roadCondition, note/photo optional', () {
      expect(
        () => validateFollowupSubmission('srv-1', const FollowupContent()),
        throwsFormatException,
      );
      expect(
        () => validateFollowupSubmission(
          '',
          const FollowupContent(roadCondition: RoadCondition.sedangDiperbaiki),
        ),
        throwsFormatException,
      );
      expect(
        () => validateFollowupSubmission(
          'srv-1',
          const FollowupContent(roadCondition: RoadCondition.sudahDiperbaiki),
        ),
        returnsNormally,
      );
      expect(
        () => validateFollowupSubmission(
          'srv-1',
          const FollowupContent(
            roadCondition: RoadCondition.masihRusak,
            note: 'Masih berlubang',
            photoLocalPath: 'photo.jpg',
            photoSizeBytes: 2000001,
          ),
        ),
        throwsFormatException,
      );
    });

    test('canModifyBy allows only owner draft/failed non-cached followups', () {
      final now = DateTime.utc(2026, 12, 11, 10);
      Followup build(
        SyncStatus status, {
        String userId = 'u1',
        DateTime? cachedAt,
      }) => Followup(
        followupId: 'f-1',
        serverReportId: 'srv-1',
        userId: userId,
        createdAt: now,
        updatedAt: now,
        syncStatus: status,
        cachedAt: cachedAt,
      );

      for (final status in SyncStatus.values) {
        final expected =
            status == SyncStatus.draft || status == SyncStatus.gagalTerkirim;
        expect(build(status).canModifyBy('u1'), expected);
        expect(build(status).canModifyBy('u2'), isFalse);
      }
      expect(build(SyncStatus.draft, cachedAt: now).canModifyBy('u1'), isFalse);
      expect(build(SyncStatus.terkirim).isOwnedBy('u1'), isTrue);
      expect(build(SyncStatus.terkirim).isOwnedBy('u2'), isFalse);
    });
  });

  group('Timeline mappers (snake_case & UTC)', () {
    test('FeedPost round-trips all 15 PRD columns in UTC', () {
      final created = DateTime.parse('2026-12-11T15:30:00.123456+07:00')
          .toLocal();
      final cached = DateTime.parse('2026-12-11T16:00:00+07:00').toLocal();
      final post = FeedPost(
        serverReportId: 'srv-rpt-1',
        userId: 'usr-1',
        displayName: 'Budi',
        category: 'Lubang',
        severity: 'Parah',
        description: 'Lubang besar di tikungan',
        regionName: 'Padang',
        latitude: -0.9471,
        longitude: 100.3543,
        photoUrl: '/api/v1/media/m-1',
        thumbnailPath: '/cache/t-1.jpg',
        roadCondition: RoadCondition.sedangDiperbaiki,
        followupCount: 3,
        createdAt: created,
        cachedAt: cached,
      );

      final row = feedPostToRow(post);
      expect(row.length, 15);
      expect(row['created_at'], '2026-12-11T08:30:00.123456Z');
      expect(row['cached_at'], '2026-12-11T09:00:00.000Z');
      expect(row['road_condition'], 'SEDANG_DIPERBAIKI');

      final restored = feedPostFromRow(row);
      expect(feedPostToRow(restored), row);
      expect(restored.createdAt.isUtc, isTrue);
      expect(restored.cachedAt.isUtc, isTrue);
    });

    test('feedPostFromApiJson parses int coordinates, defaults MASIH_RUSAK, and supports photo_remote_url fallback', () {
      final cachedAt = DateTime.utc(2026, 12, 11, 12);
      final post = feedPostFromApiJson({
        'server_report_id': 'srv-2',
        'user_id': 'usr-9',
        'display_name': 'Siti',
        'category': 'Retak',
        'severity': 'Sedang',
        'description': null,
        'region_name': 'Bukittinggi',
        'latitude': -1,
        'longitude': 100,
        'photo_remote_url': '/api/v1/media/m-2',
        'road_condition': null,
        'followup_count': null,
        'created_at': '2026-12-11T08:00:00Z',
      }, cachedAt: cachedAt);

      expect(post.latitude, -1.0);
      expect(post.longitude, 100.0);
      expect(post.photoUrl, '/api/v1/media/m-2');
      expect(post.roadCondition, RoadCondition.masihRusak);
      expect(post.followupCount, 0);
      expect(post.cachedAt, cachedAt);
    });

    test('feedPostFromApiJson resolves thumbnail_url separately from photo_url and keeps 15 SQLite columns', () {
      final cachedAt = DateTime.utc(2026, 12, 11, 12);
      final post = feedPostFromApiJson(
        {
          'server_report_id': 'srv-thumb-1',
          'user_id': 'usr-9',
          'display_name': 'Siti',
          'category': 'Lubang',
          'severity': 'Parah',
          'latitude': -0.94,
          'longitude': 100.35,
          'photo_url': '/api/v1/timeline/media/full-1',
          'thumbnail_url': '/api/v1/timeline/media/thumb-1',
          'road_condition': 'MASIH_RUSAK',
          'followup_count': 2,
          'created_at': '2026-12-11T08:00:00Z',
        },
        cachedAt: cachedAt,
        mediaBaseUrl: 'http://127.0.0.1:8000',
      );

      expect(
        post.photoUrl,
        'http://127.0.0.1:8000/api/v1/timeline/media/full-1',
      );
      expect(
        post.thumbnailUrl,
        'http://127.0.0.1:8000/api/v1/timeline/media/thumb-1',
      );
      expect(feedPostToRow(post).length, 15);
    });

    test('Followup round-trips all SQLite columns in UTC and maps upload JSON without user_id', () {
      final time = DateTime.parse('2026-12-11T17:15:00.500+07:00').toLocal();
      final followup = Followup(
        followupId: 'fu-uuid-1',
        serverReportId: 'srv-rpt-1',
        serverFollowupId: 'srv-fu-1',
        userId: 'usr-1',
        displayName: 'Daffa',
        content: const FollowupContent(
          roadCondition: RoadCondition.sudahDiperbaiki,
          note: 'Sudah diaspal ulang',
          photoLocalPath: '/local/fu.jpg',
          thumbnailPath: '/local/fu_thumb.jpg',
          photoSizeBytes: 512000,
        ),
        photoRemoteUrl: '/api/v1/media/fu-1',
        syncStatus: SyncStatus.terkirim,
        createdAt: time,
        updatedAt: time,
        syncedAt: time,
        cachedAt: time,
        retryCount: 1,
        lastAttemptAt: time,
        nextRetryAt: time,
        lastErrorMessage: 'timeout',
      );

      final row = followupToRow(followup);
      expect(row.length, 20);
      for (final key in [
        'created_at',
        'updated_at',
        'synced_at',
        'cached_at',
        'last_attempt_at',
        'next_retry_at',
      ]) {
        expect(row[key], '2026-12-11T10:15:00.500Z');
      }

      final restored = followupFromRow(row);
      expect(followupToRow(restored), row);
      expect(restored.createdAt.isUtc, isTrue);
      expect(restored.content.roadCondition, RoadCondition.sudahDiperbaiki);

      final uploadPayload = followupToUploadJson(followup);
      expect(uploadPayload, {
        'followup_id': 'fu-uuid-1',
        'server_report_id': 'srv-rpt-1',
        'road_condition': 'SUDAH_DIPERBAIKI',
        'note': 'Sudah diaspal ulang',
        'created_at': '2026-12-11T10:15:00.500Z',
      });
      expect(uploadPayload.containsKey('user_id'), isFalse);
    });

    test('followupToUploadJson throws if roadCondition is missing', () {
      final now = DateTime.utc(2026, 12, 11);
      final incomplete = Followup(
        followupId: 'fu-2',
        serverReportId: 'srv-1',
        userId: 'u1',
        createdAt: now,
        updatedAt: now,
      );
      expect(() => followupToUploadJson(incomplete), throwsFormatException);
    });

    test('followupFromApiJson parses server followup as TERKIRIM with cachedAt in UTC', () {
      final cachedAt = DateTime.utc(2026, 12, 11, 14);
      final item = followupFromApiJson({
        'followup_id': 'fu-client-9',
        'server_report_id': 'srv-rpt-9',
        'server_followup_id': 'srv-fu-9',
        'user_id': 'usr-other',
        'display_name': 'Rani',
        'road_condition': 'SEDANG_DIPERBAIKI',
        'note': 'Alat berat di lokasi',
        'photo_remote_url': '/api/v1/media/m-9',
        'created_at': '2026-12-11T11:00:00Z',
        'updated_at': '2026-12-11T11:05:00Z',
        'synced_at': '2026-12-11T11:05:00Z',
      }, cachedAt: cachedAt);

      expect(item.syncStatus, SyncStatus.terkirim);
      expect(item.cachedAt, cachedAt);
      expect(item.content.roadCondition, RoadCondition.sedangDiperbaiki);
      expect(item.photoRemoteUrl, '/api/v1/media/m-9');
      expect(item.canModifyBy('usr-other'), isFalse);
    });
  });
}
