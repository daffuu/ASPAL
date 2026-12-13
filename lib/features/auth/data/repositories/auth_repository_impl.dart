import 'dart:async';
import 'dart:math' as math;

import '../../../../core/contracts/dtos.dart';
import '../../domain/models/auth_session.dart';
import '../../domain/models/logout_result.dart';
import '../../domain/models/user.dart';
import '../../domain/repositories/auth_repository.dart';
import '../datasources/api_auth_remote_data_source.dart';
import '../datasources/auth_local_data_source.dart';
import '../datasources/auth_remote_data_source.dart';

class AuthRepositoryImpl implements AuthRepository {
  AuthRepositoryImpl({
    required AuthLocalDataSource localDataSource,
    required AuthRemoteDataSource remoteDataSource,
    this.offlineSessionDuration = const Duration(days: 30),
    DateTime Function()? nowFn,
  }) : _local = localDataSource,
       _remote = remoteDataSource,
       _nowFn = nowFn ?? DateTime.now;

  final AuthLocalDataSource _local;
  final AuthRemoteDataSource _remote;
  final Duration offlineSessionDuration;
  final DateTime Function() _nowFn;

  final Map<String, Future<AuthSession>> _refreshes = {};
  final StreamController<SessionSnapshot?> _sessionChangesController =
      StreamController<SessionSnapshot?>.broadcast();
  final StreamController<AuthSession?> _authSessionChangesController =
      StreamController<AuthSession?>.broadcast();
  final StreamController<String> _sessionExpiredController =
      StreamController<String>.broadcast();

  int _generationCounter = 0;
  int _logoutEpoch = 0;
  bool _isSigningOut = false;
  String? _lastExpiredUserId;

  Stream<SessionSnapshot?> get sessionChanges =>
      _sessionChangesController.stream;

  Stream<AuthSession?> get authSessionChanges =>
      _authSessionChangesController.stream;

  Stream<String> get sessionExpiredEvents => _sessionExpiredController.stream;

  String? get lastExpiredUserId => _lastExpiredUserId;

  DateTime now() => _nowFn();

  Future<AuthSession?> getLocalSession() => _local.getSession();

  int _nextGeneration([int? existingGeneration]) {
    final base = math.max(_generationCounter, existingGeneration ?? 0);
    _generationCounter = base + 1;
    return _generationCounter;
  }

  void _emitSession(AuthSession? session) {
    if (!_authSessionChangesController.isClosed) {
      _authSessionChangesController.add(session);
    }
    if (!_sessionChangesController.isClosed) {
      _sessionChangesController.add(
        session?.toSessionSnapshot(logoutEpoch: _logoutEpoch),
      );
    }
  }

  void _emitSessionExpired(String userId) {
    _lastExpiredUserId = userId;
    if (!_sessionExpiredController.isClosed) {
      _sessionExpiredController.add(userId);
    }
    _emitSession(null);
  }

  void beginSignOutGuard() {
    _logoutEpoch++;
    _isSigningOut = true;
    _refreshes.clear();
  }

  void abortSignOutGuard() {
    _isSigningOut = false;
  }

  Future<SessionSnapshot?> currentSessionSnapshot() async {
    final session = await _local.getSession();
    if (session == null) return null;
    if (session.isOfflineSessionExpired(now: _nowFn())) {
      await _expireOfflineSession(session);
      return null;
    }
    return session.toSessionSnapshot(logoutEpoch: _logoutEpoch);
  }

  Future<void> _expireOfflineSession(AuthSession session) async {
    await _local.clearSession();
    _emitSessionExpired(session.userId);
  }

  @override
  Future<AuthSession> register({
    required String name,
    required String email,
    required String password,
  }) async {
    final response = await _remote.register(
      name: name,
      email: email,
      password: password,
    );

    final now = _nowFn();
    _isSigningOut = false;
    _lastExpiredUserId = null;

    final offlineExpiresAt = response.offlineSessionExpiresAt.isAfter(now)
        ? response.offlineSessionExpiresAt
        : now.add(offlineSessionDuration);

    final session = AuthSession(
      userId: response.user.userId,
      displayName: response.user.displayName,
      email: response.user.email,
      accessToken: response.accessToken,
      refreshToken: response.refreshToken,
      tokenExpiresAt: response.tokenExpiresAt,
      loggedInAt: now,
      offlineSessionExpiresAt: offlineExpiresAt,
      sessionGeneration: _nextGeneration(),
    );

    await _local.saveSession(session);
    await _local.saveProfileCache(response.user);
    _emitSession(session);

    return session;
  }

  @override
  Future<AuthSession> login({
    required String email,
    required String password,
  }) async {
    final response = await _remote.login(email: email, password: password);

    final now = _nowFn();
    _isSigningOut = false;
    _lastExpiredUserId = null;

    final offlineExpiresAt = response.offlineSessionExpiresAt.isAfter(now)
        ? response.offlineSessionExpiresAt
        : now.add(offlineSessionDuration);

    final session = AuthSession(
      userId: response.user.userId,
      displayName: response.user.displayName,
      email: response.user.email,
      accessToken: response.accessToken,
      refreshToken: response.refreshToken,
      tokenExpiresAt: response.tokenExpiresAt,
      loggedInAt: now,
      offlineSessionExpiresAt: offlineExpiresAt,
      sessionGeneration: _nextGeneration(),
    );

    await _local.saveSession(session);
    await _local.saveProfileCache(response.user);
    _emitSession(session);

    return session;
  }

  @override
  Future<LogoutResult> logout() async {
    beginSignOutGuard();
    try {
      final session = await _local.getSession();
      var isServerNotified = false;
      String? serverError;

      if (session != null) {
        try {
          await _remote.logout(accessToken: session.accessToken);
          isServerNotified = true;
        } catch (e) {
          serverError = e.toString();
        }
      }

      await _local.clearSession();
      _lastExpiredUserId = null;
      _nextGeneration(session?.sessionGeneration);
      _emitSession(null);

      return LogoutResult(
        isLocalCleared: true,
        isServerNotified: isServerNotified,
        serverError: serverError,
      );
    } finally {
      _isSigningOut = false;
    }
  }

  @override
  Future<AuthSession?> restoreSession() async {
    final session = await _local.getSession();
    if (session == null) {
      return null;
    }

    final now = _nowFn();
    _generationCounter = math.max(
      _generationCounter,
      session.sessionGeneration,
    );

    if (session.isOfflineSessionExpired(now: now)) {
      await _expireOfflineSession(session);
      return null;
    }

    final needsRefresh = session.isAccessTokenExpired(
      now: now.add(const Duration(minutes: 1)),
    );
    if (needsRefresh) {
      try {
        final updatedSession = await _refresh(session);
        return updatedSession;
      } on NetworkException {
        _emitSession(session);
        return session;
      } on ServerException {
        _emitSession(session);
        return session;
      } on InvalidTokenException {
        return null;
      } catch (_) {
        _emitSession(session);
        return session;
      }
    }

    _emitSession(session);
    return session;
  }

  @override
  Future<AuthSession> refreshSession() async {
    if (_isSigningOut) {
      throw const InvalidTokenException('Sesi sedang keluar');
    }

    final session = await _local.getSession();
    if (session == null) {
      throw const InvalidTokenException('Tidak ada sesi yang tersimpan');
    }

    if (session.isOfflineSessionExpired(now: _nowFn())) {
      await _expireOfflineSession(session);
      throw const InvalidTokenException(
        'Masa berlaku sesi offline 30 hari telah berakhir',
      );
    }

    return _refresh(session);
  }

  Future<RefreshOutcome> refreshSessionOutcome() async {
    try {
      await refreshSession();
      return RefreshOutcome.valid;
    } on InvalidTokenException {
      return RefreshOutcome.expired;
    } on NetworkException {
      return RefreshOutcome.transientError;
    } on ServerException {
      return RefreshOutcome.transientError;
    } catch (_) {
      return RefreshOutcome.transientError;
    }
  }

  Future<T> runWithSingleRetryOnUnauthorized<T>(
    Future<T> Function(String accessToken) action,
  ) async {
    final token = await getAccessToken();
    if (token == null) {
      throw const InvalidTokenException('Tidak ada sesi aktif');
    }

    try {
      return await action(token);
    } on InvalidTokenException {
      final outcome = await refreshSessionOutcome();
      if (outcome == RefreshOutcome.valid) {
        final refreshedSession = await _local.getSession();
        if (refreshedSession == null || _isSigningOut) {
          throw const InvalidTokenException('Sesi tidak lagi tersedia');
        }
        return action(refreshedSession.accessToken);
      }
      if (outcome == RefreshOutcome.transientError) {
        throw const NetworkException(
          'Gagal memperbarui sesi karena gangguan jaringan sementara',
        );
      }
      rethrow;
    }
  }

  Future<AuthSession> _refresh(AuthSession session) {
    final startEpoch = _logoutEpoch;
    return _refreshes.putIfAbsent(session.refreshToken, () {
      return _rotateTokens(session, startEpoch).whenComplete(() {
        _refreshes.remove(session.refreshToken);
      });
    });
  }

  Future<AuthSession> _rotateTokens(AuthSession session, int startEpoch) async {
    try {
      final response = await _remote.refreshToken(
        refreshToken: session.refreshToken,
      );

      if (_isSigningOut || _logoutEpoch != startEpoch) {
        throw const InvalidTokenException('Sesi telah dicabut oleh logout');
      }

      final currentStored = await _local.getSession();
      if (currentStored == null ||
          currentStored.refreshToken != session.refreshToken ||
          currentStored.userId != session.userId) {
        throw const InvalidTokenException('Sesi telah berubah');
      }

      final nextGen = _nextGeneration(currentStored.sessionGeneration);
      final effectiveOfflineExpiresAt =
          response.offlineSessionExpiresAt.isBefore(
            currentStored.offlineSessionExpiresAt,
          )
          ? response.offlineSessionExpiresAt
          : currentStored.offlineSessionExpiresAt;
      final updatedSession = currentStored.copyWith(
        accessToken: response.accessToken,
        refreshToken: response.refreshToken,
        tokenExpiresAt: response.tokenExpiresAt,
        offlineSessionExpiresAt: effectiveOfflineExpiresAt,
        sessionGeneration: nextGen,
      );

      await _local.updateTokens(
        accessToken: updatedSession.accessToken,
        refreshToken: updatedSession.refreshToken,
        tokenExpiresAt: updatedSession.tokenExpiresAt,
        offlineSessionExpiresAt: updatedSession.offlineSessionExpiresAt,
        sessionGeneration: nextGen,
      );
      _lastExpiredUserId = null;
      _emitSession(updatedSession);

      return updatedSession;
    } on InvalidTokenException {
      if (!_isSigningOut && _logoutEpoch == startEpoch) {
        final currentStored = await _local.getSession();
        if (currentStored != null &&
            currentStored.refreshToken == session.refreshToken) {
          await _local.clearSession();
          _emitSessionExpired(session.userId);
        }
      }
      rethrow;
    }
  }

  @override
  Future<User> getProfile() async {
    final session = await _local.getSession();
    if (session == null) {
      throw const InvalidTokenException('Tidak ada sesi aktif');
    }

    try {
      final user = _remote is ApiAuthRemoteDataSource
          ? await _remote.getProfile(accessToken: session.accessToken)
          : await runWithSingleRetryOnUnauthorized(
              (accessToken) => _remote.getProfile(accessToken: accessToken),
            );
      final latestSession = await _local.getSession();
      if (latestSession != null && latestSession.userId == user.userId) {
        await _local.saveProfileCache(user);
        if (user.displayName != latestSession.displayName) {
          await _local.updateDisplayName(user.displayName);
        }
      }
      return user;
    } on NetworkException {
      final cached = await _local.getCachedProfile();
      if (cached != null && cached.userId == session.userId) return cached;
      return session.toUser();
    }
  }

  @override
  Future<User> updateProfile({required String displayName}) async {
    final session = await _local.getSession();
    if (session == null) {
      throw const InvalidTokenException('Tidak ada sesi aktif');
    }

    final updated = _remote is ApiAuthRemoteDataSource
        ? await _remote.updateProfile(
            accessToken: session.accessToken,
            displayName: displayName,
          )
        : await runWithSingleRetryOnUnauthorized(
            (accessToken) => _remote.updateProfile(
              accessToken: accessToken,
              displayName: displayName,
            ),
          );

    await _local.updateDisplayName(updated.displayName);
    return updated;
  }

  @override
  Future<void> updatePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    final session = await _local.getSession();
    if (session == null) {
      throw const InvalidTokenException('Tidak ada sesi aktif');
    }

    if (_remote is ApiAuthRemoteDataSource) {
      await _remote.updatePassword(
        accessToken: session.accessToken,
        currentPassword: currentPassword,
        newPassword: newPassword,
      );
    } else {
      await runWithSingleRetryOnUnauthorized(
        (accessToken) => _remote.updatePassword(
          accessToken: accessToken,
          currentPassword: currentPassword,
          newPassword: newPassword,
        ),
      );
    }
  }

  @override
  Future<User?> getCachedProfile() async {
    return _local.getCachedProfile();
  }

  @override
  Future<String?> getAccessToken() async {
    if (_isSigningOut) return null;

    final session = await _local.getSession();
    if (session == null) return null;

    final now = _nowFn();
    if (session.isOfflineSessionExpired(now: now)) {
      await _expireOfflineSession(session);
      return null;
    }

    final needsRefresh = session.isAccessTokenExpired(
      now: now.add(const Duration(minutes: 1)),
    );
    if (needsRefresh) {
      try {
        final refreshed = await _refresh(session);
        return refreshed.accessToken;
      } on InvalidTokenException {
        return null;
      } on NetworkException {
        return session.isAccessTokenExpired(now: now)
            ? null
            : session.accessToken;
      } on ServerException {
        return session.isAccessTokenExpired(now: now)
            ? null
            : session.accessToken;
      }
    }

    return session.accessToken;
  }

  @override
  Future<String?> refreshToken() async {
    try {
      final session = await refreshSession();
      return session.accessToken;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> getRefreshToken() async {
    final session = await _local.getSession();
    return session?.isOfflineSessionValid(now: _nowFn()) == true
        ? session!.refreshToken
        : null;
  }

  @override
  Future<String?> getUserId() async {
    final session = await _local.getSession();
    return session?.isOfflineSessionValid(now: _nowFn()) == true
        ? session!.userId
        : null;
  }

  @override
  Future<bool> isSessionValid() async {
    final session = await _local.getSession();
    if (session == null) return false;
    return session.isOfflineSessionValid(now: _nowFn());
  }

  Future<void> dispose() async {
    await _authSessionChangesController.close();
    await _sessionChangesController.close();
    await _sessionExpiredController.close();
  }
}
