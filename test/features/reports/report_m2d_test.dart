import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/database/migrations/migration_v1.dart';
import 'package:aspal/core/database/migrations/migration_v2.dart';
import 'package:aspal/features/reports/data/report_history_adapter.dart';
import 'package:aspal/features/reports/data/report_local_data_source.dart';
import 'package:aspal/features/reports/data/report_photos.dart';
import 'package:aspal/features/reports/data/report_repository_impl.dart';
import 'package:aspal/features/reports/domain/models/report.dart';
import 'package:aspal/features/reports/domain/repositories/report_repository.dart';
import 'package:aspal/features/reports/presentation/report_presentation.dart';
import 'package:aspal/features/reports/reports_module.dart';
import 'package:aspal/screens/my_report_detail.dart';
import 'package:aspal/screens/my_report_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fake_ports.dart';
import '../../support/memory_tiles.dart';

class _Account extends Fake implements TokenProvider {
  String? id = 'user-a';
  String? token = 'token-a';

  @override
  Future<String?> getUserId() async => id;

  @override
  Future<String?> getAccessToken() async => token;
}

class _WidgetRepository extends Fake
    implements ReportRepository, ReportRestoring {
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
  Future<List<Report>> getReportsByUser() => _run(repo.getReportsByUser);

  @override
  Future<List<Report>> getReportsByStatus(SyncStatus status) =>
      _run(() => repo.getReportsByStatus(status));

  @override
  Future<Report?> getReportById(String id) =>
      _run(() => repo.getReportById(id));

  @override
  Future<String?> restoreHistoryPage({String? cursor}) =>
      _run(() => repo.restoreHistoryPage(cursor: cursor));

  @override
  Future<Map<String, String>?> activeAuthHeaders() =>
      _run(repo.activeAuthHeaders);
}

void main() {
  sqfliteFfiInit();

  final tinyPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC',
  );

  late Directory dir;
  late AppDatabase db;
  late _Account auth;
  late FakeApiClient api;
  late ReportLocalDataSource local;
  late ReportPhotos photos;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aspal-m2d-');
    db = AppDatabase(
      factory: databaseFactoryFfiNoIsolate,
      filePath: path.join(dir.path, 'aspal.db'),
      migrations: [migrateV1, migrateV2],
    );
    auth = _Account();
    api = FakeApiClient();
    photos = ReportPhotos(supportDirectory: () async => dir);
    local = ReportLocalDataSource(db, photos: photos);
  });

  tearDown(() async {
    await db.close();
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Ignore transient Windows handle during teardown.
      }
    }
  });

  Map<String, dynamic> serverItem(
    String uuid,
    String serverId, {
    String roadCondition = 'MASIH_RUSAK',
    String category = 'Jalan berlubang',
    String description = 'Laporan server',
  }) => {
    'report_id': uuid,
    'server_report_id': serverId,
    'synced_at': '2026-12-11T09:00:00Z',
    'created_at': '2026-12-11T08:00:00Z',
    'photo_remote_url': 'https://example.invalid/media/$serverId-full',
    'thumbnail_url': 'https://example.invalid/media/$serverId-thumb',
    'road_condition': roadCondition,
    'category': category,
    'severity': 'Sedang',
    'description': description,
    'latitude': -6.2,
    'longitude': 106.8,
    'gps_source': 'camera',
    'sync_status': 'TERKIRIM',
  };

  test('HistoryPort restorePage memulihkan TERKIRIM dengan pagination, upsert UUID/server ID, dan tidak menimpa draft/antrean', () async {
    final thumb = await photos.persist(tinyPng);
    final now = DateTime.utc(2026, 12, 11, 8, 0);

    // Seed draft, antrean, dan terkirim lokal (dengan thumbnail lokal).
    await local.insert(
      Report(
        reportId: 'uuid-draft',
        userId: 'user-a',
        syncStatus: SyncStatus.draft,
        createdAt: now,
        updatedAt: now,
        content: const ReportContent(
          category: 'Draft lokal',
          description: 'Jangan ditimpa',
        ),
      ),
    );
    await local.insert(
      Report(
        reportId: 'uuid-queued',
        userId: 'user-a',
        syncStatus: SyncStatus.menungguSinyal,
        createdAt: now,
        updatedAt: now,
        content: const ReportContent(
          category: 'Antrean lokal',
          description: 'Jangan ditimpa',
        ),
      ),
    );
    await local.insert(
      Report(
        reportId: 'uuid-existing-sent',
        userId: 'user-a',
        syncStatus: SyncStatus.terkirim,
        serverReportId: 'srv-1',
        roadCondition: 'MASIH_RUSAK',
        createdAt: now,
        updatedAt: now,
        syncedAt: now,
        content: ReportContent(
          category: 'Lama',
          description: 'Sudah ada lokal',
          thumbnailPath: thumb.path,
        ),
      ),
    );

    var pageCalls = 0;
    api.onRequest = (method, reqPath) {
      expect(method, 'GET');
      expect(reqPath, '/reports/mine');
      pageCalls++;
      if (pageCalls == 1) {
        return ApiResponse(
          statusCode: 200,
          data: {
            'items': [
              serverItem('uuid-draft', 'srv-draft', category: 'Dari server'),
              serverItem('uuid-queued', 'srv-queue', category: 'Dari server'),
              serverItem(
                'uuid-existing-sent',
                'srv-1',
                roadCondition: 'SUDAH_DIPERBAIKI',
                category: 'Diperbarui',
              ),
            ],
            'next_cursor': 'srv-1',
          },
        );
      }
      return ApiResponse(
        statusCode: 200,
        data: {
          'items': [
            serverItem('uuid-reinstalled', 'srv-2', description: 'Halaman 2'),
          ],
          'next_cursor': null,
        },
      );
    };

    final module = ReportsModule(db, auth, api: api);
    final history = module.history as ReportHistoryAdapter;

    final cursor1 = await history.restorePage('user-a');
    expect(cursor1, 'srv-1');
    final cursor2 = await history.restorePage('user-a', cursor: cursor1);
    expect(cursor2, isNull);

    // Draft dan antrean tidak tertimpa.
    final draft = (await local.getById('user-a', 'uuid-draft'))!;
    expect(draft.syncStatus, SyncStatus.draft);
    expect(draft.content.category, 'Draft lokal');

    final queued = (await local.getById('user-a', 'uuid-queued'))!;
    expect(queued.syncStatus, SyncStatus.menungguSinyal);
    expect(queued.content.category, 'Antrean lokal');

    // TERKIRIM ter-upsert namun thumbnail lokal tetap terjaga.
    final updatedSent = (await local.getById('user-a', 'uuid-existing-sent'))!;
    expect(updatedSent.roadCondition, 'SUDAH_DIPERBAIKI');
    expect(updatedSent.content.category, 'Diperbarui');
    expect(updatedSent.content.thumbnailPath, thumb.path);
    expect(
      updatedSent.thumbnailUrl,
      'https://example.invalid/media/srv-1-thumb',
    );

    // Item baru dari server (simulasi reinstall) terpulihkan sebagai TERKIRIM.
    final restored = (await local.getById('user-a', 'uuid-reinstalled'))!;
    expect(restored.syncStatus, SyncStatus.terkirim);
    expect(restored.serverReportId, 'srv-2');
    expect(restored.photoRemoteUrl, 'https://example.invalid/media/srv-2-full');

    // HistoryPort listLocal & getDetail.
    final allHistory = await history.listLocal('user-a');
    expect(allHistory.length, 4);
    final sentOnly = await history.listLocal(
      'user-a',
      filter: SyncStatus.terkirim,
    );
    expect(sentOnly.length, 2);
    final detail = await history.getDetail('uuid-reinstalled');
    expect(detail?.serverId, 'srv-2');
  });

  test('Isolasi akun pada restorePage, listLocal, dan getDetail', () async {
    api.onRequest = (_, _) => ApiResponse(
      statusCode: 200,
      data: {
        'items': [serverItem('uuid-a1', 'srv-a1')],
        'next_cursor': null,
      },
    );

    final module = ReportsModule(db, auth, api: api);
    final history = module.history;

    // Tidak boleh restore untuk akun yang berbeda dari sesi aktif.
    await expectLater(history.restorePage('user-b'), throwsStateError);

    await history.restorePage('user-a');
    expect(await history.listLocal('user-a'), hasLength(1));
    expect(await history.listLocal('user-b'), isEmpty);

    // Pindah akun ke user-b: getDetail milik user-a harus null.
    auth.id = 'user-b';
    expect(await history.getDetail('uuid-a1'), isNull);
  });

  test('restorePage memvalidasi status HTTP/respons dan menyelesaikan URL media relatif', () async {
    final module = ReportsModule(
      db,
      auth,
      api: api,
      mediaBaseUrl: 'https://api.example.test',
    );
    final history = module.history;

    api.onRequest = (_, _) => const ApiResponse(statusCode: 503, data: {});
    await expectLater(
      history.restorePage('user-a'),
      throwsA(
        isA<ApiFailure>().having((e) => e.isTransient, 'transient', true),
      ),
    );

    api.onRequest = (_, _) =>
        const ApiResponse(statusCode: 200, data: {'bad': true});
    await expectLater(history.restorePage('user-a'), throwsFormatException);

    api.onRequest = (_, _) => ApiResponse(
      statusCode: 200,
      data: {
        'items': [
          {
            ...serverItem('uuid-rel', 'srv-rel'),
            'photo_remote_url': '/api/v1/media/full-1',
            'thumbnail_url': '/api/v1/media/thumb-1',
          },
        ],
        'next_cursor': null,
      },
    );
    await history.restorePage('user-a');
    final saved = (await local.getById('user-a', 'uuid-rel'))!;
    expect(
      saved.photoRemoteUrl,
      'https://api.example.test/api/v1/media/full-1',
    );
    expect(saved.thumbnailUrl, 'https://api.example.test/api/v1/media/thumb-1');
  });

  test('AccountDataPort gateway membersihkan reservasi kuota dan account_state tanpa menghapus device_id atau akun lain', () async {
    final sessions = FakeSessionPort();
    addTearDown(sessions.dispose);
    final module = ReportsModule(db, auth, sessions: sessions, photos: photos);
    expect(module.queue, isNotNull);
    expect(module.createQueueAdapter(sessions), isNotNull);
    expect(module.gateway, isA<AccountDataPort>());

    final photoA = await photos.persist(tinyPng);
    final now = DateTime.utc(2026, 12, 11, 10, 0);
    await local.insert(
      Report(
        reportId: 'r-a1',
        userId: 'user-a',
        syncStatus: SyncStatus.draft,
        createdAt: now,
        updatedAt: now,
        content: ReportContent(
          category: 'Lubang',
          photoLocalPath: photoA.path,
          photoSizeBytes: tinyPng.length,
        ),
      ),
    );
    await local.insert(
      Report(
        reportId: 'r-b1',
        userId: 'user-b',
        syncStatus: SyncStatus.menungguSinyal,
        createdAt: now,
        updatedAt: now,
      ),
    );
    await module.quota.reserve('user-a', items: 1, bytes: 1024);
    final rawDb = await db.database;
    await rawDb.insert('account_state', {
      'user_id': 'user-a',
      'last_sync_at': '2026-12-11T10:00:00Z',
    });
    await rawDb.insert('account_state', {
      'user_id': 'user-b',
      'last_sync_at': '2026-12-11T10:00:00Z',
    });
    final deviceBefore = (await rawDb.query('app_state')).single['device_id'];

    expect(await module.gateway.countUnsent('user-a'), 1);
    await module.gateway.clearAccount('user-a');

    expect(await module.gateway.countUnsent('user-a'), 0);
    expect(await module.gateway.countUnsent('user-b'), 1);
    expect(await photoA.exists(), isFalse);
    expect(
      await rawDb.query(
        'quota_reservations',
        where: 'user_id=?',
        whereArgs: ['user-a'],
      ),
      isEmpty,
    );
    expect(
      await rawDb.query(
        'account_state',
        where: 'user_id=?',
        whereArgs: ['user-a'],
      ),
      isEmpty,
    );
    expect(
      await rawDb.query(
        'account_state',
        where: 'user_id=?',
        whereArgs: ['user-b'],
      ),
      hasLength(1),
    );
    expect((await rawDb.query('app_state')).single['device_id'], deviceBefore);
  });

  testWidgets(
    'MyReportHistory memulihkan TERKIRIM, pagination Muat lagi, fallback offline, dan foto lokal -> server -> offline',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 1800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var page = 0;
      api.onRequest = (_, _) {
        page++;
        if (page == 1) {
          return ApiResponse(
            statusCode: 200,
            data: {
              'items': [
                serverItem(
                  'uuid-p1',
                  'srv-p1',
                  category: 'Lubang P1',
                  roadCondition: 'MASIH_RUSAK',
                ),
              ],
              'next_cursor': 'srv-p1',
            },
          );
        }
        return ApiResponse(
          statusCode: 200,
          data: {
            'items': [serverItem('uuid-p2', 'srv-p2', category: 'Retak P2')],
            'next_cursor': null,
          },
        );
      };

      final adapter = ReportHistoryAdapter(local, auth: auth, api: api);
      final repo = ReportRepositoryImpl(local, auth, history: adapter);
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

      expect(find.text('Lubang P1'), findsOneWidget);
      expect(find.text('Muat lagi'), findsOneWidget);

      // Muat halaman 2.
      await tester.tap(find.text('Muat lagi'));
      await settle();
      expect(find.text('Retak P2'), findsOneWidget);
      expect(find.text('Muat lagi'), findsNothing);

      // Buka detail laporan dari server -> tampilkan Kondisi jalan & fallback offline foto.
      await tester.tap(find.text('Lubang P1'));
      await settle();
      expect(find.byType(MyReportDetail), findsOneWidget);
      expect(find.text('Kondisi jalan'), findsOneWidget);
      expect(find.text('MASIH_RUSAK'), findsOneWidget);
      expect(find.byType(ReportPhoto), findsOneWidget);

      // Simulasi offline saat reload history: data SQLite tetap tampil.
      api.nextError = const ApiFailure(
        code: 'OFFLINE',
        message: 'Tidak ada koneksi',
        kind: ApiFailureKind.transient,
      );
      await tester.pageBack();
      await settle();
      expect(find.text('Lubang P1'), findsOneWidget);
      expect(find.text('Retak P2'), findsOneWidget);
    },
  );
}
