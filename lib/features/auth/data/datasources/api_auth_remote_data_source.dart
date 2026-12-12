import '../../../../core/contracts/dtos.dart';
import '../../../../core/contracts/ports.dart';
import '../../domain/models/user.dart';
import 'auth_remote_data_source.dart';

/// Implementasi [AuthRemoteDataSource] berbasis kontrak [ApiClient] P0.
///
/// Mengikuti kontrak OpenAPI v1 (`docs/openapi_v1.yaml`) dengan payload JSON
/// snake_case dan pemetaan error ternormalisasi [ApiFailure] -> [AuthException].
class ApiAuthRemoteDataSource implements AuthRemoteDataSource {
  ApiAuthRemoteDataSource({required this.apiClient, this.pathPrefix = ''});

  final ApiClient apiClient;
  final String pathPrefix;

  String _path(String endpoint) => '$pathPrefix$endpoint';

  @override
  Future<AuthRemoteResponse> register({
    required String name,
    required String email,
    required String password,
  }) async {
    try {
      final response = await apiClient.request(
        'POST',
        _path('/auth/register'),
        body: {
          'display_name': name.trim(),
          'email': email.trim().toLowerCase(),
          'password': password,
        },
        auth: false,
      );
      return _parseAuthResponse(response);
    } on ApiFailure catch (failure) {
      throw _mapFailure(failure);
    }
  }

  @override
  Future<AuthRemoteResponse> login({
    required String email,
    required String password,
  }) async {
    try {
      final response = await apiClient.request(
        'POST',
        _path('/auth/login'),
        body: {'email': email.trim().toLowerCase(), 'password': password},
        auth: false,
      );
      return _parseAuthResponse(response);
    } on ApiFailure catch (failure) {
      throw _mapFailure(failure, isLogin: true);
    }
  }

  @override
  Future<AuthRemoteResponse> refreshToken({
    required String refreshToken,
  }) async {
    try {
      final response = await apiClient.request(
        'POST',
        _path('/auth/refresh'),
        body: {'refresh_token': refreshToken},
        auth: false,
      );
      return _parseAuthResponse(response);
    } on ApiFailure catch (failure) {
      throw _mapFailure(failure);
    }
  }

  @override
  Future<User> getProfile({required String accessToken}) async {
    try {
      final response = await apiClient.request(
        'GET',
        _path('/auth/me'),
        auth: true,
      );
      return _parseUserResponse(response);
    } on ApiFailure catch (failure) {
      throw _mapFailure(failure);
    }
  }

  @override
  Future<User> updateProfile({
    required String accessToken,
    required String displayName,
  }) async {
    try {
      final response = await apiClient.request(
        'PATCH',
        _path('/auth/me'),
        body: {'display_name': displayName.trim()},
        auth: true,
      );
      return _parseUserResponse(response);
    } on ApiFailure catch (failure) {
      throw _mapFailure(failure);
    }
  }

  @override
  Future<void> updatePassword({
    required String accessToken,
    required String currentPassword,
    required String newPassword,
  }) async {
    try {
      await apiClient.request(
        'PATCH',
        _path('/auth/password'),
        body: {
          'current_password': currentPassword,
          'new_password': newPassword,
        },
        auth: true,
      );
    } on ApiFailure catch (failure) {
      throw _mapFailure(failure);
    }
  }

  @override
  Future<void> logout({required String accessToken}) async {
    try {
      await apiClient.request(
        'POST',
        _path('/auth/logout'),
        headers: accessToken.isNotEmpty
            ? {'Authorization': 'Bearer $accessToken'}
            : null,
        auth: false,
      );
    } on ApiFailure catch (failure) {
      throw _mapFailure(failure);
    }
  }

  AuthRemoteResponse _parseAuthResponse(ApiResponse response) {
    final data = response.data;
    if (data == null) {
      throw const ServerException('Respons autentikasi dari server kosong');
    }

    final userJson = data['user'];
    final accessToken = data['access_token'];
    final refreshToken = data['refresh_token'];
    final tokenExpiresAtStr = data['token_expires_at'];
    final offlineExpiresAtStr = data['offline_session_expires_at'];

    if (userJson is! Map<String, dynamic> ||
        accessToken is! String ||
        accessToken.isEmpty ||
        refreshToken is! String ||
        refreshToken.isEmpty ||
        tokenExpiresAtStr is! String ||
        offlineExpiresAtStr is! String) {
      throw const ServerException('Format respons autentikasi tidak valid');
    }

    final tokenExpiresAt = DateTime.tryParse(tokenExpiresAtStr);
    final offlineSessionExpiresAt = DateTime.tryParse(offlineExpiresAtStr);
    if (tokenExpiresAt == null || offlineSessionExpiresAt == null) {
      throw const ServerException('Format waktu kedaluwarsa token tidak valid');
    }

    final user = User.fromJson(userJson);
    if (user.userId.isEmpty) {
      throw const ServerException(
        'ID pengguna tidak tersedia pada respons server',
      );
    }

    return AuthRemoteResponse(
      user: user,
      accessToken: accessToken,
      refreshToken: refreshToken,
      tokenExpiresAt: tokenExpiresAt,
      offlineSessionExpiresAt: offlineSessionExpiresAt,
    );
  }

  User _parseUserResponse(ApiResponse response) {
    final data = response.data;
    if (data == null) {
      throw const ServerException('Respons profil dari server kosong');
    }
    final user = User.fromJson(data);
    if (user.userId.isEmpty) {
      throw const ServerException('Data profil pengguna tidak valid');
    }
    return user;
  }

  AuthException _mapFailure(ApiFailure failure, {bool isLogin = false}) {
    final code = failure.code.toUpperCase();
    final status = failure.httpStatus;

    if (code == 'DUPLICATE_EMAIL' || status == 409) {
      return DuplicateEmailException(failure.message);
    }

    if (code == 'INVALID_CURRENT_PASSWORD') {
      return InvalidCurrentPasswordException(failure.message);
    }

    if (code == 'INVALID_CREDENTIALS' || (isLogin && status == 401)) {
      return InvalidCredentialsException(failure.message);
    }

    if (failure.isSessionExpired ||
        status == 401 ||
        code == 'AUTH_EXPIRED' ||
        code == 'AUTH_REQUIRED' ||
        code == 'INVALID_TOKEN' ||
        code == 'TOKEN_EXPIRED' ||
        code == 'SESSION_EXPIRED' ||
        code == 'SESSION_REVOKED') {
      return InvalidTokenException(failure.message);
    }

    if (code == 'NO_NETWORK' ||
        code == 'TIMEOUT' ||
        (failure.isTransient && status == null)) {
      return NetworkException(failure.message);
    }

    if (failure.isTransient || (status != null && status >= 500)) {
      return ServerException(failure.message);
    }

    return AuthException(failure.message, code: failure.code);
  }
}
