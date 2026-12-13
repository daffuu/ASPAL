import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import '../../../core/contracts/contracts.dart';
import '../../reports/data/report_photos.dart';
import '../domain/models/followup.dart';
import '../domain/models/followup_validation.dart';
import '../domain/repositories/followup_repository.dart';
import 'followup_local_data_source.dart';
import 'timeline_mapper.dart';

class FollowupRepositoryImpl implements FollowupRepository {
  FollowupRepositoryImpl({
    required this._local,
    required this._session,
    required this._quota,
    required this._sync,
    this._photos = const ReportPhotos(),
    DateTime Function()? now,
    String Function()? newUuid,
  }) : _now = now ?? (() => DateTime.now().toUtc()),
       _newUuid = newUuid ?? (() => const Uuid().v4());

  final FollowupLocalDataSource _local;
  final SessionPort _session;
  final StorageQuotaPort _quota;
  final SyncPort _sync;
  final ReportPhotos _photos;
  final DateTime Function() _now;
  final String Function() _newUuid;

  Future<String> _requireUserId() async {
    final current = await _session.currentSession();
    if (current == null || !current.isAuthenticated || current.userId.isEmpty) {
      throw StateError('Tidak ada sesi aktif');
    }
    return current.userId;
  }

  int _estimateBytes(Followup followup) {
    final payloadBytes = utf8
        .encode(jsonEncode(followupToRow(followup)))
        .length;
    return payloadBytes + (followup.content.photoSizeBytes ?? 0);
  }

  @override
  Future<Followup> createDraft(
    String serverReportId, [
    FollowupContent content = const FollowupContent(),
  ]) async {
    final userId = await _requireUserId();
    validateFollowupDraft(serverReportId, content);
    return _createWithQuota(
      userId: userId,
      serverReportId: serverReportId,
      content: content,
      status: SyncStatus.draft,
    );
  }

  @override
  Future<Followup> submitFollowup(
    String serverReportId,
    FollowupContent content, {
    String? followupId,
  }) async {
    final userId = await _requireUserId();
    validateFollowupSubmission(serverReportId, content);

    if (followupId == null) {
      final created = await _createWithQuota(
        userId: userId,
        serverReportId: serverReportId,
        content: content,
        status: SyncStatus.menungguSinyal,
      );
      await _sync.trigger(userId);
      return created;
    }

    final existing = await _local.getById(userId, followupId);
    if (existing == null || !existing.canModifyBy(userId)) {
      throw StateError(
        'Tindak lanjut terkunci atau tidak tersedia untuk akun ini.',
      );
    }
    if (existing.serverReportId != serverReportId) {
      throw StateError('Laporan induk tindak lanjut tidak sesuai.');
    }

    final extraBytes = _growthBytes(existing, content);
    final reservationId = extraBytes > 0
        ? await _quota.reserve(userId, items: 0, bytes: extraBytes)
        : null;
    try {
      final ok = await _local.update(userId, followupId, content, queue: true);
      if (!ok) {
        throw StateError(
          'Tindak lanjut terkunci atau tidak tersedia untuk akun ini.',
        );
      }
      if (reservationId != null) {
        await _quota.commitReservation(reservationId);
      }
    } catch (_) {
      if (reservationId != null) {
        await _quota.releaseReservation(reservationId);
      }
      rethrow;
    }

    if (existing.syncStatus == SyncStatus.gagalTerkirim) {
      await _sync.retry(SyncKind.followup, followupId);
    } else {
      await _sync.trigger(userId);
    }
    return (await _local.getById(userId, followupId))!;
  }

  Future<Followup> _createWithQuota({
    required String userId,
    required String serverReportId,
    required FollowupContent content,
    required SyncStatus status,
  }) async {
    final now = _now().toUtc();
    final followup = Followup(
      followupId: _newUuid(),
      serverReportId: serverReportId,
      userId: userId,
      content: content,
      syncStatus: status,
      createdAt: now,
      updatedAt: now,
    );
    final reservationId = await _quota.reserve(
      userId,
      items: 1,
      bytes: _estimateBytes(followup),
    );
    try {
      await _local.insert(followup);
      await _quota.commitReservation(reservationId);
      return followup;
    } catch (_) {
      await _quota.releaseReservation(reservationId);
      rethrow;
    }
  }

  int _growthBytes(Followup existing, FollowupContent nextContent) {
    final updated = Followup(
      followupId: existing.followupId,
      serverReportId: existing.serverReportId,
      userId: existing.userId,
      content: nextContent,
      syncStatus: existing.syncStatus,
      createdAt: existing.createdAt,
      updatedAt: _now().toUtc(),
    );
    return math.max(0, _estimateBytes(updated) - _estimateBytes(existing));
  }

  @override
  Future<Followup?> getFollowupById(String followupId) async =>
      _local.getById(await _requireUserId(), followupId);

  @override
  Future<List<Followup>> getFollowupsByUser() async =>
      _local.listOwned(await _requireUserId());

  @override
  Future<List<Followup>> getFollowupsByStatus(SyncStatus status) async =>
      _local.listOwned(await _requireUserId(), status: status);

  @override
  Future<bool> updateFollowup(
    String followupId,
    FollowupContent content,
  ) async {
    final userId = await _requireUserId();
    final existing = await _local.getById(userId, followupId);
    if (existing == null || !existing.canModifyBy(userId)) return false;
    validateFollowupDraft(existing.serverReportId, content);

    final extraBytes = _growthBytes(existing, content);
    final reservationId = extraBytes > 0
        ? await _quota.reserve(userId, items: 0, bytes: extraBytes)
        : null;
    try {
      final updated = await _local.update(userId, followupId, content);
      if (reservationId != null) {
        if (updated) {
          await _quota.commitReservation(reservationId);
        } else {
          await _quota.releaseReservation(reservationId);
        }
      }
      return updated;
    } catch (_) {
      if (reservationId != null) {
        await _quota.releaseReservation(reservationId);
      }
      rethrow;
    }
  }

  @override
  Future<bool> deleteFollowup(String followupId) async =>
      _local.delete(await _requireUserId(), followupId);

  @override
  Future<({String path, int sizeBytes})> prepareAndPersistPhoto(
    Uint8List bytes,
  ) async {
    final prepared = await _photos.prepare(bytes);
    final file = await _photos.persist(prepared);
    return (path: file.path, sizeBytes: prepared.length);
  }

  /// Menghapus foto sementara milik aplikasi yang belum tersimpan ke SQLite.
  Future<void> discardUnsavedPhoto(String path) => _photos.discard(path);

  @override
  Future<QuotaUsage> getUnsentUsage(String userId) async {
    final unsent = await _local.listUnsent(userId);
    final seenPhotoPaths = <String>{};
    var totalBytes = 0;

    for (final item in unsent) {
      totalBytes += utf8.encode(jsonEncode(followupToRow(item))).length;
      final photoPath = item.content.photoLocalPath;
      if (photoPath == null || photoPath.trim().isEmpty) continue;
      if (!seenPhotoPaths.add(photoPath)) continue;
      final file = File(photoPath);
      totalBytes += await file.exists()
          ? await file.length()
          : (item.content.photoSizeBytes ?? 0);
    }

    return QuotaUsage(itemCount: unsent.length, byteCount: totalBytes);
  }
}
