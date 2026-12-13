import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/database/migrations/migration_v1.dart';
import 'package:aspal/core/database/migrations/migration_v2.dart';
import 'package:aspal/core/sync/sync_engine.dart';
import 'package:aspal/features/reports/data/report_capture.dart';
import 'package:aspal/features/reports/data/report_exif.dart';
import 'package:aspal/features/reports/data/report_local_data_source.dart';
import 'package:aspal/features/reports/data/report_photos.dart';
import 'package:aspal/features/reports/data/report_queue_adapter.dart';
import 'package:aspal/features/reports/data/report_quota.dart';
import 'package:aspal/features/reports/data/report_repository_impl.dart';
import 'package:aspal/features/reports/domain/models/report.dart';
import 'package:aspal/features/reports/presentation/report_location_map.dart';
import 'package:aspal/features/reports/report_form_service.dart';
import 'package:aspal/features/reports/reports_module.dart';
import 'package:aspal/features/timeline/data/combined_history_service.dart';
import 'package:aspal/features/timeline/data/timeline_migration_v3.dart';
import 'package:aspal/screens/offline_geotagging_camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fake_ports.dart';
import '../../support/memory_tiles.dart';

class _TestAccount extends Fake implements TokenProvider {
  String? userId = 'user-a';

  @override
  Future<String?> getUserId() async => userId;
}

class _StrippingPhotos extends ReportPhotos {
  _StrippingPhotos({required super.supportDirectory, required this.cleanBytes});
  final Uint8List cleanBytes;
  int prepareCalls = 0;

  @override
  Future<Uint8List> prepare(Uint8List input) async {
    prepareCalls++;
    // Simulasi resize/kompresi yang membuang seluruh metadata EXIF.
    return cleanBytes;
  }
}

/// Membuat payload TIFF EXIF GPS valid (little-endian atau big-endian).
Uint8List _buildTiffGps({
  required String latRef,
  required List<(int, int)> latDms,
  required String lonRef,
  required List<(int, int)> lonDms,
  Endian endian = Endian.little,
}) {
  // Layout:
  // 0..7   : TIFF header (II/MM, 42, IFD0 offset = 8)
  // 8..25  : IFD0 (1 entry: 0x8825 GPSInfoIFDPointer -> offset 26) + 4-byte next=0
  // 26..79 : GPS IFD (4 entries: LatRef, Lat, LonRef, Lon) + 4-byte next=0
  // 80..103: GPSLatitude rationals (3 * 8 bytes)
  // 104..127: GPSLongitude rationals (3 * 8 bytes)
  final bytes = Uint8List(128);
  final view = ByteData.sublistView(bytes);
  if (endian == Endian.little) {
    bytes[0] = 0x49;
    bytes[1] = 0x49;
  } else {
    bytes[0] = 0x4D;
    bytes[1] = 0x4D;
  }
  view.setUint16(2, 42, endian);
  view.setUint32(4, 8, endian);

  // IFD0 at 8
  view.setUint16(8, 1, endian);
  view.setUint16(10, 0x8825, endian); // GPSInfoIFDPointer
  view.setUint16(12, 4, endian); // LONG
  view.setUint32(14, 1, endian);
  view.setUint32(18, 26, endian); // GPS IFD offset
  view.setUint32(22, 0, endian);

  // GPS IFD at 26
  view.setUint16(26, 4, endian);
  void writeEntry(int index, int tag, int type, int count, int valueOrOffset) {
    final pos = 28 + index * 12;
    view.setUint16(pos, tag, endian);
    view.setUint16(pos + 2, type, endian);
    view.setUint32(pos + 4, count, endian);
    view.setUint32(pos + 8, valueOrOffset, endian);
  }

  // Inline ASCII entries (count=2 -> "<char>\0" at pos+8)
  writeEntry(0, 0x0001, 2, 2, 0);
  bytes[28 + 0 * 12 + 8] = latRef.codeUnitAt(0);
  bytes[28 + 0 * 12 + 9] = 0;

  writeEntry(1, 0x0002, 5, 3, 80);

  writeEntry(2, 0x0003, 2, 2, 0);
  bytes[28 + 2 * 12 + 8] = lonRef.codeUnitAt(0);
  bytes[28 + 2 * 12 + 9] = 0;

  writeEntry(3, 0x0004, 5, 3, 104);
  view.setUint32(28 + 4 * 12, 0, endian);

  for (var i = 0; i < 3; i++) {
    view.setUint32(80 + i * 8, latDms[i].$1, endian);
    view.setUint32(80 + i * 8 + 4, latDms[i].$2, endian);
    view.setUint32(104 + i * 8, lonDms[i].$1, endian);
    view.setUint32(104 + i * 8 + 4, lonDms[i].$2, endian);
  }
  return bytes;
}

Uint8List _wrapJpegApp1Exif(Uint8List tiffPayload) {
  final exifPrefix = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00];
  final segLen = 2 + exifPrefix.length + tiffPayload.length;
  final out = BytesBuilder()
    ..add([0xFF, 0xD8]) // SOI
    ..add([0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF]) // APP1
    ..add(exifPrefix)
    ..add(tiffPayload)
    ..add([0xFF, 0xD9]); // EOI
  return out.toBytes();
}

Uint8List _injectPngExifChunk(Uint8List pngBytes, Uint8List tiffPayload) {
  // Masukkan chunk `eXIf` tepat sebelum chunk `IEND` (12 byte terakhir).
  final prefix = pngBytes.sublist(0, pngBytes.length - 12);
  final iend = pngBytes.sublist(pngBytes.length - 12);
  final lenBytes = ByteData(4)..setUint32(0, tiffPayload.length, Endian.big);
  final out = BytesBuilder()
    ..add(prefix)
    ..add(lenBytes.buffer.asUint8List())
    ..add(ascii.encode('eXIf'))
    ..add(tiffPayload)
    ..add([0, 0, 0, 0]) // CRC dummy (parser EXIF tidak memblokir CRC)
    ..add(iend);
  return out.toBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  final tinyPng = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC',
  );

  late Directory dir;
  late AppDatabase db;
  late ReportPhotos photos;
  late _TestAccount account;
  late ReportLocalDataSource local;
  late ReportRepositoryImpl repo;
  late ReportFormService form;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aspal_i3d_');
    db = AppDatabase(
      factory: databaseFactoryFfiNoIsolate,
      filePath: path.join(dir.path, 'aspal.db'),
    );
    photos = ReportPhotos(supportDirectory: () async => dir);
    account = _TestAccount();
    local = ReportLocalDataSource(db, photos: photos);
    repo = ReportRepositoryImpl(local, account);
    form = ReportFormService(repo, photos: photos);
  });

  tearDown(() async {
    await db.close();
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Abaikan handle sementara di Windows.
      }
    }
  });

  group('EXIF GPS Parser (JPEG LE/BE, PNG eXIf, missing, corrupt)', () {
    test(
      'membaca EXIF GPS JPEG little-endian dan big-endian dengan akurat',
      () {
        // Padang: -0.9471 (0° 56' 49.56" S), 100.3543 (100° 21' 15.48" E)
        final leJpeg = _wrapJpegApp1Exif(
          _buildTiffGps(
            latRef: 'S',
            latDms: [(0, 1), (56, 1), (4956, 100)],
            lonRef: 'E',
            lonDms: [(100, 1), (21, 1), (1548, 100)],
            endian: Endian.little,
          ),
        );
        final leRes = extractExifGps(leJpeg);
        expect(leRes.status, ExifGpsStatus.found);
        expect(leRes.latitude, closeTo(-0.9471, 0.0001));
        expect(leRes.longitude, closeTo(100.3543, 0.0001));

        // Big-endian North/West: 37° 46' 29.64" N, 122° 25' 9.84" W
        final beJpeg = _wrapJpegApp1Exif(
          _buildTiffGps(
            latRef: 'N',
            latDms: [(37, 1), (46, 1), (2964, 100)],
            lonRef: 'W',
            lonDms: [(122, 1), (25, 1), (984, 100)],
            endian: Endian.big,
          ),
        );
        final beRes = extractExifGps(beJpeg);
        expect(beRes.status, ExifGpsStatus.found);
        expect(beRes.latitude, closeTo(37.7749, 0.0001));
        expect(beRes.longitude, closeTo(-122.4194, 0.0001));
      },
    );

    test('membaca EXIF GPS dari chunk eXIf PNG', () {
      final tiff = _buildTiffGps(
        latRef: 'S',
        latDms: [(6, 1), (12, 1), (0, 1)],
        lonRef: 'E',
        lonDms: [(106, 1), (48, 1), (0, 1)],
      );
      final pngWithExif = _injectPngExifChunk(tinyPng, tiff);
      final res = extractExifGps(pngWithExif);
      expect(res.status, ExifGpsStatus.found);
      expect(res.latitude, closeTo(-6.2, 0.0001));
      expect(res.longitude, closeTo(106.8, 0.0001));
    });

    test('menangani metadata hilang, terpotong, denominator 0, out-of-range, dan (0,0)', () {
      expect(extractExifGps(tinyPng).status, ExifGpsStatus.missing);
      expect(extractExifGps(Uint8List(0)).status, ExifGpsStatus.missing);

      // APP1 EXIF terpotong
      final truncated = Uint8List.fromList([
        0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x50,
        0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
        0x49, 0x49, 0x2A, // terpotong
      ]);
      expect(extractExifGps(truncated).status, ExifGpsStatus.invalid);

      // Denominator nol
      final zeroDen = _wrapJpegApp1Exif(
        _buildTiffGps(
          latRef: 'S',
          latDms: [(1, 0), (0, 1), (0, 1)],
          lonRef: 'E',
          lonDms: [(100, 1), (0, 1), (0, 1)],
        ),
      );
      expect(extractExifGps(zeroDen).status, ExifGpsStatus.invalid);

      // Latitude > 90
      final outOfRange = _wrapJpegApp1Exif(
        _buildTiffGps(
          latRef: 'N',
          latDms: [(95, 1), (0, 1), (0, 1)],
          lonRef: 'E',
          lonDms: [(100, 1), (0, 1), (0, 1)],
        ),
      );
      expect(extractExifGps(outOfRange).status, ExifGpsStatus.invalid);

      // Ref tidak valid ('X')
      final badRef = _wrapJpegApp1Exif(
        _buildTiffGps(
          latRef: 'X',
          latDms: [(1, 1), (0, 1), (0, 1)],
          lonRef: 'E',
          lonDms: [(100, 1), (0, 1), (0, 1)],
        ),
      );
      expect(extractExifGps(badRef).status, ExifGpsStatus.invalid);

      // Placeholder (0, 0)
      final nullIsland = _wrapJpegApp1Exif(
        _buildTiffGps(
          latRef: 'N',
          latDms: [(0, 1), (0, 1), (0, 1)],
          lonRef: 'E',
          lonDms: [(0, 1), (0, 1), (0, 1)],
        ),
      );
      expect(extractExifGps(nullIsland).status, ExifGpsStatus.invalid);
    });
  });

  group(
    'ReportCapture — Kamera, Galeri EXIF/tanpa EXIF, Metadata Rusak, GPS Gagal',
    () {
      test('galeri membaca EXIF dari foto asli sebelum kompresi, tanpa GPS perangkat & gps_accuracy null', () async {
        final tiff = _buildTiffGps(
          latRef: 'S',
          latDms: [(0, 1), (56, 1), (4956, 100)],
          lonRef: 'E',
          lonDms: [(100, 1), (21, 1), (1548, 100)],
        );
        final rawWithExif = _injectPngExifChunk(tinyPng, tiff);
        final stripping = _StrippingPhotos(
          supportDirectory: () async => dir,
          cleanBytes: tinyPng,
        );
        var gpsCalls = 0;

        final capture = ReportCapture(
          photos: stripping,
          pick: (_) async => XFile.fromData(rawWithExif),
          locate: () async {
            gpsCalls++;
            throw StateError('Galeri tidak boleh mengakses GPS otomatis');
          },
        );

        final photo = (await capture.capture(ImageSource.gallery))!;
        expect(gpsCalls, 0);
        expect(stripping.prepareCalls, 1);
        expect(photo.bytes, tinyPng); // hasil kompresi sudah tanpa EXIF
        expect(photo.photoSource, ReportPhotoSource.gallery);
        expect(photo.source, ReportGpsSource.exif);
        expect(photo.exifStatus, ExifGpsStatus.found);
        expect(photo.location, isNotNull);
        expect(photo.location!.latitude, closeTo(-0.9471, 0.0001));
        expect(photo.location!.longitude, closeTo(100.3543, 0.0001));
        // Akurasi EXIF tidak diketahui -> WAJIB null, bukan akurasi palsu.
        expect(photo.location!.accuracy, isNull);
      });

      test('galeri tanpa EXIF, EXIF rusak, dan EXIF tidak dapat diakses ditangani aman', () async {
        var gpsCalls = 0;
        Future<CaptureLocation> failGps() async {
          gpsCalls++;
          throw StateError('unexpected');
        }

        // 1. Tanpa EXIF
        final noExifCapture = ReportCapture(
          photos: photos,
          pick: (_) async => XFile.fromData(tinyPng),
          locate: failGps,
        );
        final noExif = (await noExifCapture.capture(ImageSource.gallery))!;
        expect(noExif.photoSource, ReportPhotoSource.gallery);
        expect(noExif.source, ReportGpsSource.manual);
        expect(noExif.exifStatus, ExifGpsStatus.missing);
        expect(noExif.location, isNull);
        expect(noExif.warning, contains('EXIF'));

        // 2. EXIF rusak
        final corruptExifCapture = ReportCapture(
          photos: photos,
          pick: (_) async => XFile.fromData(tinyPng),
          locate: failGps,
          readExif: (_) => const ExifGpsResult.invalid(),
        );
        final corrupt = (await corruptExifCapture.capture(
          ImageSource.gallery,
        ))!;
        expect(corrupt.source, ReportGpsSource.manual);
        expect(corrupt.exifStatus, ExifGpsStatus.invalid);
        expect(corrupt.location, isNull);
        expect(corrupt.warning, contains('tidak valid'));

        // 3. EXIF throw exception -> unreadable
        final unreadableCapture = ReportCapture(
          photos: photos,
          pick: (_) async => XFile.fromData(tinyPng),
          locate: failGps,
          readExif: (_) => throw StateError('permission denied'),
        );
        final unreadable = (await unreadableCapture.capture(
          ImageSource.gallery,
        ))!;
        expect(unreadable.source, ReportGpsSource.manual);
        expect(unreadable.exifStatus, ExifGpsStatus.unreadable);
        expect(unreadable.location, isNull);
        expect(unreadable.warning, contains('tidak dapat diakses'));
        expect(gpsCalls, 0);
      });

      test('kamera menyimpan gps_source camera, akurasi asli, dan menormalisasi akurasi invalid ke null', () async {
        final captureValid = ReportCapture(
          photos: photos,
          pick: (_) async => XFile.fromData(tinyPng),
          locate: () async =>
              (latitude: -0.9471, longitude: 100.3543, accuracy: 6.5),
        );
        final ok = (await captureValid.capture(ImageSource.camera))!;
        expect(ok.photoSource, ReportPhotoSource.camera);
        expect(ok.source, ReportGpsSource.camera);
        expect(ok.location?.accuracy, 6.5);

        final captureNegAcc = ReportCapture(
          photos: photos,
          pick: (_) async => XFile.fromData(tinyPng),
          locate: () async =>
              (latitude: -0.9471, longitude: 100.3543, accuracy: -1.0),
        );
        final neg = (await captureNegAcc.capture(ImageSource.camera))!;
        expect(neg.location?.accuracy, isNull);

        final captureTimeout = ReportCapture(
          photos: photos,
          pick: (_) async => XFile.fromData(tinyPng),
          locate: () async => throw TimeoutException('timeout'),
        );
        final failed = (await captureTimeout.capture(ImageSource.camera))!;
        expect(failed.location, isNull);
        expect(failed.warning, contains('5 detik'));
      });
    },
  );

  group('Validasi Konfirmasi Lokasi, Kirim Semua, Wire Payload, & Sync Tanpa GPS Ulang', () {
    test('Kirim menolak lokasi belum terkonfirmasi (termasuk EXIF) dan memastikan gps_accuracy null untuk non-GPS', () async {
      // EXIF sebagai titik awal belum terkonfirmasi -> ditolak saat Kirim.
      await expectLater(
        form.save(
          newPhoto: tinyPng,
          photoSource: ReportPhotoSource.gallery,
          source: ReportGpsSource.exif,
          locationConfirmed: false,
          accuracy: 99, // harus diabaikan/dinolkan untuk exif
          latitude: '-0.9471',
          longitude: '100.3543',
          category: 'Lubang',
          send: true,
        ),
        throwsFormatException,
      );
      expect(await repo.getReportsByUser(), isEmpty);

      // Simpan sebagai draft EXIF belum terkonfirmasi -> diizinkan, gps_accuracy = null.
      await form.save(
        newPhoto: tinyPng,
        photoSource: ReportPhotoSource.gallery,
        source: ReportGpsSource.exif,
        locationConfirmed: false,
        accuracy: 99,
        latitude: '-0.9471',
        longitude: '100.3543',
        category: 'Lubang',
        send: false,
      );
      final draft = (await repo.getReportsByUser()).single;
      expect(draft.syncStatus, SyncStatus.draft);
      expect(draft.content.photoSource, ReportPhotoSource.gallery);
      expect(draft.content.gpsSource, ReportGpsSource.exif);
      expect(draft.content.gpsAccuracy, isNull);
      expect(draft.content.locationConfirmed, isFalse);

      // Konfirmasi lokasi -> Kirim berhasil, gps_accuracy tetap null.
      await form.save(
        editing: draft,
        existingPath: draft.content.photoLocalPath,
        photoSource: ReportPhotoSource.gallery,
        source: ReportGpsSource.exif,
        locationConfirmed: true,
        accuracy: 12,
        latitude: '-0.9471',
        longitude: '100.3543',
        category: 'Lubang',
        send: true,
      );
      final queued = (await repo.getReportById(draft.reportId))!;
      expect(queued.syncStatus, SyncStatus.menungguSinyal);
      expect(queued.content.locationConfirmed, isTrue);
      expect(queued.content.gpsSource, ReportGpsSource.exif);
      expect(queued.content.gpsAccuracy, isNull);
    });

    test('Kirim Semua (enqueueValidDrafts & CombinedHistoryService.triggerSyncAll) melewati draft belum terkonfirmasi', () async {
      final syncPort = FakeSyncPort();
      addTearDown(syncPort.dispose);
      final module = ReportsModule(db, account, sync: syncPort, photos: photos);
      final modForm = ReportFormService(module.repository, photos: photos);

      // Draft 1: Galeri EXIF lengkap TAPI belum dikonfirmasi -> harus dilewati!
      await modForm.save(
        newPhoto: tinyPng,
        photoSource: ReportPhotoSource.gallery,
        source: ReportGpsSource.exif,
        locationConfirmed: false,
        latitude: '-0.9471',
        longitude: '100.3543',
        category: 'Lubang',
      );
      // Draft 2: Kamera lengkap dan SUDAH dikonfirmasi -> harus masuk antrean!
      await modForm.save(
        newPhoto: tinyPng,
        photoSource: ReportPhotoSource.camera,
        source: ReportGpsSource.camera,
        locationConfirmed: true,
        accuracy: 4.2,
        latitude: '-0.9480',
        longitude: '100.3550',
        category: 'Retak',
      );
      // Draft 3: Galeri device_gps lengkap dan SUDAH dikonfirmasi -> harus masuk antrean!
      await modForm.save(
        newPhoto: tinyPng,
        photoSource: ReportPhotoSource.gallery,
        source: ReportGpsSource.deviceGps,
        locationConfirmed: true,
        accuracy: 7.5,
        latitude: '-0.9490',
        longitude: '100.3560',
        category: 'Amblas',
      );

      final session = FakeSessionPort(
        initialSession: SessionSnapshot(
          userId: 'user-a',
          accessTokenExpiresAt: DateTime.now().toUtc().add(
            const Duration(hours: 1),
          ),
          offlineSessionExpiresAt: DateTime.now().toUtc().add(
            const Duration(days: 1),
          ),
          sessionGeneration: 1,
        ),
      );
      addTearDown(session.dispose);

      final combined = CombinedHistoryService(
        reportHistory: module.history,
        followupHistory: FakeHistoryPort(SyncKind.followup),
        session: session,
        sync: syncPort,
        enqueueReportDrafts: module.enqueueValidDrafts,
      );

      final skipped = await combined.triggerSyncAll();
      expect(skipped, 1);
      expect(syncPort.triggeredUsers, ['user-a']);

      final drafts = await module.repository.getReportsByStatus(
        SyncStatus.draft,
      );
      final queued = await module.repository.getReportsByStatus(
        SyncStatus.menungguSinyal,
      );
      expect(drafts, hasLength(1));
      expect(drafts.single.content.gpsSource, ReportGpsSource.exif);
      expect(drafts.single.content.locationConfirmed, isFalse);
      expect(queued, hasLength(2));
      expect(
        queued.map((r) => r.content.gpsSource),
        unorderedEquals([ReportGpsSource.camera, ReportGpsSource.deviceGps]),
      );
    });

    test('reportPayload menormalisasi gps_source untuk API v1 dan SyncEngine/retry tidak mengubah koordinat', () async {
      final now = DateTime.utc(2026, 12, 13, 6, 0);
      final sessions = FakeSessionPort(
        initialSession: SessionSnapshot(
          userId: 'user-a',
          accessTokenExpiresAt: now.add(const Duration(hours: 1)),
          offlineSessionExpiresAt: now.add(const Duration(days: 1)),
          sessionGeneration: 1,
        ),
      );
      addTearDown(sessions.dispose);

      // Cek normalisasi wire payload untuk keempat gps_source.
      for (final (localSource, wireSource) in [
        (ReportGpsSource.camera, 'camera'),
        (ReportGpsSource.exif, 'manual'),
        (ReportGpsSource.deviceGps, 'manual'),
        (ReportGpsSource.manual, 'manual'),
      ]) {
        final payload = reportPayload({
          'report_id': 'id-1',
          'category': 'Lubang',
          'severity': 'Sedang',
          'description': 'uji',
          'latitude': -0.9471,
          'longitude': 100.3543,
          'gps_accuracy': null,
          'gps_source': localSource,
          'photo_source': 'gallery',
          'location_confirmed': 1,
          'created_at': now.toIso8601String(),
        });
        expect(payload['gps_source'], wireSource);
        expect(payload['gps_accuracy'], isNull);
        expect(payload.containsKey('photo_source'), isFalse);
        expect(payload.containsKey('location_confirmed'), isFalse);
      }

      // Masukkan laporan galeri EXIF terkonfirmasi, lalu uji retry via SyncEngine.
      await form.save(
        newPhoto: tinyPng,
        photoSource: ReportPhotoSource.gallery,
        source: ReportGpsSource.exif,
        locationConfirmed: true,
        latitude: '-0.947123',
        longitude: '100.354321',
        category: 'Lubang',
        send: true,
      );
      final report = (await repo.getReportsByUser()).single;

      final api = FakeApiClient();
      final sentPayloads = <Map<String, dynamic>>[];
      var attempt = 0;
      api.onUpload = (reqPath, fields) {
        attempt++;
        final body = jsonDecode(fields['data']!) as Map<String, dynamic>;
        sentPayloads.add(body);
        if (attempt == 1) {
          throw const ApiFailure(
            code: 'SERVER_503',
            message: 'Sementara sibuk',
            kind: ApiFailureKind.transient,
            httpStatus: 503,
          );
        }
        return ApiResponse(
          statusCode: 201,
          data: {
            'server_report_id': 'srv-exif-1',
            'synced_at': now.add(const Duration(minutes: 1)).toIso8601String(),
            'road_condition': 'MASIH_RUSAK',
          },
        );
      };

      var clockNow = now;
      final adapter = ReportQueueAdapter(
        db,
        sessions,
        clock: () => clockNow,
        photos: photos,
      );
      final conn = FakeConnectivityPort(initialReachable: true);
      addTearDown(conn.dispose);
      final engine = SyncEngine(
        sessionPort: sessions,
        apiClient: api,
        connectivityPort: conn,
        adapters: [adapter],
        scheduleForegroundRetries: false,
        clock: () => clockNow,
      );
      addTearDown(engine.dispose);

      // Percobaan 1: transient 503 -> dijadwalkan retry tanpa mengubah koordinat.
      await engine.trigger('user-a');
      clockNow = clockNow.add(const Duration(seconds: 35));
      // Percobaan 2: sukses dengan koordinat & report_id identik (idempoten).
      await engine.trigger('user-a');

      expect(sentPayloads, hasLength(2));
      expect(sentPayloads[0], equals(sentPayloads[1]));
      expect(sentPayloads[0]['report_id'], report.reportId);
      expect(sentPayloads[0]['latitude'], -0.947123);
      expect(sentPayloads[0]['longitude'], 100.354321);
      expect(sentPayloads[0]['gps_source'], 'manual');
      expect(sentPayloads[0]['gps_accuracy'], isNull);

      final synced = (await repo.getReportById(report.reportId))!;
      expect(synced.syncStatus, SyncStatus.terkirim);
      // Nilai gps_source lokal tetap 'exif' (tidak tertimpa).
      expect(synced.content.gpsSource, ReportGpsSource.exif);
      expect(synced.content.photoSource, ReportPhotoSource.gallery);
      expect(synced.content.locationConfirmed, isTrue);
    });
  });

  group(
    'Migrasi SQLite Non-Destructive (v3 -> v4) & Kompatibilitas Antrean Lama',
    () {
      test('upgrade v3 ke v4 mempertahankan data lama, isolasi akun, media, dan antrean tanpa kehilangan data', () async {
        final migDir = await Directory.systemTemp.createTemp('aspal_mig_v4_');
        addTearDown(() async {
          if (await migDir.exists()) await migDir.delete(recursive: true);
        });
        final migPath = path.join(migDir.path, 'aspal.db');
        final migPhotos = ReportPhotos(supportDirectory: () async => migDir);
        final photoQueued = await migPhotos.persist(tinyPng);
        final photoFailed = await migPhotos.persist(tinyPng);
        final photoDraft = await migPhotos.persist(tinyPng);
        final now = DateTime.utc(2026, 12, 12, 10, 0);

        // 1. Buat database v3 aktual (v1 + v2 + v3).
        final storeV3 = AppDatabase(
          factory: databaseFactoryFfiNoIsolate,
          filePath: migPath,
          migrations: [migrateV1, migrateV2, migrateV3],
        );
        final rawV3 = await storeV3.database;
        expect(await rawV3.getVersion(), 3);
        final deviceIdBefore =
            (await rawV3.query('app_state')).single['device_id'] as String;

        Future<void> seedV3({
          required String id,
          required String userId,
          required String status,
          String? gpsSource = 'camera',
          double? lat = -0.9471,
          double? lng = 100.3543,
          String? photoPath,
          int? photoBytes,
          String? serverId,
        }) => rawV3.insert('reports', {
          'report_id': id,
          'user_id': userId,
          'category': 'Lubang',
          'severity': 'Sedang',
          'description': 'Laporan $id',
          'latitude': lat,
          'longitude': lng,
          'gps_accuracy': gpsSource == 'camera' ? 5.0 : null,
          'gps_source': gpsSource,
          'photo_local_path': photoPath,
          'photo_size_bytes': photoBytes,
          'sync_status': status,
          'server_report_id': serverId,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
          'synced_at': serverId == null ? null : now.toIso8601String(),
        });

        await seedV3(
          id: 'legacy-draft-a',
          userId: 'user-a',
          status: 'DRAFT',
          gpsSource: 'manual',
          photoPath: photoDraft.path,
          photoBytes: tinyPng.length,
        );
        await seedV3(
          id: 'legacy-queued-a',
          userId: 'user-a',
          status: 'MENUNGGU_SINYAL',
          gpsSource: 'camera',
          photoPath: photoQueued.path,
          photoBytes: tinyPng.length,
        );
        await seedV3(
          id: 'legacy-failed-a',
          userId: 'user-a',
          status: 'GAGAL_TERKIRIM',
          gpsSource: 'manual',
          photoPath: photoFailed.path,
          photoBytes: tinyPng.length,
        );
        await seedV3(
          id: 'legacy-sent-a',
          userId: 'user-a',
          status: 'TERKIRIM',
          gpsSource: 'camera',
          serverId: 'srv-old-1',
        );
        await seedV3(
          id: 'legacy-queued-b',
          userId: 'user-b',
          status: 'MENUNGGU_SINYAL',
          gpsSource: 'camera',
          photoPath: photoQueued.path,
          photoBytes: tinyPng.length,
        );
        await rawV3.insert('sync_attempts', {
          'entity_type': 'report',
          'entity_id': 'legacy-failed-a',
          'attempt_no': 1,
          'attempted_at': now.toIso8601String(),
          'trigger': 'queue',
          'result': 'GAGAL_TERKIRIM',
          'error_message': 'Timeout lama',
        });
        await storeV3.close();

        // 2. Buka ulang dengan migrasi default (v4).
        final storeV4 = AppDatabase(
          factory: databaseFactoryFfiNoIsolate,
          filePath: migPath,
        );
        addTearDown(storeV4.close);
        final rawV4 = await storeV4.database;
        expect(await rawV4.getVersion(), AppDatabase.defaultMigrations.length);

        final cols = (await rawV4.rawQuery('PRAGMA table_info(reports)'))
            .map((r) => r['name'])
            .toSet();
        expect(cols, containsAll(['photo_source', 'location_confirmed']));
        expect(
          (await rawV4.query('app_state')).single['device_id'],
          deviceIdBefore,
        );
        expect(await rawV4.query('sync_attempts'), hasLength(1));

        final v4Local = ReportLocalDataSource(storeV4, photos: migPhotos);
        final legacyDraft = (await v4Local.getById(
          'user-a',
          'legacy-draft-a',
        ))!;
        final legacyQueued = (await v4Local.getById(
          'user-a',
          'legacy-queued-a',
        ))!;
        final legacyFailed = (await v4Local.getById(
          'user-a',
          'legacy-failed-a',
        ))!;
        final legacySent = (await v4Local.getById('user-a', 'legacy-sent-a'))!;
        final legacyOther = (await v4Local.getById(
          'user-b',
          'legacy-queued-b',
        ))!;

        // Draft lama tetap perlu konfirmasi; item antrean/gagal/terkirim lama terkompatibilitas.
        expect(legacyDraft.content.locationConfirmed, isFalse);
        expect(legacyDraft.content.photoSource, ReportPhotoSource.gallery);
        expect(legacyQueued.content.locationConfirmed, isTrue);
        expect(legacyQueued.content.photoSource, ReportPhotoSource.camera);
        expect(legacyFailed.content.locationConfirmed, isTrue);
        expect(legacyFailed.content.photoSource, ReportPhotoSource.gallery);
        expect(legacySent.content.locationConfirmed, isTrue);
        expect(legacyOther.content.locationConfirmed, isTrue);
        // Isolasi akun tetap terjaga.
        expect(await v4Local.getById('user-a', 'legacy-queued-b'), isNull);
        // Media lokal tidak terhapus saat migrasi.
        expect(await photoQueued.exists(), isTrue);
        expect(await photoFailed.exists(), isTrue);
        expect(await photoDraft.exists(), isTrue);

        // Kirim Semua melewati draft lama yg belum terkonfirmasi, tanpa mengganggu antrean lama.
        final skipped = await v4Local.enqueue(
          'user-a',
          const {},
          includeDrafts: true,
        );
        expect(skipped, 1);
        expect(
          (await v4Local.getById('user-a', 'legacy-draft-a'))!.syncStatus,
          SyncStatus.draft,
        );

        // Antrean lama (MENUNGGU_SINYAL) & gagal lama (requeueFailed) tetap bisa diproses!
        final sessions = FakeSessionPort(
          initialSession: SessionSnapshot(
            userId: 'user-a',
            accessTokenExpiresAt: now.add(const Duration(hours: 1)),
            offlineSessionExpiresAt: now.add(const Duration(days: 1)),
            sessionGeneration: 1,
          ),
        );
        addTearDown(sessions.dispose);
        final queue = ReportQueueAdapter(
          storeV4,
          sessions,
          clock: () => now,
          photos: migPhotos,
        );
        final claim = await queue.claimNextDue(
          'user-a',
          now,
          const Duration(minutes: 2),
          1,
        );
        expect(claim?.item.clientUuid, 'legacy-queued-a');
        expect(await queue.requeueFailed('user-a', 'legacy-failed-a'), isTrue);
        expect(
          (await v4Local.getById('user-a', 'legacy-failed-a'))!.syncStatus,
          SyncStatus.menungguSinyal,
        );
      });
    },
  );

  group('UI Widget Tests — Marker OSM, Konfirmasi Ulang, Draft Persistence, & Fallback Offline', () {
    void configureLargeViewport(WidgetTester tester) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 1800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    testWidgets(
      'pemilihan marker interaktif pada OpenStreetMap memperbarui koordinat saat peta digeser dan mendukung GPS terkini',
      (tester) async {
        configureLargeViewport(tester);
        var gpsCalls = 0;
        PickedLocationResult? pickedResult;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    pickedResult = await Navigator.push<PickedLocationResult>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ReportLocationPickerScreen(
                          initialLatitude: -0.9471,
                          initialLongitude: 100.3543,
                          initialGpsSource: ReportGpsSource.exif,
                          tileProvider: MemoryTiles(),
                          onRequestCurrentGps: () async {
                            gpsCalls++;
                            return (
                              location: (
                                latitude: -0.9500,
                                longitude: 100.3600,
                                accuracy: 8.5,
                              ),
                              warning: null,
                            );
                          },
                        ),
                      ),
                    );
                  },
                  child: const Text('Buka Peta'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Peta'));
        await tester.pumpAndSettle();

        // Awalnya titik berasal dari EXIF dan pin tengah tampil.
        expect(
          find.byKey(const ValueKey('center-location-pin')),
          findsOneWidget,
        );
        expect(find.text('OpenStreetMap contributors'), findsOneWidget);
        expect(find.textContaining('Metadata EXIF foto'), findsOneWidget);
        final initialText = tester
            .widget<Text>(
              find.byKey(const ValueKey('picker-coordinate-preview')),
            )
            .data!;

        // Geser peta -> koordinat tengah berubah dan sumber menjadi manual tanpa akurasi palsu.
        await tester.drag(find.byType(FlutterMap), const Offset(-120, -80));
        await tester.pumpAndSettle();
        final movedText = tester
            .widget<Text>(
              find.byKey(const ValueKey('picker-coordinate-preview')),
            )
            .data!;
        expect(movedText, isNot(equals(initialText)));
        expect(find.textContaining('Koordinat manual'), findsOneWidget);

        // Alternatif GPS terkini: Batal tidak memanggil GPS, Setuju memanggil GPS.
        await tester.tap(find.text('Gunakan GPS Terkini'));
        await tester.pumpAndSettle();
        expect(find.text('Gunakan GPS Perangkat Terkini?'), findsOneWidget);
        await tester.tap(find.text('Batal'));
        await tester.pumpAndSettle();
        expect(gpsCalls, 0);

        await tester.tap(find.text('Gunakan GPS Terkini'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Ya, Saya di Lokasi'));
        await tester.pumpAndSettle();
        expect(gpsCalls, 1);
        expect(find.textContaining('GPS perangkat terkini'), findsOneWidget);
        expect(find.textContaining('-0.950000'), findsOneWidget);

        // Geser peta lagi -> sumber kembali manual & akurasi direset ke null.
        await tester.drag(find.byType(FlutterMap), const Offset(90, 50));
        await tester.pumpAndSettle();
        expect(find.textContaining('Koordinat manual'), findsOneWidget);

        // Konfirmasi lokasi -> mengembalikan hasil terkonfirmasi dengan gpsAccuracy null.
        await tester.tap(find.byKey(const ValueKey('picker-confirm-location')));
        await tester.pumpAndSettle();

        expect(pickedResult, isNotNull);
        expect(pickedResult!.confirmed, isTrue);
        expect(pickedResult!.gpsSource, ReportGpsSource.manual);
        expect(pickedResult!.gpsAccuracy, isNull);
      },
    );

    testWidgets(
      'fallback offline: tetap bisa konfirmasi koordinat EXIF yang diketahui saat tile gagal',
      (tester) async {
        configureLargeViewport(tester);
        PickedLocationResult? pickedResult;
        final offlineTiles = NetworkTileProvider(
          httpClient: MockClient(
            (_) async => throw const SocketException('Offline tile test'),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    pickedResult = await Navigator.push<PickedLocationResult>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ReportLocationPickerScreen(
                          initialLatitude: -0.9471,
                          initialLongitude: 100.3543,
                          initialGpsSource: ReportGpsSource.exif,
                          tileProvider: offlineTiles,
                        ),
                      ),
                    );
                  },
                  child: const Text('Buka Offline'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Offline'));
        await tester.pumpAndSettle();

        // Banner fallback offline tampil, namun tombol Konfirmasi Lokasi tetap aktif untuk EXIF!
        expect(
          find.textContaining('Peta dasar tidak tersedia saat offline'),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('picker-confirm-location')));
        await tester.pumpAndSettle();

        expect(pickedResult, isNotNull);
        expect(pickedResult!.confirmed, isTrue);
        expect(pickedResult!.gpsSource, ReportGpsSource.exif);
        expect(pickedResult!.latitude, closeTo(-0.9471, 0.0001));
        expect(pickedResult!.longitude, closeTo(100.3543, 0.0001));
        expect(pickedResult!.gpsAccuracy, isNull);
      },
    );

    testWidgets(
      'pemilih lokasi tidak overflow saat viewport sempit dengan keyboard, banner offline, dan input manual terbuka',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 640);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final errors = <FlutterErrorDetails>[];
        final previousOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          errors.add(details);
        };
        try {
          PickedLocationResult? pickedResult;
          final offlineTiles = NetworkTileProvider(
            httpClient: MockClient(
              (_) async => throw const SocketException('Offline tile test'),
            ),
          );

          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () async {
                      pickedResult = await Navigator.push<PickedLocationResult>(
                        context,
                        MaterialPageRoute(
                          builder: (routeContext) => MediaQuery(
                            data: MediaQuery.of(routeContext).copyWith(
                              viewInsets: const EdgeInsets.only(bottom: 300),
                            ),
                            child: ReportLocationPickerScreen(
                              initialLatitude: -0.9471,
                              initialLongitude: 100.3543,
                              initialGpsSource: ReportGpsSource.exif,
                              tileProvider: offlineTiles,
                              onRequestCurrentGps: () async =>
                                  (location: null, warning: 'offline'),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('Buka Peta Sempit'),
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('Buka Peta Sempit'));
          await tester.pumpAndSettle();

          expect(
            find.textContaining('Peta dasar tidak tersedia saat offline'),
            findsOneWidget,
          );

          final toggleManual = find.text('Input Koordinat Manual');
          await tester.ensureVisible(toggleManual);
          await tester.tap(toggleManual);
          await tester.pumpAndSettle();

          expect(
            find.byKey(const ValueKey('picker-manual-lat')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('picker-manual-lng')),
            findsOneWidget,
          );
          expect(errors, isEmpty);

          final confirmBtn = find.byKey(
            const ValueKey('picker-confirm-location'),
          );
          await tester.ensureVisible(confirmBtn);
          await tester.pumpAndSettle();
          await tester.tap(confirmBtn);
          await tester.pumpAndSettle();

          expect(errors, isEmpty);
          expect(pickedResult, isNotNull);
          expect(pickedResult!.confirmed, isTrue);
          expect(pickedResult!.latitude, closeTo(-0.9471, 0.0001));
          expect(pickedResult!.longitude, closeTo(100.3543, 0.0001));
        } finally {
          FlutterError.onError = previousOnError;
        }
      },
    );

    testWidgets(
      'menutup panel input manual tanpa menekan Terapkan tetap menerapkan koordinat saat Konfirmasi Lokasi',
      (tester) async {
        configureLargeViewport(tester);
        PickedLocationResult? pickedResult;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    pickedResult = await Navigator.push<PickedLocationResult>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ReportLocationPickerScreen(
                          initialLatitude: -0.9471,
                          initialLongitude: 100.3543,
                          initialGpsSource: ReportGpsSource.exif,
                          tileProvider: MemoryTiles(),
                        ),
                      ),
                    );
                  },
                  child: const Text('Buka Peta Manual'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Buka Peta Manual'));
        await tester.pumpAndSettle();

        // 1. Input manual invalid lalu tutup panel -> Konfirmasi Lokasi tidak boleh memakai koordinat lama.
        await tester.tap(find.text('Input Koordinat Manual'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('picker-manual-lat')),
          '999',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Input Koordinat Manual'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('picker-manual-lat')), findsNothing);

        await tester.tap(find.byKey(const ValueKey('picker-confirm-location')));
        await tester.pumpAndSettle();
        expect(pickedResult, isNull);
        expect(find.byKey(const ValueKey('picker-manual-lat')), findsOneWidget);
        expect(
          find.textContaining('Latitude harus berupa angka'),
          findsOneWidget,
        );

        // 2. Perbaiki ke koordinat valid, tutup panel manual tanpa Terapkan, lalu Konfirmasi Lokasi.
        await tester.enterText(
          find.byKey(const ValueKey('picker-manual-lat')),
          '-0.955500',
        );
        await tester.enterText(
          find.byKey(const ValueKey('picker-manual-lng')),
          '100.366600',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Input Koordinat Manual'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('picker-manual-lat')), findsNothing);

        await tester.tap(find.byKey(const ValueKey('picker-confirm-location')));
        await tester.pumpAndSettle();

        expect(pickedResult, isNotNull);
        expect(pickedResult!.confirmed, isTrue);
        expect(pickedResult!.gpsSource, ReportGpsSource.manual);
        expect(pickedResult!.gpsAccuracy, isNull);
        expect(pickedResult!.latitude, closeTo(-0.9555, 0.0001));
        expect(pickedResult!.longitude, closeTo(100.3666, 0.0001));
      },
    );

    testWidgets(
      'kamera mengunci GPS, mendukung konfirmasi & ambil ulang GPS (reset konfirmasi)',
      (tester) async {
        configureLargeViewport(tester);
        var gpsCount = 0;
        final capture = ReportCapture(
          photos: _StrippingPhotos(
            supportDirectory: () async => dir,
            cleanBytes: tinyPng,
          ),
          pick: (_) async => XFile.fromData(tinyPng),
          locate: () async {
            gpsCount++;
            return gpsCount == 1
                ? (latitude: -0.9471, longitude: 100.3543, accuracy: 5.0)
                : (latitude: -0.9479, longitude: 100.3551, accuracy: 3.2);
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OfflineGeotaggingCamera(
                service: form,
                capture: capture,
                tileProvider: MemoryTiles(),
              ),
            ),
          ),
        );

        // Ambil foto dari kamera
        await tester.tap(find.text('Ambil / Pilih Foto'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Ambil dari Kamera'));
        await tester.pumpAndSettle();

        // GPS otomatis terkunci (tidak ada Pilih/Ubah Titik Lokasi untuk kamera)
        expect(
          find.text('GPS kamera'),
          findsNothing,
        ); // tampil dengan prefix Sumber lokasi
        expect(find.textContaining('GPS kamera'), findsOneWidget);
        expect(find.text('Perlu Konfirmasi'), findsOneWidget);
        expect(find.text('Pilih Titik Lokasi'), findsNothing);
        expect(find.text('Ubah Titik Lokasi'), findsNothing);
        expect(find.text('Ambil Ulang GPS'), findsOneWidget);

        // Konfirmasi lokasi -> status menjadi Lokasi Terkonfirmasi
        await tester.tap(find.text('Konfirmasi Lokasi'));
        await tester.pumpAndSettle();
        expect(find.text('Lokasi Terkonfirmasi'), findsOneWidget);

        // Ambil ulang GPS (masih di lokasi) -> koordinat berubah & konfirmasi direset!
        await tester.tap(find.text('Ambil Ulang GPS'));
        await tester.pumpAndSettle();
        expect(find.text('Ambil Ulang GPS Kamera?'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Ambil Ulang GPS'));
        await tester.pumpAndSettle();

        expect(gpsCount, 2);
        expect(find.text('Perlu Konfirmasi'), findsOneWidget);
        expect(find.textContaining('-0.947900'), findsOneWidget);
      },
    );

    testWidgets(
      'galeri EXIF perlu konfirmasi, konfirmasi bertahan saat reopen draft, dan reset saat foto atau koordinat berubah',
      (tester) async {
        configureLargeViewport(tester);
        await tester.runAsync(() async => await db.database);

        final tiff = _buildTiffGps(
          latRef: 'S',
          latDms: [(0, 1), (56, 1), (4956, 100)],
          lonRef: 'E',
          lonDms: [(100, 1), (21, 1), (1548, 100)],
        );
        final pngWithExif = _injectPngExifChunk(tinyPng, tiff);
        final capture = ReportCapture(
          photos: _StrippingPhotos(
            supportDirectory: () async => dir,
            cleanBytes: tinyPng,
          ),
          pick: (_) async => XFile.fromData(pngWithExif),
          locate: () async => throw StateError('Galeri tidak boleh auto-GPS'),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OfflineGeotaggingCamera(
                service: form,
                capture: capture,
                tileProvider: MemoryTiles(),
              ),
            ),
          ),
        );

        // 1. Pilih foto galeri ber-EXIF -> titik awal EXIF belum terkonfirmasi.
        await tester.tap(find.text('Ambil / Pilih Foto'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Pilih dari Galeri'));
        await tester.pumpAndSettle();

        expect(find.textContaining('Metadata EXIF foto'), findsOneWidget);
        expect(find.text('Perlu Konfirmasi'), findsOneWidget);
        expect(find.text('Ubah Titik Lokasi'), findsOneWidget);

        // 2. Konfirmasi lokasi, lalu Simpan Draft langsung dan verifikasi persistensi.
        await tester.tap(find.text('Konfirmasi Lokasi'));
        await tester.pumpAndSettle();
        expect(find.text('Lokasi Terkonfirmasi'), findsOneWidget);

        await tester.runAsync(() async {
          final saveBtn = find.widgetWithText(OutlinedButton, 'Simpan Draft');
          tester.widget<OutlinedButton>(saveBtn).onPressed!();
          // Tunggu SQLite selesai menyimpan.
          for (var i = 0; i < 40; i++) {
            final items = await repo.getReportsByUser();
            if (items.isNotEmpty) break;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        });
        await tester.pumpAndSettle();

        final savedDraft = (await tester.runAsync(repo.getReportsByUser))!
            .single;
        expect(savedDraft.syncStatus, SyncStatus.draft);
        expect(savedDraft.content.photoSource, ReportPhotoSource.gallery);
        expect(savedDraft.content.gpsSource, ReportGpsSource.exif);
        expect(savedDraft.content.gpsAccuracy, isNull);
        expect(savedDraft.content.locationConfirmed, isTrue);

        // 3. Reopen draft pada instance layar baru -> status konfirmasi DIPERTAHANKAN!
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OfflineGeotaggingCamera(
                key: const ValueKey('reopened-draft'),
                service: form,
                capture: capture,
                initialReport: savedDraft,
                tileProvider: MemoryTiles(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Lokasi Terkonfirmasi'), findsOneWidget);

        // 4. Masuk ke Form Detail -> ubah koordinat manual -> konfirmasi WAJIB reset & Kirim ditolak!
        await tester.ensureVisible(
          find.text('Selanjutnya (Isi Detail Laporan)'),
        );
        await tester.tap(find.text('Selanjutnya (Isi Detail Laporan)'));
        await tester.pumpAndSettle();
        expect(find.text('Lokasi Terkonfirmasi'), findsOneWidget);

        await tester.ensureVisible(
          find.text('Input Koordinat Manual (Alternatif)'),
        );
        await tester.tap(find.text('Input Koordinat Manual (Alternatif)'));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey('detail-manual-lat')),
          '-0.951234',
        );
        await tester.pumpAndSettle();
        expect(find.text('Perlu Konfirmasi'), findsOneWidget);
        expect(find.text('Konfirmasi Lokasi'), findsOneWidget);

        // Coba Kirim sebelum konfirmasi ulang -> ditolak dengan pesan jelas.
        final sendBtn = find.widgetWithText(FilledButton, 'Kirim');
        await tester.ensureVisible(sendBtn);
        await tester.tap(sendBtn);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Konfirmasi titik lokasi laporan terlebih dahulu sebelum Kirim.',
          ),
          findsOneWidget,
        );

        // 5. Kembali ke Step 1 & ganti foto pada draft terkonfirmasi -> konfirmasi WAJIB reset!
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('Lokasi Terkonfirmasi'), findsOneWidget);
        await tester.ensureVisible(find.text('Foto Galeri'));
        await tester.tap(find.text('Foto Galeri'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Pilih dari Galeri'));
        await tester.pumpAndSettle();
        expect(find.text('Perlu Konfirmasi'), findsOneWidget);
      },
    );

    testWidgets('offline tanpa lokasi lengkap tetap mengizinkan Simpan Draft', (
      tester,
    ) async {
      configureLargeViewport(tester);
      await tester.runAsync(() async => await db.database);

      final capture = ReportCapture(
        photos: _StrippingPhotos(
          supportDirectory: () async => dir,
          cleanBytes: tinyPng,
        ),
        pick: (_) async => XFile.fromData(tinyPng),
        locate: () async => throw TimeoutException('GPS offline timeout'),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OfflineGeotaggingCamera(
              service: form,
              capture: capture,
              tileProvider: NetworkTileProvider(
                httpClient: MockClient(
                  (_) async => throw const SocketException('Offline'),
                ),
              ),
            ),
          ),
        ),
      );

      // Pilih galeri tanpa EXIF -> tidak ada koordinat -> tetap bisa Simpan Draft.
      await tester.tap(find.text('Ambil / Pilih Foto'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pilih dari Galeri'));
      await tester.pumpAndSettle();

      expect(find.text('Lokasi Belum Lengkap'), findsOneWidget);
      expect(find.text('Pilih Titik Lokasi'), findsOneWidget);

      await tester.runAsync(() async {
        final saveBtn = find.widgetWithText(OutlinedButton, 'Simpan Draft');
        tester.widget<OutlinedButton>(saveBtn).onPressed!();
        for (var i = 0; i < 40; i++) {
          final items = await repo.getReportsByUser();
          if (items.isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      });
      await tester.pumpAndSettle();

      final draft = (await tester.runAsync(repo.getReportsByUser))!.single;
      expect(draft.syncStatus, SyncStatus.draft);
      expect(draft.content.latitude, isNull);
      expect(draft.content.longitude, isNull);
      expect(draft.content.locationConfirmed, isFalse);
      expect(draft.content.photoSource, ReportPhotoSource.gallery);
      expect(draft.content.gpsAccuracy, isNull);
    });

    test('foto galeri tanpa EXIF (termasuk GPSInfoIFDPointer=0) mengembalikan status missing dan pesan tepat', () async {
      // TIFF dengan tag 0x8825 (GPSInfoIFDPointer) = 0 (umum pada kamera Android saat GPS mati).
      final tiffZeroPtr = Uint8List(32);
      final view = ByteData.sublistView(tiffZeroPtr);
      tiffZeroPtr[0] = 0x49;
      tiffZeroPtr[1] = 0x49;
      view.setUint16(2, 42, Endian.little);
      view.setUint32(4, 8, Endian.little);
      view.setUint16(8, 1, Endian.little);
      view.setUint16(10, 0x8825, Endian.little);
      view.setUint16(12, 4, Endian.little);
      view.setUint32(14, 1, Endian.little);
      view.setUint32(18, 0, Endian.little); // pointer = 0
      view.setUint32(22, 0, Endian.little);

      final jpegZeroGpsPtr = _wrapJpegApp1Exif(tiffZeroPtr);
      expect(extractExifGps(jpegZeroGpsPtr).status, ExifGpsStatus.missing);

      final capture = ReportCapture(
        photos: _StrippingPhotos(
          supportDirectory: () async => dir,
          cleanBytes: tinyPng,
        ),
        pick: (_) async => XFile.fromData(jpegZeroGpsPtr),
        locate: () async => throw StateError('Galeri tidak boleh auto-GPS'),
      );
      final photo = (await capture.capture(ImageSource.gallery))!;
      expect(photo.exifStatus, ExifGpsStatus.missing);
      expect(photo.location, isNull);
      expect(photo.source, ReportGpsSource.manual);
      expect(
        photo.warning,
        'Foto galeri tidak memiliki metadata lokasi EXIF. Pilih titik lokasi di peta atau gunakan GPS terkini. Foto dapat disimpan sebagai draft.',
      );
    });

    testWidgets(
      'foto galeri tanpa EXIF menampilkan foto, pesan tepat, mengosongkan koordinat lama, menyediakan Pilih Titik Lokasi & GPS Terkini, bisa simpan draft, dan menolak Kirim',
      (tester) async {
        configureLargeViewport(tester);
        await tester.runAsync(() async => await db.database);

        const expectedMessage =
            'Foto galeri tidak memiliki metadata lokasi EXIF. Pilih titik lokasi di peta atau gunakan GPS terkini. Foto dapat disimpan sebagai draft.';

        final tiff = _buildTiffGps(
          latRef: 'S',
          latDms: [(0, 1), (56, 1), (4956, 100)],
          lonRef: 'E',
          lonDms: [(100, 1), (21, 1), (1548, 100)],
        );
        final pngWithExif = _injectPngExifChunk(tinyPng, tiff);
        var pickIndex = 0;
        final capture = ReportCapture(
          photos: _StrippingPhotos(
            supportDirectory: () async => dir,
            cleanBytes: tinyPng,
          ),
          pick: (_) async {
            pickIndex++;
            // Pilihan pertama ber-EXIF, pilihan kedua tanpa EXIF.
            return XFile.fromData(pickIndex == 1 ? pngWithExif : tinyPng);
          },
          locate: () async => throw StateError('Galeri tidak boleh auto-GPS'),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OfflineGeotaggingCamera(
                service: form,
                capture: capture,
                tileProvider: MemoryTiles(),
              ),
            ),
          ),
        );

        // 1. Pilih foto galeri ber-EXIF dulu lalu konfirmasi lokasi.
        await tester.tap(find.text('Ambil / Pilih Foto'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Pilih dari Galeri'));
        await tester.pumpAndSettle();
        expect(find.textContaining('-0.947100'), findsOneWidget);
        await tester.tap(find.text('Konfirmasi Lokasi'));
        await tester.pumpAndSettle();
        expect(find.text('Lokasi Terkonfirmasi'), findsOneWidget);

        // 2. Ganti dengan foto galeri TANPA EXIF -> tidak mewarisi koordinat lama.
        await tester.tap(find.text('Foto Galeri'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Pilih dari Galeri'));
        await tester.pumpAndSettle();

        // Foto tetap ditampilkan di formulir.
        expect(find.byType(Image), findsOneWidget);
        // Pesan ketiadaan EXIF tampil tepat (di kartu info & snackbar tanpa duplikasi).
        expect(find.text(expectedMessage), findsAtLeastNWidgets(1));
        expect(
          find.textContaining('simpan draft. Foto dapat disimpan'),
          findsNothing,
        );
        // Sumber lokasi Koordinat manual, koordinat foto sebelumnya hilang.
        expect(find.textContaining('Koordinat manual'), findsOneWidget);
        expect(find.textContaining('-0.947100'), findsNothing);
        expect(find.textContaining('100.354300'), findsNothing);
        expect(find.text('Lokasi Belum Lengkap'), findsOneWidget);
        // Tombol Pilih Titik Lokasi dan Gunakan GPS Terkini tersedia.
        expect(find.text('Pilih Titik Lokasi'), findsOneWidget);
        expect(find.text('Gunakan GPS Terkini'), findsOneWidget);

        // 3. Masuk ke form Detail: Kirim tanpa lokasi/konfirmasi ditolak, Simpan Draft berhasil.
        await tester.ensureVisible(
          find.text('Selanjutnya (Isi Detail Laporan)'),
        );
        await tester.tap(find.text('Selanjutnya (Isi Detail Laporan)'));
        await tester.pumpAndSettle();

        expect(find.text(expectedMessage), findsAtLeastNWidgets(1));
        expect(find.text('Pilih Titik Lokasi'), findsOneWidget);
        expect(find.text('Gunakan GPS Terkini'), findsOneWidget);

        final sendBtn = find.widgetWithText(FilledButton, 'Kirim');
        await tester.ensureVisible(sendBtn);
        await tester.runAsync(() async {
          tester.widget<FilledButton>(sendBtn).onPressed!();
        });
        final validationMessage = find.text(
          'Lengkapi koordinat lokasi yang valid sebelum Kirim.',
        );
        // File I/O runs on the real clock. Pump frames until its UI result
        // appears, keeping the deadline only as a bound for a broken form.
        final elapsed = Stopwatch()..start();
        while (validationMessage.evaluate().isEmpty &&
            elapsed.elapsed < const Duration(seconds: 10)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(
          validationMessage,
          findsOneWidget,
        );
        expect(await tester.runAsync(repo.getReportsByUser), isEmpty);

        // Simpan sebagai draft tanpa lokasi tetap diizinkan.
        final saveBtn = find.widgetWithText(OutlinedButton, 'Simpan Draft');
        await tester.ensureVisible(saveBtn);
        await tester.runAsync(() async {
          tester.widget<OutlinedButton>(saveBtn).onPressed!();
          for (var i = 0; i < 40; i++) {
            final items = await repo.getReportsByUser();
            if (items.isNotEmpty) break;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        });
        await tester.pumpAndSettle();

        final saved = (await tester.runAsync(repo.getReportsByUser))!.single;
        expect(saved.syncStatus, SyncStatus.draft);
        expect(saved.content.latitude, isNull);
        expect(saved.content.longitude, isNull);
        expect(saved.content.gpsSource, ReportGpsSource.manual);
        expect(saved.content.gpsAccuracy, isNull);
        expect(saved.content.locationConfirmed, isFalse);
        expect(saved.content.photoLocalPath, isNotNull);
      },
    );
  });
}
