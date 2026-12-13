import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../../core/contracts/ports.dart';
import '../../data/datasources/auth_remote_data_source.dart';
import '../../data/repositories/auth_repository_impl.dart';
import '../../domain/models/auth_session.dart';
import '../../domain/models/logout_result.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/account_local_data_gateway.dart';
import '../../domain/repositories/auth_repository.dart';

enum AuthStatus {
  initial,
  authenticating,
  authenticated,
  offlineAuthenticated,
  sessionExpired,
  unauthenticated,
}

/// Controller pengelola status autentikasi dan siklus sesi pengguna.
///
/// Berbasis `ChangeNotifier` agar mudah diobservasi oleh antarmuka Flutter
/// atau framework state management lain tanpa ketergantungan paket luar.
class AuthController extends ChangeNotifier {
  AuthController({
    required this.authRepository,
    this.accountLocalDataGateway,
    this.accountDataPort,
    this.syncPort,
    this.onBeforeRemoteLogout,
  }) {
    final repo = authRepository;
    if (repo is AuthRepositoryImpl) {
      _sessionExpiredSub = repo.sessionExpiredEvents.listen((expiredUserId) {
        unawaited(handleSessionExpired(expiredUserId));
      });
    }
  }

  final AuthRepository authRepository;
  final AccountLocalDataGateway? accountLocalDataGateway;
  final AccountDataPort? accountDataPort;
  final SyncPort? syncPort;
  final Future<void> Function(String userId, String? accessToken)?
  onBeforeRemoteLogout;

  StreamSubscription<String>? _sessionExpiredSub;

  AuthStatus _status = AuthStatus.initial;
  User? _currentUser;
  AuthSession? _currentSession;
  String? _expiredUserId;
  String? _errorMessage;
  bool _isLoggingOut = false;

  AuthStatus get status => _status;
  User? get currentUser => _currentUser;
  AuthSession? get currentSession => _currentSession;
  String? get expiredUserId => _expiredUserId;
  String? get errorMessage => _errorMessage;

  bool get isAuthenticated =>
      _status == AuthStatus.authenticated ||
      _status == AuthStatus.offlineAuthenticated;

  bool get isOffline => _status == AuthStatus.offlineAuthenticated;
  bool get isLoading => _status == AuthStatus.authenticating;
  bool get requiresReauth => _status == AuthStatus.sessionExpired;

  /// Menangani transisi sesi berakhir (FR-02, M1-B):
  /// menjeda sinkronisasi via [SyncPort.pauseAndDrain] TANPA menghapus draft/antrean lokal,
  /// lalu meminta pengguna masuk kembali.
  Future<void> handleSessionExpired(String userId) async {
    if (_isLoggingOut) return;

    _expiredUserId = userId;
    _currentSession = null;
    _currentUser = null;
    _status = AuthStatus.sessionExpired;
    _errorMessage = 'Sesi Anda telah berakhir. Masuk kembali untuk melanjutkan pengiriman data lokal.';
    notifyListeners();

    if (userId.isNotEmpty) {
      await syncPort?.pauseAndDrain(userId);
    }
  }

  /// Inisialisasi awal saat aplikasi dibuka: memeriksa dan memulihkan sesi lokal.
  Future<void> initialize() async {
    _status = AuthStatus.authenticating;
    _errorMessage = null;
    notifyListeners();

    try {
      final session = await authRepository.restoreSession();
      if (session != null) {
        _currentSession = session;
        _expiredUserId = null;
        final cached = await authRepository.getCachedProfile();
        _currentUser = cached?.userId == session.userId
            ? cached
            : session.toUser();

        // Tentukan apakah sesi berjalan dalam mode online penuh atau offline
        if (session.isAccessTokenExpired()) {
          _status = AuthStatus.offlineAuthenticated;
        } else {
          _status = AuthStatus.authenticated;
        }
      } else {
        final repo = authRepository;
        if (repo is AuthRepositoryImpl && repo.lastExpiredUserId != null) {
          await handleSessionExpired(repo.lastExpiredUserId!);
          return;
        }
        _currentSession = null;
        _currentUser = null;
        _status = AuthStatus.unauthenticated;
      }
    } catch (e) {
      _status = AuthStatus.unauthenticated;
      _errorMessage = e.toString();
    } finally {
      notifyListeners();
    }
  }

  /// Melakukan login menggunakan email dan password.
  ///
  /// Jika sebelumnya dalam status [AuthStatus.sessionExpired] (M1-B):
  /// - Login ulang dengan akun yang sama melanjutkan antrean (`resume` + `trigger`).
  /// - Login dengan akun berbeda tetap mengisolasi antrean akun sebelumnya dan
  ///   hanya memicu sinkronisasi untuk akun baru.
  Future<bool> login(String email, String password) async {
    final previousExpiredUserId = _expiredUserId;
    final wasSessionExpired = _status == AuthStatus.sessionExpired;
    _status = AuthStatus.authenticating;
    _errorMessage = null;
    notifyListeners();

    try {
      final session = await authRepository.login(
        email: email,
        password: password,
      );
      _currentSession = session;
      _currentUser = session.toUser();
      _expiredUserId = null;
      _status = AuthStatus.authenticated;
      notifyListeners();

      if (previousExpiredUserId != null && previousExpiredUserId.isNotEmpty) {
        if (session.userId == previousExpiredUserId) {
          await syncPort?.resume(session.userId);
          await syncPort?.trigger(session.userId);
        } else {
          // Akun berbeda: akun lama tetap terjeda & terisolasi per user_id.
          await syncPort?.trigger(session.userId);
        }
      }

      return true;
    } on AuthException catch (e) {
      _status = wasSessionExpired
          ? AuthStatus.sessionExpired
          : AuthStatus.unauthenticated;
      _errorMessage = e.message;
      notifyListeners();
      return false;
    } catch (e) {
      _status = wasSessionExpired
          ? AuthStatus.sessionExpired
          : AuthStatus.unauthenticated;
      _errorMessage = 'Terjadi kesalahan saat masuk: $e';
      notifyListeners();
      return false;
    }
  }

  /// Melakukan registrasi akun baru.
  Future<bool> register({
    required String name,
    required String email,
    required String password,
  }) async {
    _status = AuthStatus.authenticating;
    _errorMessage = null;
    notifyListeners();

    try {
      final session = await authRepository.register(
        name: name,
        email: email,
        password: password,
      );
      _currentSession = session;
      _currentUser = session.toUser();
      _expiredUserId = null;
      _status = AuthStatus.authenticated;
      notifyListeners();
      return true;
    } on AuthException catch (e) {
      _status = AuthStatus.unauthenticated;
      _errorMessage = e.message;
      notifyListeners();
      return false;
    } catch (e) {
      _status = AuthStatus.unauthenticated;
      _errorMessage = 'Terjadi kesalahan saat pendaftaran: $e';
      notifyListeners();
      return false;
    }
  }

  /// Mengambil profil terbaru dari backend / cache.
  Future<void> refreshProfile() async {
    final session = _currentSession;
    try {
      final user = await authRepository.getProfile();
      if (session == null ||
          !identical(session, _currentSession) ||
          session.userId != user.userId ||
          !isAuthenticated) {
        return;
      }
      _currentUser = user;
      notifyListeners();
    } on InvalidTokenException {
      // Transisi sessionExpired sudah ditangani melalui stream/handler
      final userId = session?.userId;
      if (userId != null && isAuthenticated && !_isLoggingOut) {
        await handleSessionExpired(userId);
      }
    } catch (_) {
      // Jika refresh profil gagal karena jaringan, pertahankan data cache
    }
  }

  /// Memperbarui nama tampilan profil.
  Future<bool> updateProfile(String displayName) async {
    _errorMessage = null;
    try {
      final updatedUser = await authRepository.updateProfile(
        displayName: displayName,
      );
      _currentUser = updatedUser;
      if (_currentSession != null) {
        _currentSession = _currentSession!.copyWith(
          displayName: updatedUser.displayName,
        );
      }
      notifyListeners();
      return true;
    } on AuthException catch (e) {
      _errorMessage = e.message;
      notifyListeners();
      return false;
    } catch (e) {
      _errorMessage = 'Gagal memperbarui profil: $e';
      notifyListeners();
      return false;
    }
  }

  /// Mengubah password akun.
  Future<bool> updatePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    _errorMessage = null;
    try {
      await authRepository.updatePassword(
        currentPassword: currentPassword,
        newPassword: newPassword,
      );
      return true;
    } on AuthException catch (e) {
      _errorMessage = e.message;
      notifyListeners();
      return false;
    } catch (e) {
      _errorMessage = 'Gagal mengubah kata sandi: $e';
      notifyListeners();
      return false;
    }
  }

  /// Memeriksa jumlah laporan dan tindak lanjut milik pengguna aktif yang belum terkirim.
  ///
  /// Menghitung status: DRAFT, MENUNGGU_SINYAL, MENGIRIM, dan GAGAL_TERKIRIM.
  /// Status TERKIRIM tidak dihitung.
  Future<int> getUnsentItemCount() async {
    final userId = _currentUser?.userId ?? _currentSession?.userId;
    if (userId == null || userId.isEmpty) {
      return 0;
    }
    if (accountDataPort != null) {
      return accountDataPort!.countUnsent(userId);
    }
    if (accountLocalDataGateway != null) {
      return accountLocalDataGateway!.getUnsentItemCount(userId);
    }
    return 0;
  }

  /// Melakukan logout gabungan dan pembersihan sesi serta data lokal akun (FR-03, M1-C).
  ///
  /// Urutan aman saat pengguna mengonfirmasi logout (atau antrean kosong):
  /// 1. Aktifkan guard logout agar refresh/callback in-flight tidak menghidupkan sesi lama.
  /// 2. Hentikan worker & sinkronisasi aktif via `syncPort.pauseAndDrain(userId)`.
  /// 3. Bersihkan data lokal (draft, antrean, foto, cache) milik `userId` target saja
  ///    melalui `AccountDataPort` / `AccountLocalDataGateway` (`Device_ID` tetap utuh).
  /// 4. Cabut sesi di server (jika online) dan hapus token + cache profil lokal.
  Future<LogoutResult> logout() async {
    final previousStatus = _status;
    _isLoggingOut = true;
    _status = AuthStatus.authenticating;
    notifyListeners();

    final repo = authRepository;
    if (repo is AuthRepositoryImpl) {
      repo.beginSignOutGuard();
    }

    final userId = _currentUser?.userId ?? _currentSession?.userId;
    final accessToken = _currentSession?.accessToken;

    final LogoutResult result;
    try {
      if (userId != null && userId.isNotEmpty) {
        // Wajib hentikan worker/sync SEBELUM menghapus data lokal akun
        await syncPort?.pauseAndDrain(userId);

        try {
          await onBeforeRemoteLogout?.call(userId, accessToken);
        } catch (_) {
          // Deaktivasi perangkat bersifat best-effort agar logout offline tetap berhasil.
        }

        if (accountDataPort != null) {
          await accountDataPort!.clearAccount(userId);
        } else {
          await accountLocalDataGateway?.clearUserData(userId);
        }
      }
      result = await authRepository.logout();
    } catch (_) {
      if (repo is AuthRepositoryImpl) {
        repo.abortSignOutGuard();
      }
      _isLoggingOut = false;
      _status = previousStatus;
      notifyListeners();
      rethrow;
    }

    _currentSession = null;
    _currentUser = null;
    _expiredUserId = null;
    _status = AuthStatus.unauthenticated;
    _errorMessage = null;
    _isLoggingOut = false;
    notifyListeners();

    return result;
  }

  /// Membersihkan pesan error.
  void clearError() {
    _errorMessage = null;
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_sessionExpiredSub?.cancel());
    super.dispose();
  }
}
