import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../contracts/contracts.dart';
import 'api_config.dart';

/// Implementasi tunggal [ApiClient] berbasis package `http`.
class HttpApiClient implements ApiClient {
  HttpApiClient({
    required String baseUrl,
    required this._sessionPort,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 15),
  }) : baseUrl = ApiConfig.normalizeApiBaseUrl(baseUrl),
       _httpClient = httpClient ?? http.Client();

  final String baseUrl;
  final SessionPort _sessionPort;
  final http.Client _httpClient;
  final Duration timeout;

  Uri _buildUri(String path, [Map<String, String>? query]) {
    final normalizedBase = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    var normalizedPath = path.startsWith('/') ? path : '/$path';
    if (normalizedBase.endsWith('/api/v1') &&
        (normalizedPath == '/api/v1' ||
            normalizedPath.startsWith('/api/v1/'))) {
      normalizedPath = normalizedPath.substring('/api/v1'.length);
      if (normalizedPath.isEmpty) normalizedPath = '/';
    }
    final uri = Uri.parse('$normalizedBase$normalizedPath');
    return query == null || query.isEmpty
        ? uri
        : uri.replace(queryParameters: query);
  }

  @override
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool auth = true,
    String? accessTokenOverride,
  }) async {
    return _executeWithRefresh(
      auth: auth,
      accessTokenOverride: accessTokenOverride,
      allowRefresh:
          auth &&
          accessTokenOverride == null &&
          !path.endsWith('/auth/refresh'),
      send: (token) async {
        final uri = _buildUri(path, query);
        final headers = <String, String>{
          'Accept': 'application/json',
          if (body != null) 'Content-Type': 'application/json',
          if (token != null) 'Authorization': 'Bearer $token',
        };
        final encodedBody = body == null
            ? null
            : (body is String ? body : jsonEncode(body));
        final req = http.Request(method.toUpperCase(), uri)
          ..headers.addAll(headers);
        if (encodedBody != null) {
          req.body = encodedBody;
        }
        final streamed = await _httpClient.send(req).timeout(timeout);
        return http.Response.fromStream(streamed);
      },
    );
  }

  @override
  Future<ApiResponse> upload(
    String path, {
    required Map<String, String> fields,
    String? fileFieldName,
    String? filePath,
    bool auth = true,
  }) async {
    return _executeWithRefresh(
      auth: auth,
      allowRefresh: auth,
      send: (token) async {
        final uri = _buildUri(path);
        final req = http.MultipartRequest('POST', uri)
          ..headers['Accept'] = 'application/json'
          ..fields.addAll(fields);
        if (token != null) {
          req.headers['Authorization'] = 'Bearer $token';
        }
        if (fileFieldName != null && filePath != null && filePath.isNotEmpty) {
          req.files.add(
            await http.MultipartFile.fromPath(fileFieldName, filePath),
          );
        }
        final streamed = await _httpClient.send(req).timeout(timeout);
        return http.Response.fromStream(streamed);
      },
    );
  }

  Future<ApiResponse> _executeWithRefresh({
    required bool auth,
    required bool allowRefresh,
    String? accessTokenOverride,
    required Future<http.Response> Function(String? token) send,
  }) async {
    final token = auth
        ? accessTokenOverride ?? await _sessionPort.accessToken()
        : null;
    var response = await _sendSafe(() => send(token));

    if (response.statusCode == 401 && allowRefresh) {
      final outcome = await _sessionPort.refreshSession();
      switch (outcome) {
        case RefreshOutcome.valid:
          final newToken = await _sessionPort.accessToken();
          response = await _sendSafe(() => send(newToken));
        case RefreshOutcome.expired:
          throw const ApiFailure(
            code: 'AUTH_EXPIRED',
            message: 'Sesi login telah berakhir. Silakan login ulang.',
            kind: ApiFailureKind.sessionExpired,
            httpStatus: 401,
          );
        case RefreshOutcome.transientError:
          throw const ApiFailure(
            code: 'NETWORK_ERROR',
            message: 'Gagal memperbarui sesi karena kendala jaringan.',
            kind: ApiFailureKind.transient,
          );
      }
    }

    return _parseResponse(response);
  }

  Future<http.Response> _sendSafe(Future<http.Response> Function() fn) async {
    try {
      return await fn();
    } on TimeoutException {
      throw const ApiFailure(
        code: 'TIMEOUT',
        message: 'Waktu tunggu permintaan ke server habis.',
        kind: ApiFailureKind.transient,
      );
    } on SocketException {
      throw const ApiFailure(
        code: 'NO_NETWORK',
        message: 'Tidak dapat terhubung ke server.',
        kind: ApiFailureKind.transient,
      );
    } on http.ClientException {
      throw const ApiFailure(
        code: 'NETWORK_ERROR',
        message: 'Gangguan koneksi jaringan.',
        kind: ApiFailureKind.transient,
      );
    }
  }

  ApiResponse _parseResponse(http.Response response) {
    Map<String, dynamic>? decoded;
    if (response.body.isNotEmpty) {
      try {
        final raw = jsonDecode(response.body);
        if (raw is Map<String, dynamic>) {
          decoded = raw;
        }
      } catch (_) {
        decoded = null;
      }
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      return ApiResponse(
        statusCode: response.statusCode,
        data: decoded,
        headers: response.headers,
      );
    }

    final code = decoded?['code']?.toString() ?? 'HTTP_${response.statusCode}';
    final message =
        decoded?['message']?.toString() ??
        'Permintaan gagal (${response.statusCode}).';

    if (response.statusCode == 401) {
      throw ApiFailure(
        code: code,
        message: message,
        kind: ApiFailureKind.sessionExpired,
        httpStatus: 401,
      );
    }
    if (response.statusCode == 408 ||
        response.statusCode == 429 ||
        response.statusCode >= 500) {
      throw ApiFailure(
        code: code,
        message: message,
        kind: ApiFailureKind.transient,
        httpStatus: response.statusCode,
        retryAfter: _parseRetryAfter(response.headers['retry-after']),
      );
    }
    throw ApiFailure(
      code: code,
      message: message,
      kind: ApiFailureKind.permanent,
      httpStatus: response.statusCode,
    );
  }

  Duration? _parseRetryAfter(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final seconds = int.tryParse(trimmed);
    if (seconds != null) {
      return seconds > 0 ? Duration(seconds: seconds) : Duration.zero;
    }
    try {
      final target = HttpDate.parse(trimmed).toUtc();
      final diff = target.difference(DateTime.now().toUtc());
      return diff.isNegative ? Duration.zero : diff;
    } catch (_) {
      return null;
    }
  }
}
