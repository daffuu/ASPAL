import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/features/reports/data/report_local_data_source.dart';
import 'package:aspal/features/reports/data/report_photos.dart';
import 'package:aspal/features/reports/data/report_queue_adapter.dart';
import 'package:aspal/features/reports/data/report_quota.dart';
import 'package:aspal/features/reports/data/report_repository_impl.dart';
import 'package:aspal/features/reports/data/report_retention.dart';
import 'package:aspal/features/reports/domain/models/report.dart';
import 'package:aspal/features/reports/domain/repositories/report_repository.dart';
import 'package:aspal/features/reports/reports_module.dart';
import 'package:aspal/screens/my_report_detail.dart';
import 'package:aspal/screens/my_report_history.dart';
import 'package:aspal/widgets/state_views.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fake_ports.dart';
import '../../support/memory_tiles.dart';

class _Account extends Fake implements TokenProvider {
  String? id = 'user-a';

  @override
  Future<String?> getUserId() async => id;
}

class _WidgetRepository extends Fake
    implements ReportRepository, ReportSending {
  _WidgetRepository(this.repo, this.io);
  final ReportRepositoryImpl repo;
  final Zone io;
  Future<void> pending = Future.value();

  Future<T> _run<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    pending = io.run(
      () =>
          fn().then<void>(completer.complete, onError: completer.completeError),
    );
    return completer.future;
  }

  @override
  Stream<Object?> get queueChanges => repo.queueChanges;

  @override
  Future<String> activeAccount() => _run(repo.activeAccount);

  @override
  Future<int> sendReports(
    String account,
    Set<String> selectedFailed, {
    required bool includeDrafts,
  }) => _run(
    () =>
        repo.sendReports(account, selectedFailed, includeDrafts: includeDrafts),
  );

  @override
  Future<List<Report>> getReportsByUser() => _run(repo.getReportsByUser);

  @override
  Future<List<Report>> getReportsByStatus(SyncStatus status) =>
      _run(() => repo.getReportsByStatus(status));

  @override
  Future<Report?> getReportById(String id) =>
      _run(() => repo.getReportById(id));
}

void main() {
  sqfliteFfiInit();

  final tinyPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC',
  );

  late Directory dir;
  late AppDatabase db;
  late _Account auth;
  late ReportPhotos photos;
  late FakeSyncPort syncPort;
  late List<QuotaItem> fakeFollowups;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aspal-m2c-');
    db = AppDatabase(
      factory: databaseFactoryFfiNoIsolate,
      filePath: path.join(dir.path, 'aspal.db'),
    );
    auth = _Account();
    photos = ReportPhotos(supportDirectory: () async => dir);
    syncPort = FakeSyncPort();
    fakeFollowups = [];
  });

  tearDown(() async {
    await syncPort.dispose();
    await db.close();
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // On Windows, Image.file or SQLite may briefly hold a handle during teardown.
      }
    }
  });

  Report makeReport({
    required String id,
    String userId = 'user-a',
    SyncStatus status = SyncStatus.draft,
    String? photoPath,
    int? photoBytes,
    String? error,
    String? category = 'Jalan berlubang',
  }) {
    final now = DateTime.utc(2026, 12, 11, 10, 0);
    return Report(
      reportId: id,
      userId: userId,
      syncStatus: status,
      createdAt: now,
      updatedAt: now,
      lastErrorMessage: error,
      content: ReportContent(
        category: category,
        severity: 'Sedang',
        description: 'Deskripsi $id',
        latitude: -6.2,
        longitude: 106.8,
        gpsAccuracy: 5,
        gpsSource: 'camera',
        photoSource: 'camera',
        locationConfirmed: true,
        photoLocalPath: photoPath,
        photoSizeBytes: photoBytes,
      ),
    );
  }

  test('ReportQuota menegakkan batas 100 item, 500 MB, reservasi, dan isolasi akun', () async {
    final quota = ReportQuota(
      db,
      followups: (_, userId) async => userId == 'user-a' ? fakeFollowups : [],
    );
    final local = ReportLocalDataSource(db, quota: quota, photos: photos);

    // 98 laporan unsent + 1 TERKIRIM (tidak dihitung) + 2 followup = 100 item.
    for (var i = 0; i < 98; i++) {
      await local.insert(makeReport(id: 'r-$i'));
    }
    await local.insert(makeReport(id: 'sent-1', status: SyncStatus.terkirim));
    fakeFollowups = [
      (payload: {'id': 'f-1'}, files: {}),
      (payload: {'id': 'f-2'}, files: {}),
    ];

    final usage = await quota.usage('user-a');
    expect(usage.itemCount, 100);

    // Item ke-101 ditolak.
    await expectLater(
      local.insert(makeReport(id: 'overflow-item')),
      throwsFormatException,
    );
    await expectLater(
      quota.reserve('user-a', items: 1, bytes: 10),
      throwsFormatException,
    );

    // Isolasi akun: user-b tetap bisa insert dan reserve.
    await local.insert(makeReport(id: 'b-1', userId: 'user-b'));
    final resId = await quota.reserve('user-b', items: 1, bytes: 499999000);
    await expectLater(
      quota.reserve('user-b', items: 1, bytes: 2000),
      throwsFormatException,
    );

    // Release reservasi membebaskan kuota byte.
    await quota.releaseReservation(resId);
    final res2 = await quota.reserve('user-b', items: 1, bytes: 1000);
    await quota.commitReservation(res2);
  });

  test('ReportQuota membersihkan reservasi yatim melewati TTL dan kompatibel dengan tabel lama', () async {
    var now = DateTime.utc(2026, 12, 13, 10, 0);
    final quota = ReportQuota(db, now: () => now);

    // Simulasi aplikasi crash setelah reserve() tanpa commit/release.
    await quota.reserve('user-a', items: 100, bytes: 400_000_000);

    // Sebelum TTL (4 menit), reservasi masih menahan kuota.
    now = now.add(const Duration(minutes: 4));
    final activeUsage = await quota.usage('user-a');
    expect(activeUsage.itemCount, 100);
    expect(activeUsage.byteCount, 400_000_000);
    await expectLater(
      quota.reserve('user-a', items: 1, bytes: 10),
      throwsFormatException,
    );

    // Setelah melewati TTL (total 6 menit > 5 menit), usage() memangkas baris usang.
    now = now.add(const Duration(minutes: 2));
    final prunedUsage = await quota.usage('user-a');
    expect(prunedUsage.itemCount, 0);
    expect(prunedUsage.byteCount, 0);
    final rawDb = await db.database;
    expect(await rawDb.query('quota_reservations'), isEmpty);

    // reserve() juga langsung memangkas reservasi usang tanpa perlu memanggil usage() dulu.
    await quota.reserve('user-a', items: 100, bytes: 450_000_000);
    now = now.add(const Duration(minutes: 6));
    final freshId = await quota.reserve('user-a', items: 1, bytes: 1024);
    final afterFresh = await quota.usage('user-a');
    expect(afterFresh.itemCount, 1);
    expect(afterFresh.byteCount, 1024);
    await quota.releaseReservation(freshId);

    // Kompatibilitas tabel lama tanpa kolom created_at (ALTER TABLE idempoten).
    await rawDb.execute('DROP TABLE quota_reservations');
    await rawDb.execute(
      'CREATE TABLE quota_reservations (id TEXT PRIMARY KEY, user_id TEXT NOT NULL, items INTEGER NOT NULL, bytes INTEGER NOT NULL)',
    );
    await rawDb.insert('quota_reservations', {
      'id': 'legacy-orphan',
      'user_id': 'user-a',
      'items': 10,
      'bytes': 5000,
    });

    final legacyActive = await quota.usage('user-a');
    expect(legacyActive.itemCount, 10);
    expect(legacyActive.byteCount, 5000);

    now = now.add(const Duration(minutes: 6));
    final legacyPruned = await quota.usage('user-a');
    expect(legacyPruned.itemCount, 0);
    expect(legacyPruned.byteCount, 0);
  });

  test(
    'Retensi hanya menghapus foto asli setelah receipt dan tahan crash',
    () async {
      final file1 = await photos.persist(tinyPng);
      final file2 = await photos.persist(tinyPng);
      final local = ReportLocalDataSource(db, photos: photos);

      await local.insert(
        makeReport(
          id: 'unsent',
          status: SyncStatus.menungguSinyal,
          photoPath: file1.path,
          photoBytes: tinyPng.length,
        ),
      );
      await local.insert(
        makeReport(
          id: 'crashed-after-receipt',
          status: SyncStatus.terkirim,
          photoPath: file2.path,
          photoBytes: tinyPng.length,
        ),
      );

      // Tanpa server_report_id & synced_at, foto tidak boleh dihapus.
      await recoverRetention(db, photos, 'user-a');
      expect(await file1.exists(), isTrue);
      expect(await file2.exists(), isTrue);

      // Simulasi receipt tercatat di DB namun aplikasi crash sebelum cleanup foto.
      final rawDb = await db.database;
      await rawDb.update(
        'reports',
        {
          'server_report_id': 'srv-99',
          'synced_at': DateTime.utc(2026, 12, 11, 11, 0).toIso8601String(),
        },
        where: 'report_id = ?',
        whereArgs: ['crashed-after-receipt'],
      );

      // list() memicu recoverRetention otomatis.
      final reports = await local.list('user-a');
      final recovered = reports.firstWhere(
        (r) => r.reportId == 'crashed-after-receipt',
      );
      expect(await file2.exists(), isFalse);
      expect(recovered.content.photoLocalPath, isNull);
      expect(recovered.content.thumbnailPath, isNotNull);
      expect(await File(recovered.content.thumbnailPath!).exists(), isTrue);
      expect(await file1.exists(), isTrue);
    },
  );

  test(
    'markSent melalui ReportQueueAdapter memicu retensi foto setelah receipt',
    () async {
      final file = await photos.persist(tinyPng);
      final local = ReportLocalDataSource(db, photos: photos);
      await local.insert(
        makeReport(
          id: 'q-1',
          status: SyncStatus.menungguSinyal,
          photoPath: file.path,
          photoBytes: tinyPng.length,
        ),
      );

      final now = DateTime.utc(2026, 12, 11, 12, 0);
      final sessions = FakeSessionPort(
        initialSession: SessionSnapshot(
          userId: 'user-a',
          accessTokenExpiresAt: now.add(const Duration(hours: 1)),
          offlineSessionExpiresAt: now.add(const Duration(days: 1)),
          sessionGeneration: 1,
        ),
      );
      addTearDown(sessions.dispose);

      final adapter = ReportQueueAdapter(
        db,
        sessions,
        clock: () => now,
        photos: photos,
      );
      final claim = (await adapter.claimNextDue(
        'user-a',
        now,
        const Duration(seconds: 30),
        1,
      ))!;

      await adapter.markSent(
        claim,
        SyncReceipt(clientUuid: 'q-1', serverId: 'srv-1', syncedAt: now),
      );

      expect(await file.exists(), isFalse);
      final saved = (await local.getById('user-a', 'q-1'))!;
      expect(saved.syncStatus, SyncStatus.terkirim);
      expect(saved.content.photoLocalPath, isNull);
      expect(saved.content.thumbnailPath, isNotNull);
      expect(await File(saved.content.thumbnailPath!).exists(), isTrue);
    },
  );

  test('enqueue & sendReports melewati draft invalid, cek ownership, dan trigger SyncPort', () async {
    final validPhoto = await photos.persist(tinyPng);
    final module = ReportsModule(db, auth, sync: syncPort);
    final local = ReportLocalDataSource(db, photos: photos);
    final repo = module.repository as ReportRepositoryImpl;

    await local.insert(
      makeReport(
        id: 'valid-draft',
        status: SyncStatus.draft,
        photoPath: validPhoto.path,
        photoBytes: tinyPng.length,
      ),
    );
    await local.insert(
      makeReport(
        id: 'invalid-draft',
        status: SyncStatus.draft,
        category: null,
        photoPath: null,
      ),
    );
    await local.insert(
      makeReport(
        id: 'failed-a',
        status: SyncStatus.gagalTerkirim,
        photoPath: validPhoto.path,
        photoBytes: tinyPng.length,
        error: 'Timeout jaringan',
      ),
    );
    await local.insert(
      makeReport(
        id: 'failed-b',
        userId: 'user-b',
        status: SyncStatus.gagalTerkirim,
        photoPath: validPhoto.path,
        photoBytes: tinyPng.length,
        error: 'Milik B',
      ),
    );

    // Ownership guard jika akun berubah.
    await expectLater(
      repo.sendReports('user-b', {'failed-b'}, includeDrafts: true),
      throwsStateError,
    );

    final skipped = await repo.sendReports('user-a', {
      'failed-a',
    }, includeDrafts: true);
    expect(skipped, 1);
    expect(syncPort.triggeredUsers, ['user-a']);

    final validDraft = (await repo.getReportById('valid-draft'))!;
    final invalidDraft = (await repo.getReportById('invalid-draft'))!;
    final failedA = (await repo.getReportById('failed-a'))!;
    expect(validDraft.syncStatus, SyncStatus.menungguSinyal);
    expect(invalidDraft.syncStatus, SyncStatus.draft);
    expect(failedA.syncStatus, SyncStatus.menungguSinyal);
    expect(failedA.lastErrorMessage, isNull);

    auth.id = 'user-b';
    final failedB = (await repo.getReportById('failed-b'))!;
    expect(failedB.syncStatus, SyncStatus.gagalTerkirim);
  });

  testWidgets(
    'UI Riwayat & Detail menampilkan error, Kirim Semua, dan Kirim Ulang',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 1800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final local = ReportLocalDataSource(db, photos: photos);
      final repo = ReportRepositoryImpl(local, auth, sync: syncPort);
      final widgetRepo = _WidgetRepository(repo, Zone.root);

      Future<void> settle() async {
        for (var frame = 0; frame < 80; frame++) {
          final pending = widgetRepo.pending;
          await tester.runAsync(() async => await pending);
          await tester.pump(const Duration(milliseconds: 100));
          if (!tester.binding.hasScheduledFrame &&
              identical(pending, widgetRepo.pending)) {
            return;
          }
        }
        fail('Animasi atau pembacaan SQLite belum selesai.');
      }

      await tester.runAsync(() async {
        final photo = await photos.persist(tinyPng);
        await local.insert(
          Report(
            reportId: 'fail-ui',
            userId: 'user-a',
            syncStatus: SyncStatus.gagalTerkirim,
            createdAt: DateTime.utc(2026, 12, 11, 10, 0),
            updatedAt: DateTime.utc(2026, 12, 11, 10, 0),
            lastErrorMessage: 'Koneksi terputus',
            content: ReportContent(
              category: 'Jalan berlubang',
              severity: 'Sedang',
              description: 'Deskripsi fail-ui',
              latitude: -6.2,
              longitude: 106.8,
              gpsAccuracy: 5,
              gpsSource: 'camera',
              photoSource: 'camera',
              locationConfirmed: true,
              photoLocalPath: photo.path,
              photoSizeBytes: tinyPng.length,
            ),
          ),
        );
        await local.insert(
          makeReport(
            id: 'draft-invalid-ui',
            status: SyncStatus.draft,
            category: null,
            photoPath: null,
          ),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyReportHistory(
              repository: widgetRepo,
              tileProvider: MemoryTiles(),
            ),
          ),
        ),
      );
      await settle();

      expect(find.text('Kirim Semua'), findsOneWidget);
      expect(find.text('Koneksi terputus'), findsOneWidget);

      // Buka Detail untuk cek ErrorBanner & Kirim Ulang.
      await tester.tap(find.text('Koneksi terputus'));
      await settle();

      expect(find.byType(MyReportDetail), findsOneWidget);
      expect(find.byType(ErrorBanner), findsOneWidget);
      expect(find.text('Gagal dikirim: Koneksi terputus'), findsOneWidget);
      expect(find.text('Kirim Ulang'), findsOneWidget);

      // Klik Kirim Ulang, centang item, lalu Konfirmasi.
      await tester.tap(find.text('Kirim Ulang'));
      await settle();
      expect(find.text('Kirim ulang laporan?'), findsOneWidget);

      await tester.tap(find.byType(CheckboxListTile));
      await tester.pump();
      await tester.tap(find.text('Konfirmasi'));
      await settle();

      expect(syncPort.triggeredUsers, ['user-a']);
      final updated = await tester.runAsync(
        () => repo.getReportById('fail-ui'),
      );
      expect(updated!.syncStatus, SyncStatus.menungguSinyal);
      expect(updated.lastErrorMessage, isNull);
    },
  );
}
