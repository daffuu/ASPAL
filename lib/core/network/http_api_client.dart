import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../contracts/contracts.dart';

/// Implementasi tunggal [ApiClient] berbasis package `http`.
class HttpApiClient implements ApiClient {
  HttpApiClient({
    required this.baseUrl,
    required this._sessionPort,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 15),
  }) : _httpClient = httpClient ?? http.Client();

  final String baseUrl;
  final SessionPort _sessionPort;
  final http.Client _httpClient;
  final Duration timeout;

  /// Origin server tanpa suffix `/api/v1` (untuk resolve URL media `/api/v1/...`).
  String get originBaseUrl {
    final trimmed = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    if (trimmed.endsWith('/api/v1')) {
      return trimmed.substring(0, trimmed.length - '/api/v1'.length);
    }
    return trimmed;
  }

  Uri _buildUri(String path, [Map<String, String>? query]) {
    final normalizedBase = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    final normalizedPath = path.startsWith('/') ? path : '/$path';

    final String fullUrl;
    if (normalizedBase.endsWith('/api/v1')) {
      if (normalizedPath.startsWith('/api/v1/')) {
        fullUrl = '$originBaseUrl$normalizedPath';
      } else {
        fullUrl = '$normalizedBase$normalizedPath';
      }
    } else if (normalizedPath == '/health' ||
        normalizedPath.startsWith('/api/v1/')) {
      fullUrl = '$normalizedBase$normalizedPath';
    } else {
      fullUrl = '$normalizedBase/api/v1$normalizedPath';
    }

    final uri = Uri.parse(fullUrl);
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
    Map<String, String>? headers,
    bool auth = true,
  }) async {
    final hasExplicitAuth =
        headers != null &&
        headers.keys.any((k) => k.toLowerCase() == 'authorization');
    return _executeWithRefresh(
      auth: auth && !hasExplicitAuth,
      allowRefresh: auth && !hasExplicitAuth && !path.endsWith('/auth/refresh'),
      send: (token) async {
        final uri = _buildUri(path, query);
        final reqHeaders = <String, String>{
          'Accept': 'application/json',
          if (body != null) 'Content-Type': 'application/json',
          if (token != null) 'Authorization': 'Bearer $token',
          ...?headers,
        };
        final encodedBody = body == null
            ? null
            : (body is String ? body : jsonEncode(body));
        final req = http.Request(method.toUpperCase(), uri)
          ..headers.addAll(reqHeaders);
        if (encodedBody != null) {
          req.body = encodedBody;
        }
        final streamed = await _httpClient.send(req).timeout(timeout);
        return http.Response.fromStream(streamed).timeout(timeout);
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
        return http.Response.fromStream(streamed).timeout(timeout);
      },
    );
  }

  Future<ApiResponse> _executeWithRefresh({
    required bool auth,
    required bool allowRefresh,
    required Future<http.Response> Function(String? token) send,
  }) async {
    var token = auth ? await _sessionPort.accessToken() : null;
    var refreshedBeforeSend = false;

    if (auth &&
        token == null &&
        allowRefresh &&
        await _sessionPort.currentSession() != null) {
      refreshedBeforeSend = true;
      final outcome = await _sessionPort.refreshSession();
      switch (outcome) {
        case RefreshOutcome.valid:
          token = await _sessionPort.accessToken();
          if (token == null) {
            throw const ApiFailure(
              code: 'AUTH_EXPIRED',
              message: 'Sesi login telah berakhir. Silakan login ulang.',
              kind: ApiFailureKind.sessionExpired,
              httpStatus: 401,
            );
          }
        case RefreshOutcome.expired:
          throw const ApiFailure(
            code: 'AUTH_EXPIRED',
            message: 'Sesi login telah berakhir. Silakan login ulang.',
            kind: ApiFailureKind.sessionExpired,
            httpStatus: 401,
          );
        case RefreshOutcome.transientError:
          throw const ApiFailure(
            code: 'NO_NETWORK',
            message: 'Gagal memperbarui sesi karena kendala jaringan.',
            kind: ApiFailureKind.transient,
          );
      }
    }

    var response = await _sendSafe(() => send(token));

    if (response.statusCode == 401 && allowRefresh && !refreshedBeforeSend) {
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
            code: 'NO_NETWORK',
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
    } on HandshakeException {
      throw const ApiFailure(
        code: 'TLS_ERROR',
        message: 'Koneksi aman ke server gagal dibuat.',
        kind: ApiFailureKind.transient,
      );
    } on TlsException {
      throw const ApiFailure(
        code: 'TLS_ERROR',
        message: 'Koneksi aman ke server gagal dibuat.',
        kind: ApiFailureKind.transient,
      );
    } on FileSystemException {
      throw const ApiFailure(
        code: 'LOCAL_FILE_MISSING',
        message: 'File foto lokal tidak ditemukan di perangkat.',
        kind: ApiFailureKind.permanent,
      );
    } on http.ClientException {
      throw const ApiFailure(
        code: 'NETWORK_ERROR',
        message: 'Gangguan koneksi jaringan.',
        kind: ApiFailureKind.transient,
      );
    }
  }

  Duration? _parseRetryAfter(Map<String, String> headers) {
    final raw = headers['retry-after']?.trim();
    if (raw == null || raw.isEmpty) return null;
    final seconds = int.tryParse(raw);
    if (seconds != null) {
      return seconds > 0 ? Duration(seconds: seconds) : Duration.zero;
    }
    try {
      final target = HttpDate.parse(raw).toUtc();
      final diff = target.difference(DateTime.now().toUtc());
      return diff.isNegative ? Duration.zero : diff;
    } catch (_) {
      return null;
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
    final retryAfter = _parseRetryAfter(response.headers);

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
        retryAfter: retryAfter,
      );
    }
    throw ApiFailure(
      code: code,
      message: message,
      kind: ApiFailureKind.permanent,
      httpStatus: response.statusCode,
    );
  }

  void close() => _httpClient.close();
}
