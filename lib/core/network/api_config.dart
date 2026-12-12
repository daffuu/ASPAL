import 'package:flutter/foundation.dart';

/// Konfigurasi terpusat URL API, validasi environment, dan resolver media.
class ApiConfig {
  ApiConfig._();

  static const String defaultEmulatorBaseUrl = 'http://10.0.2.2:8000/api/v1';
  static const String defaultAdbReverseBaseUrl = 'http://127.0.0.1:8000/api/v1';

  static const String rawApiBaseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: defaultEmulatorBaseUrl,
  );

  /// Mengembalikan `API_BASE_URL` ternormalisasi dan tervalidasi untuk mode aktif.
  static String configuredBaseUrl({bool isRelease = kReleaseMode}) {
    final normalized = normalizeApiBaseUrl(rawApiBaseUrl);
    validateApiBaseUrl(normalized, isRelease: isRelease);
    return normalized;
  }

  /// Menormalisasi base URL agar selalu berakhiran `/api/v1` tanpa duplikasi.
  static String normalizeApiBaseUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('API_BASE_URL tidak boleh kosong.');
    }
    var uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw FormatException('Format API_BASE_URL tidak valid: $raw');
    }
    var path = uri.path.replaceAll(RegExp(r'/+$'), '');
    if (!path.endsWith('/api/v1')) {
      path = path.isEmpty ? '/api/v1' : '$path/api/v1';
    }
    uri = uri.replace(path: path, query: null, fragment: null);
    return uri.toString().replaceAll(RegExp(r'#.*$'), '');
  }

  /// Memvalidasi base URL: mode release wajib HTTPS, debug mengizinkan HTTP lokal.
  static void validateApiBaseUrl(String url, {bool isRelease = kReleaseMode}) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        !uri.hasScheme ||
        !uri.hasAuthority ||
        uri.host.isEmpty) {
      throw FormatException('API_BASE_URL tidak valid: $url');
    }
    final scheme = uri.scheme.toLowerCase();
    if (isRelease && scheme != 'https') {
      throw FormatException(
        'Build release wajib menggunakan HTTPS untuk API_BASE_URL ($url).',
      );
    }
    if (scheme != 'http' && scheme != 'https') {
      throw FormatException('Skema API_BASE_URL harus http atau https ($url).');
    }
  }

  /// Me-resolve URL media relatif (seperti `/api/v1/media/{id}`) terhadap origin [baseUrl]
  /// tanpa menduplikasi prefix `/api/v1`.
  static String? resolveMediaUrl(String? rawUrl, {required String baseUrl}) {
    if (rawUrl == null) return null;
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return null;

    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.hasScheme) {
      return trimmed;
    }

    final normalizedBase = normalizeApiBaseUrl(baseUrl);
    final baseUri = Uri.parse(normalizedBase);
    if (trimmed.startsWith('/')) {
      return baseUri.resolve(trimmed).toString();
    }
    return Uri.parse('$normalizedBase/').resolve(trimmed).toString();
  }

  /// Memeriksa apakah [url] memiliki origin (scheme, host, port) yang sama dengan [baseUrl].
  static bool isSameOrigin(String url, String baseUrl) {
    final target = Uri.tryParse(url.trim());
    final base = Uri.tryParse(baseUrl.trim());
    if (target == null ||
        base == null ||
        !target.hasScheme ||
        !base.hasScheme) {
      return false;
    }
    int effectivePort(Uri u) {
      if (u.hasPort) return u.port;
      return u.scheme.toLowerCase() == 'https' ? 443 : 80;
    }

    return target.scheme.toLowerCase() == base.scheme.toLowerCase() &&
        target.host.toLowerCase() == base.host.toLowerCase() &&
        effectivePort(target) == effectivePort(base);
  }

  /// Mengembalikan header Bearer hanya jika [resolvedUrl] berada pada origin yang sama
  /// dengan [baseUrl] agar token tidak pernah bocor ke origin eksternal.
  static Map<String, String>? authHeadersForMedia(
    String? resolvedUrl,
    String? accessToken, {
    required String baseUrl,
  }) {
    if (resolvedUrl == null ||
        resolvedUrl.trim().isEmpty ||
        accessToken == null ||
        accessToken.trim().isEmpty) {
      return null;
    }
    if (!isSameOrigin(resolvedUrl, baseUrl)) {
      return null;
    }
    return {'Authorization': 'Bearer $accessToken'};
  }
}
