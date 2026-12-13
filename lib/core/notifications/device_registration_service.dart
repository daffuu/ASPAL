import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../contracts/contracts.dart';

/// Mengelola registrasi dan deaktivasi perangkat (`user_devices`) ke backend ASPAL.
///
/// Menjaga kegagalan jaringan atau Firebase tidak pernah menghambat login,
/// pembuatan laporan, sinkronisasi, maupun logout offline.
class DeviceRegistrationService {
  DeviceRegistrationService({
    required this._apiClient,
    required this._sessionPort,
    required this._connectivityPort,
    required this._deviceIdProvider,
    required this._installationIdListenable,
    required this._openDatabase,
    this.onRequestFid,
    this.platform = 'android',
    DateTime Function()? now,
  }) : _now = now ?? (() => DateTime.now().toUtc());

  final ApiClient _apiClient;
  final SessionPort _sessionPort;
  final ConnectivityPort _connectivityPort;
  final Future<String?> Function() _deviceIdProvider;
  final ValueListenable<String?> _installationIdListenable;
  final Future<Database> Function() _openDatabase;
  Future<void> Function()? onRequestFid;
  final String platform;
  final DateTime Function() _now;

  StreamSubscription<SessionSnapshot?>? _sessionSub;
  StreamSubscription<bool>? _reachabilitySub;
  VoidCallback? _fidListener;
  Future<bool>? _inFlight;
  bool _resyncRequested = false;
  bool _resyncForce = false;
  bool _resyncRequestFid = false;
  bool _requestingFid = false;
  bool _started = false;
  String? _lastSyncedUserId;
  String? _lastSyncedFid;

  void start() {
    if (_started) return;
    _started = true;

    _fidListener = () {
      unawaited(syncCurrentDevice());
    };
    _installationIdListenable.addListener(_fidListener!);

    _sessionSub = _sessionPort.sessionChanges.listen((session) {
      if (session != null && session.isAuthenticated) {
        final switchedOrNew = _lastSyncedUserId != session.userId;
        unawaited(syncCurrentDevice(force: switchedOrNew));
      } else {
        _lastSyncedUserId = null;
        _lastSyncedFid = null;
      }
    });

    _reachabilitySub = _connectivityPort.reachabilityChanges.listen((
      reachable,
    ) {
      if (reachable) {
        unawaited(_retryIfNeeded());
      }
    });

    unawaited(syncCurrentDevice());
  }

  Future<void> _retryIfNeeded() async {
    try {
      final state = await _readState();
      final pending = (state?['pending_sync'] as int?) == 1;
      final fidMissing =
          (_installationIdListenable.value?.trim() ?? '').isEmpty;
      if (pending ||
          fidMissing ||
          _lastSyncedUserId == null ||
          _lastSyncedFid == null) {
        await syncCurrentDevice();
      }
    } catch (_) {
      // Abaikan error membaca state lokal.
    }
  }

  Future<bool> syncCurrentDevice({
    bool force = false,
    bool requestFidIfMissing = true,
  }) {
    final active = _inFlight;
    if (active != null) {
      _resyncRequested = true;
      if (force) _resyncForce = true;
      if (requestFidIfMissing && !_requestingFid) {
        _resyncRequestFid = true;
      }
      return active;
    }

    late final Future<bool> future;
    future =
        _syncInternal(
          force: force,
          requestFidIfMissing: requestFidIfMissing,
        ).whenComplete(() {
          if (identical(_inFlight, future)) {
            _inFlight = null;
          }
          if (_resyncRequested && _started) {
            final nextForce = _resyncForce;
            final nextRequestFid = _resyncRequestFid;
            _resyncRequested = false;
            _resyncForce = false;
            _resyncRequestFid = false;
            unawaited(
              syncCurrentDevice(
                force: nextForce,
                requestFidIfMissing: nextRequestFid,
              ),
            );
          }
        });
    _inFlight = future;
    return future;
  }

  Future<bool> _syncInternal({
    required bool force,
    required bool requestFidIfMissing,
  }) async {
    try {
      final session = await _sessionPort.currentSession();
      if (session == null || !session.isAuthenticated) {
        return false;
      }

      var fid = _installationIdListenable.value?.trim();
      if ((fid == null || fid.isEmpty) &&
          requestFidIfMissing &&
          !_requestingFid &&
          onRequestFid != null) {
        _requestingFid = true;
        try {
          await onRequestFid!();
        } catch (_) {
          // Kegagalan meminta FID saat offline/sementara akan dicoba lagi saat reconnect.
        } finally {
          _requestingFid = false;
        }
        fid = _installationIdListenable.value?.trim();
      }
      if (fid == null || fid.isEmpty) {
        await _savePendingState(pendingSync: true);
        return false;
      }

      final deviceId = (await _deviceIdProvider())?.trim();
      if (deviceId == null || deviceId.isEmpty) {
        return false;
      }

      final persisted = await _readState();
      final persistedUser = persisted?['last_registered_user_id'] as String?;
      final persistedFid = persisted?['last_registered_fid'] as String?;
      final pendingSync = (persisted?['pending_sync'] as int?) == 1;

      if (!force &&
          !pendingSync &&
          _lastSyncedUserId == session.userId &&
          _lastSyncedFid == fid &&
          persistedUser == session.userId &&
          persistedFid == fid) {
        return true;
      }

      await _apiClient.request(
        'PUT',
        '/me/devices',
        body: {
          'device_id': deviceId,
          'firebase_installation_id': fid,
          'platform': platform,
        },
        auth: true,
      );

      _lastSyncedUserId = session.userId;
      _lastSyncedFid = fid;
      await _saveSyncedState(
        userId: session.userId,
        fid: fid,
        syncedAt: _now(),
      );
      return true;
    } catch (_) {
      await _savePendingState(pendingSync: true);
      return false;
    }
  }

  /// Menonaktifkan registrasi perangkat saat logout (best-effort; tidak gagal saat offline).
  Future<void> deactivateOnLogout({String? accessToken}) async {
    _lastSyncedUserId = null;
    _lastSyncedFid = null;
    try {
      final deviceId = (await _deviceIdProvider())?.trim();
      if (deviceId != null && deviceId.isNotEmpty) {
        final token = accessToken?.trim();
        await _apiClient
            .request(
              'DELETE',
              '/me/devices/$deviceId',
              headers: (token != null && token.isNotEmpty)
                  ? {'Authorization': 'Bearer $token'}
                  : null,
              auth: token == null || token.isEmpty,
            )
            .timeout(const Duration(seconds: 4));
      }
    } catch (_) {
      // Logout offline tetap harus berhasil membersihkan sesi lokal.
    } finally {
      await _clearState();
    }
  }

  Future<Map<String, Object?>?> _readState() async {
    final db = await _openDatabase();
    final rows = await db.query(
      'device_registration_state',
      where: 'id = 1',
      limit: 1,
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<void> _saveSyncedState({
    required String userId,
    required String fid,
    required DateTime syncedAt,
  }) async {
    try {
      final db = await _openDatabase();
      await db.insert('device_registration_state', {
        'id': 1,
        'last_registered_user_id': userId,
        'last_registered_fid': fid,
        'last_registered_at': syncedAt.toUtc().toIso8601String(),
        'pending_sync': 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } catch (_) {}
  }

  Future<void> _savePendingState({required bool pendingSync}) async {
    try {
      final db = await _openDatabase();
      final existing = await _readState();
      await db.insert('device_registration_state', {
        'id': 1,
        'last_registered_user_id': existing?['last_registered_user_id'],
        'last_registered_fid': existing?['last_registered_fid'],
        'last_registered_at': existing?['last_registered_at'],
        'pending_sync': pendingSync ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } catch (_) {}
  }

  Future<void> _clearState() async {
    try {
      final db = await _openDatabase();
      await db.delete('device_registration_state', where: 'id = 1');
    } catch (_) {}
  }

  Future<void> dispose() async {
    _started = false;
    if (_fidListener != null) {
      _installationIdListenable.removeListener(_fidListener!);
      _fidListener = null;
    }
    await _sessionSub?.cancel();
    await _reachabilitySub?.cancel();
  }
}
