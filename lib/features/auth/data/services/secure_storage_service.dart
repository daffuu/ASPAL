import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../domain/models/auth_session.dart';

class SecureStorageService {
  SecureStorageService({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const String keyUserId = 'user_id';
  static const String keyDisplayName = 'display_name';
  static const String keyEmail = 'email';
  static const String keyAccessToken = 'access_token';
  static const String keyRefreshToken = 'refresh_token';
  static const String keyTokenExpiresAt = 'token_expires_at';
  static const String keyLoggedInAt = 'logged_in_at';
  static const String keyOfflineSessionExpiresAt = 'offline_session_expires_at';
  static const String keySessionGeneration = 'session_generation';

  static const List<String> allSessionKeys = [
    keyUserId,
    keyDisplayName,
    keyEmail,
    keyAccessToken,
    keyRefreshToken,
    keyTokenExpiresAt,
    keyLoggedInAt,
    keyOfflineSessionExpiresAt,
    keySessionGeneration,
  ];

  Future<void> saveAuthSession(AuthSession session) async {
    final map = session.toStorageMap();
    for (final entry in map.entries) {
      await _storage.write(key: entry.key, value: entry.value);
    }
  }

  Future<AuthSession?> readAuthSession() async {
    final userId = await _storage.read(key: keyUserId);
    final accessToken = await _storage.read(key: keyAccessToken);
    final refreshToken = await _storage.read(key: keyRefreshToken);
    final tokenExpiresAt = await _storage.read(key: keyTokenExpiresAt);
    final loggedInAt = await _storage.read(key: keyLoggedInAt);
    final offlineSessionExpiresAt = await _storage.read(
      key: keyOfflineSessionExpiresAt,
    );

    if (userId == null ||
        accessToken == null ||
        refreshToken == null ||
        tokenExpiresAt == null ||
        loggedInAt == null ||
        offlineSessionExpiresAt == null) {
      return null;
    }

    final displayName = await _storage.read(key: keyDisplayName) ?? '';
    final email = await _storage.read(key: keyEmail) ?? '';
    final sessionGenerationRaw = await _storage.read(key: keySessionGeneration);

    return AuthSession(
      userId: userId,
      displayName: displayName,
      email: email,
      accessToken: accessToken,
      refreshToken: refreshToken,
      tokenExpiresAt: DateTime.parse(tokenExpiresAt),
      loggedInAt: DateTime.parse(loggedInAt),
      offlineSessionExpiresAt: DateTime.parse(offlineSessionExpiresAt),
      sessionGeneration: int.tryParse(sessionGenerationRaw ?? '') ?? 1,
    );
  }

  Future<void> updateTokens({
    required String accessToken,
    required String refreshToken,
    required DateTime tokenExpiresAt,
    DateTime? offlineSessionExpiresAt,
    int? sessionGeneration,
  }) async {
    await _storage.write(key: keyAccessToken, value: accessToken);
    await _storage.write(key: keyRefreshToken, value: refreshToken);
    await _storage.write(
      key: keyTokenExpiresAt,
      value: tokenExpiresAt.toIso8601String(),
    );
    if (offlineSessionExpiresAt != null) {
      await _storage.write(
        key: keyOfflineSessionExpiresAt,
        value: offlineSessionExpiresAt.toIso8601String(),
      );
    }
    if (sessionGeneration != null) {
      await _storage.write(
        key: keySessionGeneration,
        value: sessionGeneration.toString(),
      );
    }
  }

  Future<void> updateDisplayName(String displayName) async {
    await _storage.write(key: keyDisplayName, value: displayName);
  }

  Future<void> clearAuthSession() async {
    for (final key in allSessionKeys) {
      await _storage.delete(key: key);
    }
  }

  Future<String?> readAccessToken() async {
    return _storage.read(key: keyAccessToken);
  }

  Future<String?> readRefreshToken() async {
    return _storage.read(key: keyRefreshToken);
  }

  Future<String?> readUserId() async {
    return _storage.read(key: keyUserId);
  }
}
