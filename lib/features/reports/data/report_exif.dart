import 'dart:typed_data';

import '../domain/models/report_validation.dart';

/// Status hasil pembacaan metadata GPS EXIF dari foto asli.
enum ExifGpsStatus { found, missing, invalid, unreadable }

/// Hasil ekstraksi koordinat GPS dari metadata EXIF foto.
class ExifGpsResult {
  const ExifGpsResult._(this.status, {this.latitude, this.longitude});

  const ExifGpsResult.found({
    required double latitude,
    required double longitude,
  }) : this._(ExifGpsStatus.found, latitude: latitude, longitude: longitude);

  const ExifGpsResult.missing() : this._(ExifGpsStatus.missing);
  const ExifGpsResult.invalid() : this._(ExifGpsStatus.invalid);
  const ExifGpsResult.unreadable() : this._(ExifGpsStatus.unreadable);

  final ExifGpsStatus status;
  final double? latitude;
  final double? longitude;

  bool get hasCoordinate =>
      status == ExifGpsStatus.found && hasValidCoordinates(latitude, longitude);
}

/// Membaca koordinat GPS dari metadata EXIF foto asli (JPEG APP1, PNG eXIf,
/// WebP EXIF, atau TIFF mentah) sebelum proses resize atau kompresi.
///
/// Selalu aman terhadap metadata hilang, rusak, terpotong, atau tidak valid.
ExifGpsResult extractExifGps(Uint8List bytes) {
  try {
    if (bytes.length < 4) return const ExifGpsResult.missing();

    // JPEG: SOI (FF D8)
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
      return _extractFromJpeg(bytes);
    }

    // PNG: 89 50 4E 47 0D 0A 1A 0A
    if (_matchesSignature(bytes, _pngSignature)) {
      return _extractFromPng(bytes);
    }

    // WebP: RIFF .... WEBP
    if (bytes.length >= 12 &&
        _matchesAscii(bytes, 0, 'RIFF') &&
        _matchesAscii(bytes, 8, 'WEBP')) {
      return _extractFromWebP(bytes);
    }

    // Raw TIFF (II*\0 atau MM\0*)
    if (_looksLikeTiff(bytes, 0, bytes.length)) {
      return _extractFromTiff(bytes, 0, bytes.length);
    }

    return const ExifGpsResult.missing();
  } catch (_) {
    return const ExifGpsResult.unreadable();
  }
}

const List<int> _pngSignature = [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
];

const List<int> _exifHeader = [
  0x45, // E
  0x78, // x
  0x69, // i
  0x66, // f
  0x00,
  0x00,
];

ExifGpsResult _extractFromJpeg(Uint8List bytes) {
  var offset = 2;
  var sawInvalidExif = false;

  while (offset + 1 < bytes.length) {
    if (bytes[offset] != 0xFF) break;
    while (offset < bytes.length && bytes[offset] == 0xFF) {
      offset++;
    }
    if (offset >= bytes.length) break;

    final marker = bytes[offset++];
    // EOI (D9) atau SOS (DA): data EXIF selalu berada sebelum scan citra.
    if (marker == 0xD9 || marker == 0xDA) break;
    // Marker tanpa panjang segmen (TEM, RST0..RST7, SOI).
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD8)) continue;

    if (offset + 2 > bytes.length) {
      return sawInvalidExif
          ? const ExifGpsResult.invalid()
          : const ExifGpsResult.missing();
    }

    final segLength = (bytes[offset] << 8) | bytes[offset + 1];
    if (segLength < 2 || offset + segLength > bytes.length) {
      // Jika APP1 EXIF terpotong, tandai invalid.
      if (marker == 0xE1 &&
          offset + 2 + _exifHeader.length <= bytes.length &&
          _matchesAt(bytes, offset + 2, _exifHeader)) {
        return const ExifGpsResult.invalid();
      }
      return sawInvalidExif
          ? const ExifGpsResult.invalid()
          : const ExifGpsResult.missing();
    }

    if (marker == 0xE1) {
      final dataStart = offset + 2;
      final dataLen = segLength - 2;
      if (dataLen >= _exifHeader.length &&
          _matchesAt(bytes, dataStart, _exifHeader)) {
        final tiffStart = dataStart + _exifHeader.length;
        final tiffLen = dataLen - _exifHeader.length;
        final parsed = _extractFromTiff(bytes, tiffStart, tiffLen);
        if (parsed.status == ExifGpsStatus.found) return parsed;
        if (parsed.status == ExifGpsStatus.invalid) sawInvalidExif = true;
      }
    }

    offset += segLength;
  }

  return sawInvalidExif
      ? const ExifGpsResult.invalid()
      : const ExifGpsResult.missing();
}

ExifGpsResult _extractFromPng(Uint8List bytes) {
  final view = ByteData.sublistView(bytes);
  var offset = 8;
  var sawInvalidExif = false;

  while (offset + 12 <= bytes.length) {
    final chunkLen = view.getUint32(offset, Endian.big);
    final typeOffset = offset + 4;
    final dataStart = offset + 8;
    if (dataStart + chunkLen + 4 > bytes.length) break;

    if (_matchesAscii(bytes, typeOffset, 'eXIf')) {
      final hasPrefix =
          chunkLen >= _exifHeader.length &&
          _matchesAt(bytes, dataStart, _exifHeader);
      final tiffStart = hasPrefix ? dataStart + _exifHeader.length : dataStart;
      final tiffLen = hasPrefix ? chunkLen - _exifHeader.length : chunkLen;
      final parsed = _extractFromTiff(bytes, tiffStart, tiffLen);
      if (parsed.status == ExifGpsStatus.found) return parsed;
      if (parsed.status == ExifGpsStatus.invalid) sawInvalidExif = true;
    } else if (_matchesAscii(bytes, typeOffset, 'IEND')) {
      break;
    }

    offset = dataStart + chunkLen + 4;
  }

  return sawInvalidExif
      ? const ExifGpsResult.invalid()
      : const ExifGpsResult.missing();
}

ExifGpsResult _extractFromWebP(Uint8List bytes) {
  final view = ByteData.sublistView(bytes);
  var offset = 12;
  var sawInvalidExif = false;

  while (offset + 8 <= bytes.length) {
    final chunkLen = view.getUint32(offset + 4, Endian.little);
    final dataStart = offset + 8;
    if (dataStart + chunkLen > bytes.length) break;

    if (_matchesAscii(bytes, offset, 'EXIF')) {
      final hasPrefix =
          chunkLen >= _exifHeader.length &&
          _matchesAt(bytes, dataStart, _exifHeader);
      final tiffStart = hasPrefix ? dataStart + _exifHeader.length : dataStart;
      final tiffLen = hasPrefix ? chunkLen - _exifHeader.length : chunkLen;
      final parsed = _extractFromTiff(bytes, tiffStart, tiffLen);
      if (parsed.status == ExifGpsStatus.found) return parsed;
      if (parsed.status == ExifGpsStatus.invalid) sawInvalidExif = true;
    }

    offset = dataStart + chunkLen + (chunkLen.isOdd ? 1 : 0);
  }

  return sawInvalidExif
      ? const ExifGpsResult.invalid()
      : const ExifGpsResult.missing();
}

bool _looksLikeTiff(Uint8List bytes, int start, int length) {
  if (length < 8 || start + length > bytes.length) return false;
  final little = bytes[start] == 0x49 && bytes[start + 1] == 0x49;
  final big = bytes[start] == 0x4D && bytes[start + 1] == 0x4D;
  if (!little && !big) return false;
  final view = ByteData.sublistView(bytes, start, start + length);
  return view.getUint16(2, little ? Endian.little : Endian.big) == 42;
}

ExifGpsResult _extractFromTiff(Uint8List bytes, int start, int length) {
  if (length < 8 || start < 0 || start + length > bytes.length) {
    return const ExifGpsResult.invalid();
  }

  final Endian endian;
  if (bytes[start] == 0x49 && bytes[start + 1] == 0x49) {
    endian = Endian.little;
  } else if (bytes[start] == 0x4D && bytes[start + 1] == 0x4D) {
    endian = Endian.big;
  } else {
    return const ExifGpsResult.invalid();
  }

  final view = ByteData.sublistView(bytes, start, start + length);
  if (view.getUint16(2, endian) != 42) {
    return const ExifGpsResult.invalid();
  }

  final ifd0Offset = view.getUint32(4, endian);
  if (ifd0Offset < 8 || ifd0Offset + 2 > length) {
    return const ExifGpsResult.invalid();
  }

  final ifd0Count = view.getUint16(ifd0Offset, endian);
  if (ifd0Offset + 2 + ifd0Count * 12 > length) {
    return const ExifGpsResult.invalid();
  }

  int? gpsIfdOffset;
  for (var i = 0; i < ifd0Count; i++) {
    final entry = ifd0Offset + 2 + i * 12;
    final tag = view.getUint16(entry, endian);
    if (tag == 0x8825) {
      final type = view.getUint16(entry + 2, endian);
      gpsIfdOffset = type == 3
          ? view.getUint16(entry + 8, endian)
          : view.getUint32(entry + 8, endian);
      break;
    }
  }

  if (gpsIfdOffset == null || gpsIfdOffset == 0) {
    return const ExifGpsResult.missing();
  }
  if (gpsIfdOffset < 8 || gpsIfdOffset + 2 > length) {
    return const ExifGpsResult.invalid();
  }

  final gpsCount = view.getUint16(gpsIfdOffset, endian);
  if (gpsIfdOffset + 2 + gpsCount * 12 > length) {
    return const ExifGpsResult.invalid();
  }

  String? latRef;
  String? lonRef;
  double? latAbs;
  double? lonAbs;
  var sawGpsCoordTag = false;
  var sawNonEmptyAscii = false;
  var malformedGpsTag = false;

  for (var i = 0; i < gpsCount; i++) {
    final entry = gpsIfdOffset + 2 + i * 12;
    final tag = view.getUint16(entry, endian);
    final type = view.getUint16(entry + 2, endian);
    final count = view.getUint32(entry + 4, endian);

    switch (tag) {
      case 0x0001: // GPSLatitudeRef
        sawGpsCoordTag = true;
        latRef = _readAsciiTag(
          bytes,
          start,
          length,
          view,
          entry,
          type,
          count,
          endian,
        );
        if (latRef != null) {
          sawNonEmptyAscii = true;
        }
      case 0x0002: // GPSLatitude
        sawGpsCoordTag = true;
        latAbs = _readDmsTag(view, length, entry, type, count, endian);
        if (latAbs == null) malformedGpsTag = true;
      case 0x0003: // GPSLongitudeRef
        sawGpsCoordTag = true;
        lonRef = _readAsciiTag(
          bytes,
          start,
          length,
          view,
          entry,
          type,
          count,
          endian,
        );
        if (lonRef != null) {
          sawNonEmptyAscii = true;
        }
      case 0x0004: // GPSLongitude
        sawGpsCoordTag = true;
        lonAbs = _readDmsTag(view, length, entry, type, count, endian);
        if (lonAbs == null) malformedGpsTag = true;
    }
  }

  if (!sawGpsCoordTag) return const ExifGpsResult.missing();
  // Sebagian kamera menulis tag ref kosong ("\0") tanpa nilai koordinat saat GPS mati.
  if (!malformedGpsTag &&
      !sawNonEmptyAscii &&
      latAbs == null &&
      lonAbs == null) {
    return const ExifGpsResult.missing();
  }
  if (malformedGpsTag ||
      latRef == null ||
      lonRef == null ||
      latAbs == null ||
      lonAbs == null) {
    return const ExifGpsResult.invalid();
  }

  final normLatRef = latRef.trim().toUpperCase();
  final normLonRef = lonRef.trim().toUpperCase();
  if ((normLatRef != 'N' && normLatRef != 'S') ||
      (normLonRef != 'E' && normLonRef != 'W')) {
    return const ExifGpsResult.invalid();
  }

  final latitude = normLatRef == 'S' ? -latAbs : latAbs;
  final longitude = normLonRef == 'W' ? -lonAbs : lonAbs;

  if (!hasValidCoordinates(latitude, longitude)) {
    return const ExifGpsResult.invalid();
  }
  // Tolak koordinat placeholder (0, 0) yang sering ditulis kamera tanpa kunci GPS.
  if (latitude == 0.0 && longitude == 0.0) {
    return const ExifGpsResult.invalid();
  }

  return ExifGpsResult.found(latitude: latitude, longitude: longitude);
}

String? _readAsciiTag(
  Uint8List bytes,
  int tiffStart,
  int tiffLength,
  ByteData view,
  int entryOffset,
  int type,
  int count,
  Endian endian,
) {
  if (type != 2 || count == 0 || count > 64) return null;
  final int dataOffset;
  if (count <= 4) {
    dataOffset = entryOffset + 8;
  } else {
    final pointer = view.getUint32(entryOffset + 8, endian);
    if (pointer + count > tiffLength) return null;
    dataOffset = pointer;
  }
  final buffer = StringBuffer();
  for (var i = 0; i < count; i++) {
    final code = bytes[tiffStart + dataOffset + i];
    if (code == 0) break;
    buffer.writeCharCode(code);
  }
  final value = buffer.toString().trim();
  return value.isEmpty ? null : value;
}

double? _readDmsTag(
  ByteData view,
  int tiffLength,
  int entryOffset,
  int type,
  int count,
  Endian endian,
) {
  // Type 5 = RATIONAL (unsigned), Type 10 = SRATIONAL (signed).
  if ((type != 5 && type != 10) || count < 3) return null;
  final dataOffset = view.getUint32(entryOffset + 8, endian);
  if (dataOffset + 24 > tiffLength) return null;

  final parts = <double>[];
  for (var i = 0; i < 3; i++) {
    final pos = dataOffset + i * 8;
    final double numValue;
    final double denValue;
    if (type == 5) {
      numValue = view.getUint32(pos, endian).toDouble();
      denValue = view.getUint32(pos + 4, endian).toDouble();
    } else {
      numValue = view.getInt32(pos, endian).toDouble();
      denValue = view.getInt32(pos + 4, endian).toDouble();
    }
    if (denValue == 0) return null;
    final rational = numValue / denValue;
    if (!rational.isFinite || rational < 0) return null;
    parts.add(rational);
  }

  final degrees = parts[0];
  final minutes = parts[1];
  final seconds = parts[2];
  if (minutes >= 60 || seconds >= 60) return null;
  final decimal = degrees + (minutes / 60.0) + (seconds / 3600.0);
  return decimal.isFinite ? decimal : null;
}

bool _matchesSignature(Uint8List bytes, List<int> sig) =>
    bytes.length >= sig.length && _matchesAt(bytes, 0, sig);

bool _matchesAt(Uint8List bytes, int offset, List<int> expected) {
  if (offset < 0 || offset + expected.length > bytes.length) return false;
  for (var i = 0; i < expected.length; i++) {
    if (bytes[offset + i] != expected[i]) return false;
  }
  return true;
}

bool _matchesAscii(Uint8List bytes, int offset, String ascii) {
  if (offset < 0 || offset + ascii.length > bytes.length) return false;
  for (var i = 0; i < ascii.length; i++) {
    if (bytes[offset + i] != ascii.codeUnitAt(i)) return false;
  }
  return true;
}
