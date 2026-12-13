import 'dart:async';
import 'dart:typed_data';

import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';

import '../domain/models/report.dart';
import '../domain/models/report_validation.dart';
import 'report_exif.dart';
import 'report_photos.dart';

typedef CaptureLocation = ({
  double latitude,
  double longitude,
  double? accuracy,
});

class CapturedPhoto {
  const CapturedPhoto(
    this.bytes,
    this.source,
    this.location,
    this.warning, {
    String? photoSource,
    this.exifStatus,
  }) : photoSource =
           photoSource ??
           (source == ReportGpsSource.camera
               ? ReportPhotoSource.camera
               : ReportPhotoSource.gallery);

  final Uint8List bytes;

  /// Nilai awal `gps_source` (`camera`, `exif`, atau `manual`).
  final String source;

  /// Nilai `photo_source` (`camera` atau `gallery`).
  final String photoSource;

  final CaptureLocation? location;
  final String? warning;
  final ExifGpsStatus? exifStatus;
}

class ReportCapture {
  ReportCapture({
    this.photos = const ReportPhotos(),
    this.pick = _pick,
    this.locate = _locate,
    this.readExif = extractExifGps,
  });

  final ReportPhotos photos;
  final Future<XFile?> Function(ImageSource) pick;
  final Future<CaptureLocation> Function() locate;
  final ExifGpsResult Function(Uint8List bytes) readExif;

  static Future<XFile?> _pick(ImageSource source) {
    if (source == ImageSource.gallery) {
      // Ambil foto galeri asli tanpa maxWidth/maxHeight/imageQuality agar
      // metadata EXIF GPS tidak dibuang oleh scaler platform sebelum dibaca.
      return ImagePicker().pickImage(source: source, requestFullMetadata: true);
    }
    return ImagePicker().pickImage(
      source: source,
      maxWidth: 2400,
      maxHeight: 2400,
      imageQuality: 88,
    );
  }

  static Future<CaptureLocation> _locate() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      throw const FormatException('Aktifkan layanan lokasi untuk merekam GPS.');
    }
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.deniedForever) {
      throw const FormatException(
        'Izin lokasi diblokir. Aktifkan di pengaturan aplikasi.',
      );
    }
    if (permission == LocationPermission.denied) {
      throw const FormatException('Izin lokasi ditolak.');
    }
    final pos = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        timeLimit: Duration(seconds: 5),
      ),
    );
    return (
      latitude: pos.latitude,
      longitude: pos.longitude,
      accuracy: normalizeGpsAccuracy(pos.accuracy),
    );
  }

  /// Mengambil lokasi perangkat terkini secara aman untuk opsi ambil ulang GPS
  /// kamera maupun alternatif GPS terkini pada foto galeri.
  Future<({CaptureLocation? location, String? warning})>
  captureCurrentLocation() async {
    try {
      final raw = await locate();
      if (!hasValidCoordinates(raw.latitude, raw.longitude)) {
        return (location: null, warning: 'Koordinat GPS tidak valid.');
      }
      return (
        location: (
          latitude: raw.latitude,
          longitude: raw.longitude,
          accuracy: normalizeGpsAccuracy(raw.accuracy),
        ),
        warning: null,
      );
    } on TimeoutException {
      return (
        location: null,
        warning: 'GPS belum memperoleh koordinat dalam 5 detik.',
      );
    } on FormatException catch (e) {
      return (location: null, warning: e.message);
    } catch (_) {
      return (location: null, warning: 'Lokasi belum diperoleh.');
    }
  }

  Future<CapturedPhoto?> capture(ImageSource source) async {
    final picked = await pick(source);
    if (picked == null) return null;

    final rawBytes = await picked.readAsBytes();

    if (source == ImageSource.camera) {
      final gps = await captureCurrentLocation();
      final bytes = await photos.prepare(rawBytes);
      return CapturedPhoto(
        bytes,
        ReportGpsSource.camera,
        gps.location,
        gps.warning,
        photoSource: ReportPhotoSource.camera,
      );
    }

    // Foto galeri: baca metadata EXIF GPS dari byte asli SEBELUM resize/kompresi.
    // Jangan mengakses GPS perangkat secara otomatis pada saat memilih dari galeri.
    ExifGpsResult exif;
    try {
      exif = readExif(rawBytes);
    } catch (_) {
      exif = const ExifGpsResult.unreadable();
    }

    final bytes = await photos.prepare(rawBytes);

    if (exif.hasCoordinate) {
      return CapturedPhoto(
        bytes,
        ReportGpsSource.exif,
        (latitude: exif.latitude!, longitude: exif.longitude!, accuracy: null),
        null,
        photoSource: ReportPhotoSource.gallery,
        exifStatus: ExifGpsStatus.found,
      );
    }

    final warning = switch (exif.status) {
      ExifGpsStatus.missing => 'Foto galeri tidak memiliki metadata lokasi EXIF. Pilih titik lokasi di peta atau gunakan GPS terkini. Foto dapat disimpan sebagai draft.',
      ExifGpsStatus.invalid => 'Metadata lokasi EXIF pada foto tidak valid. Pilih titik lokasi di peta atau gunakan GPS terkini. Foto dapat disimpan sebagai draft.',
      ExifGpsStatus.unreadable => 'Metadata lokasi EXIF foto tidak dapat diakses. Pilih titik lokasi di peta atau gunakan GPS terkini. Foto dapat disimpan sebagai draft.',
      ExifGpsStatus.found => null,
    };

    return CapturedPhoto(
      bytes,
      ReportGpsSource.manual,
      null,
      warning,
      photoSource: ReportPhotoSource.gallery,
      exifStatus: exif.status,
    );
  }
}
