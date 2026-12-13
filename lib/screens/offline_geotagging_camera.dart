import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_map/flutter_map.dart' show TileProvider;
import 'package:image_picker/image_picker.dart';

import '../app_modules.dart';
import '../data/report_repository.dart' show kCategories, kSeverityLabels;
import '../features/reports/data/report_capture.dart';
import '../features/reports/data/report_exif.dart';
import '../features/reports/domain/models/report.dart';
import '../features/reports/domain/models/report_validation.dart';
import '../features/reports/domain/models/sync_status.dart';
import '../features/reports/presentation/report_location_map.dart';
import '../features/reports/report_form_service.dart';
import '../theme/app_theme.dart';

// ==========================================
// HALAMAN UTAMA: KAMERA + GEO-TAGGING (FR-01, FR-02, FR-03, I3-D)
// ==========================================
class OfflineGeotaggingCamera extends StatefulWidget {
  const OfflineGeotaggingCamera({
    super.key,
    this.service,
    this.capture,
    this.initialReport,
    this.tileProvider,
  });
  final Report? initialReport;
  final ReportFormService? service;
  final ReportCapture? capture;
  final TileProvider? tileProvider;

  @override
  State<OfflineGeotaggingCamera> createState() =>
      _OfflineGeotaggingCameraState();
}

class _OfflineGeotaggingCameraState extends State<OfflineGeotaggingCamera> {
  File? _imageFile;
  Uint8List? _imageBytes;
  late final _service =
      widget.service ?? ReportFormService(reportsModule.repository);
  late final _capture = widget.capture ?? ReportCapture();
  Report? _editing;
  double? _latitude, _longitude, _accuracy;
  String _gpsSource = '';
  String? _photoSource;
  bool _locationConfirmed = false;
  String? _locationNotice;
  bool _busy = false;

  bool get _hasPhoto => _imageBytes != null || _imageFile != null;
  bool get _hasCoordinates => hasValidCoordinates(_latitude, _longitude);
  bool get _isCameraPhoto =>
      _photoSource == ReportPhotoSource.camera ||
      (_photoSource == null && _gpsSource == ReportGpsSource.camera);

  void _message(String text) {
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _getImage(ImageSource source) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final photo = await _capture.capture(source);
      if (photo == null || !mounted) return;
      final notice = photo.exifStatus == ExifGpsStatus.found
          ? 'Titik awal dibaca dari metadata EXIF foto. Periksa pada peta dan konfirmasi lokasi.'
          : photo.warning;
      setState(() {
        _imageBytes = photo.bytes;
        _imageFile = null;
        _photoSource = photo.photoSource;
        _gpsSource = photo.source;
        _latitude = photo.location?.latitude;
        _longitude = photo.location?.longitude;
        _accuracy = accuracyForGpsSource(
          photo.source,
          photo.location?.accuracy,
        );
        // Reset konfirmasi setiap kali foto berubah (termasuk EXIF sebagai titik awal).
        _locationConfirmed = false;
        _locationNotice = notice;
      });
      if (photo.warning != null) {
        final text = photo.warning!.toLowerCase().contains('draft')
            ? photo.warning!
            : '${photo.warning} Foto dapat disimpan sebagai draft.';
        _message(text);
      } else if (photo.exifStatus == ExifGpsStatus.found) {
        _message(
          'Koordinat awal ditemukan dari EXIF foto. Periksa dan konfirmasi lokasi sebelum mengirim.',
        );
      }
    } on PlatformException {
      if (mounted) {
        _message('Akses kamera atau galeri gagal. Periksa izin aplikasi.');
      }
    } catch (_) {
      if (mounted) {
        _message('Gagal membaca atau memperkecil foto. Pilih foto lain.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _retakeCameraGps() async {
    if (_busy) return;
    if (_hasCoordinates) {
      final proceed = await _confirmAtLocationDialog(
        context,
        title: 'Ambil Ulang GPS Kamera?',
        message: 'Gunakan opsi ini hanya jika Anda masih berada tepat di lokasi kerusakan jalan yang difoto.',
        confirmLabel: 'Ambil Ulang GPS',
      );
      if (proceed != true || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      final result = await _capture.captureCurrentLocation();
      if (!mounted) return;
      final loc = result.location;
      if (loc == null) {
        final msg = result.warning ?? 'Lokasi belum diperoleh.';
        setState(() => _locationNotice = msg);
        _message('$msg Foto tetap dapat disimpan sebagai draft.');
        return;
      }
      setState(() {
        _gpsSource = ReportGpsSource.camera;
        _latitude = loc.latitude;
        _longitude = loc.longitude;
        _accuracy = normalizeGpsAccuracy(loc.accuracy);
        // Koordinat berubah -> reset konfirmasi lokasi.
        _locationConfirmed = false;
        _locationNotice = null;
      });
      _message('Koordinat GPS diperbarui. Silakan konfirmasi lokasi.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _useCurrentDeviceGpsForGallery() async {
    if (_busy) return;
    final proceed = await _confirmAtLocationDialog(
      context,
      title: 'Gunakan GPS Perangkat Terkini?',
      message: 'Pastikan Anda saat ini masih berada tepat di lokasi kerusakan jalan pada foto galeri ini.',
      confirmLabel: 'Ya, Saya di Lokasi',
    );
    if (proceed != true || !mounted) return;

    setState(() => _busy = true);
    try {
      final result = await _capture.captureCurrentLocation();
      if (!mounted) return;
      final loc = result.location;
      if (loc == null) {
        final msg = result.warning ?? 'Lokasi perangkat belum diperoleh.';
        setState(() => _locationNotice = msg);
        _message(msg);
        return;
      }
      setState(() {
        _gpsSource = ReportGpsSource.deviceGps;
        _latitude = loc.latitude;
        _longitude = loc.longitude;
        _accuracy = normalizeGpsAccuracy(loc.accuracy);
        _locationConfirmed = false;
        _locationNotice = 'Koordinat diambil dari GPS perangkat terkini. Periksa dan konfirmasi lokasi.';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openLocationPicker() async {
    if (_busy || _isCameraPhoto) return;
    final picked = await Navigator.push<PickedLocationResult>(
      context,
      MaterialPageRoute<PickedLocationResult>(
        builder: (_) => ReportLocationPickerScreen(
          initialLatitude: _latitude,
          initialLongitude: _longitude,
          initialGpsSource: _gpsSource.isEmpty ? null : _gpsSource,
          initialAccuracy: _accuracy,
          onRequestCurrentGps: _capture.captureCurrentLocation,
          tileProvider: widget.tileProvider,
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _latitude = picked.latitude;
      _longitude = picked.longitude;
      _gpsSource = picked.gpsSource;
      _accuracy = accuracyForGpsSource(picked.gpsSource, picked.gpsAccuracy);
      _locationConfirmed = picked.confirmed;
      _locationNotice = null;
    });
  }

  void _confirmCurrentLocation() {
    if (!_hasCoordinates) {
      _message('Tentukan koordinat lokasi terlebih dahulu sebelum konfirmasi.');
      return;
    }
    setState(() {
      _locationConfirmed = true;
      _locationNotice = null;
    });
    _message('Titik lokasi dikonfirmasi.');
  }

  Future<void> _saveDraftDirectly() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _service.save(
        editing: _editing,
        existingPath: _imageFile?.path,
        newPhoto: _imageBytes,
        source: _gpsSource.isEmpty ? null : _gpsSource,
        photoSource: _photoSource,
        locationConfirmed: _locationConfirmed,
        latitude: _latitude?.toString() ?? '',
        longitude: _longitude?.toString() ?? '',
        accuracy: _accuracy,
        category: _editing?.content.category,
        severity: _editing?.content.severity,
        description: _editing?.content.description ?? '',
        send: false,
      );
      if (!mounted) return;
      _message('Laporan tersimpan di perangkat.');
      if (widget.initialReport == null) {
        _load(null);
      } else {
        Navigator.pop(context, false);
      }
    } catch (error) {
      if (mounted) _message(_formError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    if (widget.initialReport != null) _load(widget.initialReport);
  }

  void _load(Report? report) {
    final data = report?.content;
    final hasPhoto = data?.photoLocalPath != null;
    final inferredPhotoSource =
        data?.photoSource ??
        (data?.gpsSource == ReportGpsSource.camera
            ? ReportPhotoSource.camera
            : (hasPhoto || data?.gpsSource != null
                  ? ReportPhotoSource.gallery
                  : null));
    final hasCoords = hasValidCoordinates(data?.latitude, data?.longitude);
    setState(() {
      _editing = report;
      _imageBytes = null;
      _imageFile = data?.photoLocalPath == null
          ? null
          : File(data!.photoLocalPath!);
      _latitude = data?.latitude;
      _longitude = data?.longitude;
      _accuracy = data?.gpsAccuracy;
      _gpsSource = data?.gpsSource ?? '';
      _photoSource = inferredPhotoSource;
      _locationConfirmed = data?.locationConfirmed == true && hasCoords;
      _locationNotice = null;
    });
  }

  Future<void> _chooseDraft() async {
    setState(() => _busy = true);
    try {
      final rows = (await _service.repository.getReportsByUser())
          .where(
            (r) =>
                r.syncStatus == SyncStatus.draft ||
                r.syncStatus == SyncStatus.gagalTerkirim,
          )
          .toList();
      if (!mounted) return;
      if (rows.isEmpty) {
        _message('Belum ada laporan yang dapat diedit.');
        return;
      }
      setState(() => _busy = false);
      final selected = await showModalBottomSheet<Report>(
        context: context,
        builder: (ctx) => SafeArea(
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: rows.length,
            itemBuilder: (_, i) => ListTile(
              title: Text(
                rows[i].content.description ??
                    rows[i].content.category ??
                    'Draft tanpa judul',
              ),
              subtitle: Text(
                '${rows[i].syncStatus.databaseValue} · ${rows[i].updatedAt.toLocal()}',
              ),
              onTap: () => Navigator.pop(ctx, rows[i]),
            ),
          ),
        ),
      );
      if (mounted && selected != null) _load(selected);
    } catch (error) {
      if (mounted) _message(_formError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    final report = _editing!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Hapus laporan ini?'),
        content: const Text('Laporan dan salinan foto lokal akan dihapus.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Hapus'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _busy = true);
    try {
      final deleted = await _service.repository.deleteReport(report.reportId);
      if (!mounted) return;
      if (deleted && widget.initialReport != null) {
        Navigator.pop(context, true);
        return;
      }
      _load(null);
      _message(
        deleted
            ? 'Laporan dihapus.'
            : 'Laporan terkunci atau tidak tersedia untuk akun ini.',
      );
    } catch (error) {
      if (mounted) _message(_formError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showPickerOptions(BuildContext context) {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      backgroundColor: AppColors.surface,
      builder: (BuildContext ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: const Color(0xFFE2E8F0),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                const Text(
                  'Pilih Sumber Foto',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Ambil foto langsung atau pilih dari galeri',
                  style: TextStyle(fontSize: 13, color: AppColors.textMuted),
                ),
                const SizedBox(height: 20),
                _PickerOption(
                  icon: Icons.camera_alt_rounded,
                  iconColor: AppColors.primary,
                  iconBg: const Color(0xFFEFF6FF),
                  title: 'Ambil dari Kamera',
                  subtitle: 'GPS otomatis terkunci di lokasi',
                  onTap: () {
                    Navigator.pop(ctx);
                    _getImage(ImageSource.camera);
                  },
                ),
                const SizedBox(height: 12),
                _PickerOption(
                  icon: Icons.photo_library_rounded,
                  iconColor: AppColors.success,
                  iconBg: const Color(0xFFECFDF5),
                  title: 'Pilih dari Galeri',
                  subtitle: 'Baca lokasi EXIF atau pilih titik di peta',
                  onTap: () {
                    Navigator.pop(ctx);
                    _getImage(ImageSource.gallery);
                  },
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }

  // --- NAVIGASI KE FORM DETAIL ---
  Future<void> _validateAndNext() async {
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => _DetailLaporanForm(
          service: _service,
          capture: _capture,
          tileProvider: widget.tileProvider,
          editing: _editing,
          imageFile: _imageFile,
          imageBytes: _imageBytes,
          latitude: _latitude,
          longitude: _longitude,
          gpsSource: _gpsSource,
          photoSource: _photoSource,
          locationConfirmed: _locationConfirmed,
          accuracy: _accuracy,
          locationNotice: _locationNotice,
        ),
      ),
    );
    if (saved != true || !mounted) return;
    if (widget.initialReport == null) {
      _load(null);
    } else {
      Navigator.pop(context, false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Module label
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: const Color(0xFFEFF6FF),
              borderRadius: BorderRadius.circular(20),
            ),
            child: const Text(
              '📸 OFFLINE GEO-TAGGING',
              style: TextStyle(
                color: AppColors.primary,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.5,
              ),
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'Bukti Foto & Titik GPS',
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              color: AppColors.text,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Ketuk kotak di bawah untuk mengambil foto kerusakan jalan.',
            style: TextStyle(color: AppColors.textMuted, fontSize: 13),
          ),
          const SizedBox(height: 20),

          if (_busy) const LinearProgressIndicator(),
          if (_editing == null)
            TextButton.icon(
              onPressed: _busy ? null : _chooseDraft,
              icon: const Icon(Icons.edit_note),
              label: const Text('Buka laporan untuk diedit'),
            )
          else ...[
            Text(
              'Mengedit: ${_editing!.content.description ?? _editing!.reportId}',
            ),
            Wrap(
              children: [
                TextButton(
                  onPressed: _busy
                      ? null
                      : () {
                          if (widget.initialReport == null) {
                            _load(null);
                          } else {
                            Navigator.pop(context);
                          }
                        },
                  child: const Text('Batal edit'),
                ),
                TextButton(
                  onPressed: _busy ? null : _delete,
                  child: const Text('Hapus laporan'),
                ),
              ],
            ),
          ],
          // Photo picker area
          GestureDetector(
            onTap: _busy ? null : () => _showPickerOptions(context),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: double.infinity,
              height: 220,
              decoration: BoxDecoration(
                color: _hasPhoto
                    ? Colors.transparent
                    : const Color(0xFFEFF6FF).withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: _hasPhoto
                      ? AppColors.primary
                      : AppColors.primary.withValues(alpha: 0.3),
                  width: 2,
                ),
              ),
              child: _hasPhoto
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (_imageBytes != null)
                            Image.memory(_imageBytes!, fit: BoxFit.cover)
                          else if (_imageFile != null)
                            Image.file(
                              _imageFile!,
                              errorBuilder: (_, error, stack) => const Text(
                                'Foto tidak ditemukan. Pilih foto pengganti.',
                              ),
                              fit: BoxFit.cover,
                            ),
                          const DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.bottomCenter,
                                end: Alignment.center,
                                colors: [Color(0x66000000), Color(0x00000000)],
                              ),
                            ),
                          ),
                          Positioned(
                            bottom: 10,
                            left: 12,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0x80000000),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.check_circle,
                                    size: 12,
                                    color: Colors.white,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    _photoSource == null
                                        ? 'Foto terpilih'
                                        : 'Foto ${ReportPhotoSource.label(_photoSource)}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  : Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: const BoxDecoration(
                            color: Color(0xFFDBEAFE),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.add_a_photo_rounded,
                            size: 32,
                            color: AppColors.primary,
                          ),
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          'Ambil / Pilih Foto',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            color: AppColors.primary,
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          'Kamera atau Galeri',
                          style: TextStyle(
                            color: AppColors.textMuted,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
            ),
          ),

          // Location Info Card
          if (_hasPhoto || _hasCoordinates) ...[
            const SizedBox(height: 16),
            _LocationInfoCard(
              photoSource: _photoSource,
              gpsSource: _gpsSource.isEmpty ? null : _gpsSource,
              latitude: _latitude,
              longitude: _longitude,
              accuracy: _accuracy,
              locationConfirmed: _locationConfirmed,
              isCameraPhoto: _isCameraPhoto,
              busy: _busy,
              notice: _locationNotice,
              tileProvider: widget.tileProvider,
              onRetakeCameraGps: _isCameraPhoto ? _retakeCameraGps : null,
              onOpenMapPicker: _isCameraPhoto ? null : _openLocationPicker,
              onUseCurrentGps: _isCameraPhoto
                  ? null
                  : _useCurrentDeviceGpsForGallery,
              onConfirmLocation: _hasCoordinates && !_locationConfirmed
                  ? _confirmCurrentLocation
                  : null,
            ),
          ],

          // Remove photo button
          if (_hasPhoto) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _busy
                    ? null
                    : () {
                        setState(() {
                          _imageBytes = null;
                          _imageFile = null;
                          _photoSource = null;
                          _accuracy = null;
                          _latitude = null;
                          _longitude = null;
                          _gpsSource = '';
                          _locationConfirmed = false;
                          _locationNotice = null;
                        });
                      },
                icon: const Icon(
                  Icons.delete_outline,
                  color: AppColors.danger,
                  size: 16,
                ),
                label: const Text(
                  'Hapus Foto',
                  style: TextStyle(
                    color: AppColors.danger,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],

          const SizedBox(height: 24),

          // Next button
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _busy ? null : _validateAndNext,
              icon: const Icon(Icons.arrow_forward_rounded, size: 18),
              label: const Text('Selanjutnya (Isi Detail Laporan)'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                padding: const EdgeInsets.symmetric(vertical: 16),
                textStyle: const TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
          ),
          if (_hasPhoto || _hasCoordinates) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _busy ? null : _saveDraftDirectly,
                icon: const Icon(Icons.save_outlined, size: 18),
                label: Text(
                  _editing == null ? 'Simpan Draft' : 'Simpan perubahan',
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.primary,
                  side: const BorderSide(color: AppColors.primary),
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  textStyle: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ==========================================
// KARTU RINGKASAN & AKSI LOKASI (ASPAL THEME)
// ==========================================
class _LocationInfoCard extends StatelessWidget {
  const _LocationInfoCard({
    required this.photoSource,
    required this.gpsSource,
    required this.latitude,
    required this.longitude,
    required this.accuracy,
    required this.locationConfirmed,
    required this.isCameraPhoto,
    required this.busy,
    this.notice,
    this.tileProvider,
    this.onRetakeCameraGps,
    this.onOpenMapPicker,
    this.onUseCurrentGps,
    this.onConfirmLocation,
    this.extraChild,
  });

  final String? photoSource;
  final String? gpsSource;
  final double? latitude;
  final double? longitude;
  final double? accuracy;
  final bool locationConfirmed;
  final bool isCameraPhoto;
  final bool busy;
  final String? notice;
  final TileProvider? tileProvider;
  final VoidCallback? onRetakeCameraGps;
  final VoidCallback? onOpenMapPicker;
  final VoidCallback? onUseCurrentGps;
  final VoidCallback? onConfirmLocation;
  final Widget? extraChild;

  @override
  Widget build(BuildContext context) {
    final hasCoords = hasValidCoordinates(latitude, longitude);
    final cardBg = locationConfirmed
        ? const Color(0xFFF0FDF4)
        : (isCameraPhoto ? const Color(0xFFEFF6FF) : const Color(0xFFFFF7ED));
    final cardBorder = locationConfirmed
        ? const Color(0xFFBBF7D0)
        : (isCameraPhoto ? const Color(0xFFBFDBFE) : const Color(0xFFFED7AA));
    final titleColor = locationConfirmed
        ? AppColors.successText
        : (isCameraPhoto ? AppColors.primary : AppColors.accent);

    final statusLabel = locationConfirmed
        ? 'Lokasi Terkonfirmasi'
        : (hasCoords ? 'Perlu Konfirmasi' : 'Lokasi Belum Lengkap');
    final statusBg = locationConfirmed
        ? AppColors.successBg
        : (hasCoords ? AppColors.warningBg : AppColors.surfaceDim);
    final statusFg = locationConfirmed
        ? AppColors.successText
        : (hasCoords ? AppColors.warningText : AppColors.textMuted);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                locationConfirmed
                    ? Icons.verified_rounded
                    : Icons.location_on_rounded,
                color: titleColor,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isCameraPhoto
                      ? (hasCoords
                            ? 'Koordinat GPS Terkunci (Kamera)'
                            : 'GPS Kamera Belum Tersedia')
                      : 'Lokasi Laporan (${ReportPhotoSource.label(photoSource ?? ReportPhotoSource.gallery)})',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                    color: titleColor,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: statusBg,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  statusLabel,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: statusFg,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (busy)
            const Row(
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.primary,
                  ),
                ),
                SizedBox(width: 10),
                Text(
                  'Membaca titik satelit GPS...',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                ),
              ],
            )
          else ...[
            Text(
              'Sumber lokasi : ${ReportGpsSource.label(gpsSource)}',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppColors.text,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              'Latitude      : ${hasCoords ? latitude!.toStringAsFixed(6) : "—"}',
              style: const TextStyle(fontSize: 12, color: AppColors.text),
            ),
            const SizedBox(height: 2),
            Text(
              'Longitude     : ${hasCoords ? longitude!.toStringAsFixed(6) : "—"}',
              style: const TextStyle(fontSize: 12, color: AppColors.text),
            ),
            if (accuracy != null) ...[
              const SizedBox(height: 2),
              Text(
                'Akurasi GPS   : ${accuracy!.toStringAsFixed(1)} m',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.textMuted,
                ),
              ),
            ],
            if (notice != null && notice!.trim().isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                notice!,
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.warningText,
                ),
              ),
            ],
            if (hasCoords) ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: ReportLocationMap(
                  latitude: latitude,
                  longitude: longitude,
                  tileProvider: tileProvider,
                  height: 140,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (onOpenMapPicker != null)
                  OutlinedButton.icon(
                    onPressed: busy ? null : onOpenMapPicker,
                    icon: const Icon(Icons.map_outlined, size: 16),
                    label: Text(
                      hasCoords ? 'Ubah Titik Lokasi' : 'Pilih Titik Lokasi',
                    ),
                  ),
                if (onRetakeCameraGps != null)
                  OutlinedButton.icon(
                    onPressed: busy ? null : onRetakeCameraGps,
                    icon: const Icon(Icons.my_location_rounded, size: 16),
                    label: const Text('Ambil Ulang GPS'),
                  ),
                if (onUseCurrentGps != null)
                  OutlinedButton.icon(
                    onPressed: busy ? null : onUseCurrentGps,
                    icon: const Icon(Icons.gps_fixed_rounded, size: 16),
                    label: const Text('Gunakan GPS Terkini'),
                  ),
                if (onConfirmLocation != null)
                  FilledButton.icon(
                    onPressed: busy ? null : onConfirmLocation,
                    icon: const Icon(Icons.check_circle_outline, size: 16),
                    label: const Text('Konfirmasi Lokasi'),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.primary,
                    ),
                  ),
              ],
            ),
            if (extraChild != null) ...[const SizedBox(height: 8), extraChild!],
          ],
        ],
      ),
    );
  }
}

Future<bool?> _confirmAtLocationDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
}) => showDialog<bool>(
  context: context,
  builder: (ctx) => AlertDialog(
    title: Text(title),
    content: Text(message),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(ctx, false),
        child: const Text('Batal'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(ctx, true),
        style: FilledButton.styleFrom(backgroundColor: AppColors.primary),
        child: Text(confirmLabel),
      ),
    ],
  ),
);

// ==========================================
// PICKER OPTION TILE (BOTTOM SHEET)
// ==========================================
class _PickerOption extends StatelessWidget {
  const _PickerOption({
    required this.icon,
    required this.iconColor,
    required this.iconBg,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final Color iconBg;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: iconBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: iconColor, size: 22),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                        color: AppColors.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.chevron_right,
                size: 18,
                color: AppColors.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ==========================================
// HALAMAN DETAIL LAPORAN / FORM DRAFT (FR-03, FR-04, FR-05, I3-D)
// ==========================================
class _DetailLaporanForm extends StatefulWidget {
  final File? imageFile;
  final Uint8List? imageBytes;
  final ReportFormService service;
  final ReportCapture capture;
  final TileProvider? tileProvider;
  final Report? editing;
  final double? accuracy;
  final double? latitude;
  final double? longitude;
  final String gpsSource;
  final String? photoSource;
  final bool locationConfirmed;
  final String? locationNotice;

  const _DetailLaporanForm({
    this.imageFile,
    this.imageBytes,
    required this.service,
    required this.capture,
    this.tileProvider,
    this.editing,
    this.accuracy,
    this.latitude,
    this.longitude,
    required this.gpsSource,
    this.photoSource,
    this.locationConfirmed = false,
    this.locationNotice,
  });

  @override
  State<_DetailLaporanForm> createState() => _DetailLaporanFormState();
}

class _DetailLaporanFormState extends State<_DetailLaporanForm> {
  final _formKey = GlobalKey<FormState>();
  final _descController = TextEditingController();
  final _latController = TextEditingController();
  final _longController = TextEditingController();

  String? _category;
  String? _severity;
  double? _latitude;
  double? _longitude;
  double? _accuracy;
  late String _gpsSource;
  String? _photoSource;
  late bool _locationConfirmed;
  String? _locationNotice;
  bool _showManualCoords = false;
  bool _locatingGps = false;
  bool _isSaving = false;

  bool get _isCameraPhoto =>
      _photoSource == ReportPhotoSource.camera ||
      (_photoSource == null && _gpsSource == ReportGpsSource.camera);

  bool get _hasValidCoords => hasValidCoordinates(_latitude, _longitude);

  @override
  void initState() {
    super.initState();
    final content = widget.editing?.content;
    _descController.text = content?.description ?? '';
    _category = content?.category;
    _severity = content?.severity;
    _latitude = widget.latitude;
    _longitude = widget.longitude;
    _gpsSource = widget.gpsSource;
    _photoSource = widget.photoSource;
    _accuracy = accuracyForGpsSource(_gpsSource, widget.accuracy);
    _locationConfirmed =
        widget.locationConfirmed && hasValidCoordinates(_latitude, _longitude);
    _locationNotice = widget.locationNotice;
    if (_latitude != null) _latController.text = _latitude!.toString();
    if (_longitude != null) _longController.text = _longitude!.toString();
  }

  @override
  void dispose() {
    _descController.dispose();
    _latController.dispose();
    _longController.dispose();
    super.dispose();
  }

  void _message(String text) {
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  void _onManualCoordinateChanged() {
    final parsedLat = double.tryParse(_latController.text.trim());
    final parsedLng = double.tryParse(_longController.text.trim());
    setState(() {
      _latitude = parsedLat;
      _longitude = parsedLng;
      _gpsSource = ReportGpsSource.manual;
      _accuracy = null;
      // Setiap perubahan koordinat wajib mereset konfirmasi lokasi.
      _locationConfirmed = false;
      _locationNotice = null;
    });
  }

  Future<void> _openLocationPicker() async {
    if (_isSaving || _locatingGps || _isCameraPhoto) return;
    final picked = await Navigator.push<PickedLocationResult>(
      context,
      MaterialPageRoute<PickedLocationResult>(
        builder: (_) => ReportLocationPickerScreen(
          initialLatitude: _hasValidCoords ? _latitude : null,
          initialLongitude: _hasValidCoords ? _longitude : null,
          initialGpsSource: _gpsSource.isEmpty ? null : _gpsSource,
          initialAccuracy: _accuracy,
          onRequestCurrentGps: widget.capture.captureCurrentLocation,
          tileProvider: widget.tileProvider,
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _latitude = picked.latitude;
      _longitude = picked.longitude;
      _gpsSource = picked.gpsSource;
      _accuracy = accuracyForGpsSource(picked.gpsSource, picked.gpsAccuracy);
      _locationConfirmed = picked.confirmed;
      _locationNotice = null;
      _latController.text = picked.latitude.toString();
      _longController.text = picked.longitude.toString();
    });
  }

  Future<void> _retakeCameraGps() async {
    if (_isSaving || _locatingGps) return;
    if (_hasValidCoords) {
      final proceed = await _confirmAtLocationDialog(
        context,
        title: 'Ambil Ulang GPS Kamera?',
        message: 'Gunakan opsi ini hanya jika Anda masih berada tepat di lokasi kerusakan jalan yang difoto.',
        confirmLabel: 'Ambil Ulang GPS',
      );
      if (proceed != true || !mounted) return;
    }
    setState(() => _locatingGps = true);
    try {
      final result = await widget.capture.captureCurrentLocation();
      if (!mounted) return;
      final loc = result.location;
      if (loc == null) {
        final msg = result.warning ?? 'Lokasi belum diperoleh.';
        setState(() => _locationNotice = msg);
        _message('$msg Laporan tetap dapat disimpan sebagai draft.');
        return;
      }
      setState(() {
        _latitude = loc.latitude;
        _longitude = loc.longitude;
        _gpsSource = ReportGpsSource.camera;
        _accuracy = normalizeGpsAccuracy(loc.accuracy);
        _locationConfirmed = false;
        _locationNotice = null;
        _latController.text = loc.latitude.toString();
        _longController.text = loc.longitude.toString();
      });
      _message('Koordinat GPS diperbarui. Silakan konfirmasi lokasi.');
    } finally {
      if (mounted) setState(() => _locatingGps = false);
    }
  }

  Future<void> _useCurrentDeviceGps() async {
    if (_isSaving || _locatingGps) return;
    final proceed = await _confirmAtLocationDialog(
      context,
      title: 'Gunakan GPS Perangkat Terkini?',
      message: 'Pastikan Anda saat ini masih berada tepat di lokasi kerusakan jalan pada foto ini.',
      confirmLabel: 'Ya, Saya di Lokasi',
    );
    if (proceed != true || !mounted) return;

    setState(() => _locatingGps = true);
    try {
      final result = await widget.capture.captureCurrentLocation();
      if (!mounted) return;
      final loc = result.location;
      if (loc == null) {
        final msg = result.warning ?? 'Lokasi perangkat belum diperoleh.';
        setState(() => _locationNotice = msg);
        _message(msg);
        return;
      }
      setState(() {
        _latitude = loc.latitude;
        _longitude = loc.longitude;
        _gpsSource = ReportGpsSource.deviceGps;
        _accuracy = normalizeGpsAccuracy(loc.accuracy);
        _locationConfirmed = false;
        _locationNotice = 'Koordinat diambil dari GPS perangkat terkini. Periksa dan konfirmasi lokasi.';
        _latController.text = loc.latitude.toString();
        _longController.text = loc.longitude.toString();
      });
    } finally {
      if (mounted) setState(() => _locatingGps = false);
    }
  }

  void _confirmLocation() {
    try {
      final lat = _isCameraPhoto
          ? _latitude
          : parseCoordinate(_latController.text, 90, 'Latitude');
      final lng = _isCameraPhoto
          ? _longitude
          : parseCoordinate(_longController.text, 180, 'Longitude');
      if (!hasValidCoordinates(lat, lng)) {
        _message('Lengkapi koordinat lokasi yang valid sebelum konfirmasi.');
        return;
      }
      setState(() {
        _latitude = lat;
        _longitude = lng;
        if (_gpsSource.isEmpty) _gpsSource = ReportGpsSource.manual;
        _accuracy = accuracyForGpsSource(_gpsSource, _accuracy);
        _locationConfirmed = true;
        _locationNotice = null;
      });
      _message('Titik lokasi dikonfirmasi.');
    } on FormatException catch (e) {
      _message(e.message);
    }
  }

  Future<void> _saveDraft({bool sendToQueue = false}) async {
    if (_isSaving) return;
    setState(() => _isSaving = true);
    try {
      await widget.service.save(
        editing: widget.editing,
        existingPath: widget.imageFile?.path,
        newPhoto: widget.imageBytes,
        source: _gpsSource.isEmpty ? null : _gpsSource,
        photoSource: _photoSource,
        locationConfirmed: _locationConfirmed,
        latitude: _isCameraPhoto
            ? (_latitude?.toString() ?? '')
            : _latController.text,
        longitude: _isCameraPhoto
            ? (_longitude?.toString() ?? '')
            : _longController.text,
        accuracy: _accuracy,
        category: _category,
        severity: _severity,
        description: _descController.text,
        send: sendToQueue,
      );
      if (!mounted) return;
      _message(
        sendToQueue
            ? 'Laporan masuk antrean (Menunggu Sinyal).'
            : 'Laporan tersimpan di perangkat.',
      );
      Navigator.pop(context, true);
    } catch (error) {
      if (mounted) {
        _message(_formError(error));
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final canConfirmCoords =
        _hasValidCoords ||
        (!_isCameraPhoto &&
            _latController.text.trim().isNotEmpty &&
            _longController.text.trim().isNotEmpty);

    return PopScope(
      canPop: !_isSaving,
      child: Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(
          title: const Text(
            'Detail Laporan',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          backgroundColor: AppColors.surface,
          foregroundColor: AppColors.text,
          elevation: 0,
          surfaceTintColor: Colors.transparent,
        ),
        body: Form(
          key: _formKey,
          autovalidateMode: AutovalidateMode.onUserInteraction,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Module label
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFECFDF5),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Text(
                    '📋 FORM DETAIL & DRAFT',
                    style: TextStyle(
                      color: Color(0xFF059669),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Konfirmasi Data Laporan',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text,
                  ),
                ),
                const SizedBox(height: 16),

                // Thumbnail foto
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: widget.imageBytes != null
                      ? Image.memory(
                          widget.imageBytes!,
                          width: double.infinity,
                          height: 160,
                          fit: BoxFit.cover,
                        )
                      : widget.imageFile != null
                      ? Image.file(
                          widget.imageFile!,
                          errorBuilder: (_, error, stack) => const Text(
                            'Foto tidak ditemukan. Pilih foto pengganti.',
                          ),
                          width: double.infinity,
                          height: 160,
                          fit: BoxFit.cover,
                        )
                      : Container(
                          width: double.infinity,
                          height: 160,
                          color: AppColors.surfaceDim,
                          child: const Icon(
                            Icons.image,
                            size: 48,
                            color: AppColors.textMuted,
                          ),
                        ),
                ),
                const SizedBox(height: 16),

                // Kartu Data Spasial & Konfirmasi Lokasi
                _LocationInfoCard(
                  photoSource: _photoSource,
                  gpsSource: _gpsSource.isEmpty ? null : _gpsSource,
                  latitude: _latitude,
                  longitude: _longitude,
                  accuracy: _accuracy,
                  locationConfirmed: _locationConfirmed,
                  isCameraPhoto: _isCameraPhoto,
                  busy: _locatingGps,
                  notice: _locationNotice,
                  tileProvider: widget.tileProvider,
                  onRetakeCameraGps: _isCameraPhoto ? _retakeCameraGps : null,
                  onOpenMapPicker: _isCameraPhoto ? null : _openLocationPicker,
                  onUseCurrentGps: _isCameraPhoto ? null : _useCurrentDeviceGps,
                  onConfirmLocation: canConfirmCoords && !_locationConfirmed
                      ? _confirmLocation
                      : null,
                  extraChild: _isCameraPhoto
                      ? const Text(
                          'GPS kamera dikunci otomatis (FR-05). Ambil ulang GPS hanya jika Anda masih berada di lokasi kerusakan.',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.textMuted,
                          ),
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            TextButton.icon(
                              onPressed: _isSaving
                                  ? null
                                  : () => setState(
                                      () => _showManualCoords =
                                          !_showManualCoords,
                                    ),
                              style: TextButton.styleFrom(
                                padding: EdgeInsets.zero,
                                visualDensity: VisualDensity.compact,
                              ),
                              icon: Icon(
                                _showManualCoords
                                    ? Icons.keyboard_arrow_up
                                    : Icons.edit_location_alt_outlined,
                                size: 16,
                              ),
                              label: const Text(
                                'Input Koordinat Manual (Alternatif)',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                            if (_showManualCoords) ...[
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextFormField(
                                      key: const ValueKey('detail-manual-lat'),
                                      controller: _latController,
                                      enabled: !_isSaving,
                                      onChanged: (_) =>
                                          _onManualCoordinateChanged(),
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                            decimal: true,
                                            signed: true,
                                          ),
                                      decoration: _inputDecoration('Latitude'),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: TextFormField(
                                      key: const ValueKey('detail-manual-lng'),
                                      controller: _longController,
                                      enabled: !_isSaving,
                                      onChanged: (_) =>
                                          _onManualCoordinateChanged(),
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                            decimal: true,
                                            signed: true,
                                          ),
                                      decoration: _inputDecoration('Longitude'),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                ),
                const SizedBox(height: 20),

                const _FormLabel('KATEGORI KERUSAKAN'),
                DropdownButtonFormField<String>(
                  initialValue: _category,
                  decoration: _inputDecoration('Pilih kategori'),
                  items: [
                    for (final c in {...kCategories, ?_category})
                      DropdownMenuItem(value: c, child: Text(c)),
                  ],
                  onChanged: _isSaving
                      ? null
                      : (v) => setState(() => _category = v!),
                ),
                const SizedBox(height: 16),

                // Keparahan
                const _FormLabel('TINGKAT KEPARAHAN'),
                DropdownButtonFormField<String>(
                  initialValue: _severity,
                  decoration: _inputDecoration('Pilih tingkat'),
                  items: [
                    for (final level in {...kSeverityLabels, ?_severity})
                      DropdownMenuItem(value: level, child: Text(level)),
                  ],
                  onChanged: _isSaving
                      ? null
                      : (v) => setState(() => _severity = v!),
                ),
                const SizedBox(height: 16),

                // Deskripsi (tetap TextFormField terakhir pada form)
                const _FormLabel('DESKRIPSI LAPORAN'),
                TextFormField(
                  controller: _descController,
                  enabled: !_isSaving,
                  maxLines: 3,
                  maxLength: 300,
                  decoration: _inputDecoration(
                    'Deskripsikan kondisi kerusakan jalan...',
                  ),
                ),
                const SizedBox(height: 24),

                // Action buttons
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _isSaving
                            ? null
                            : () => _saveDraft(sendToQueue: false),
                        icon: const Icon(Icons.save_outlined, size: 16),
                        label: Text(
                          widget.editing == null
                              ? 'Simpan Draft'
                              : 'Simpan perubahan',
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.primary,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          side: const BorderSide(color: AppColors.primary),
                          textStyle: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 14,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed:
                            _isSaving ||
                                widget.editing?.syncStatus ==
                                    SyncStatus.gagalTerkirim
                            ? null
                            : () => _saveDraft(sendToQueue: true),
                        icon: _isSaving
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.send_rounded, size: 16),
                        label: Text(_isSaving ? 'Menyimpan...' : 'Kirim'),
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          textStyle: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 14,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  InputDecoration _inputDecoration(String hint) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(color: AppColors.textMuted, fontSize: 13),
      filled: true,
      fillColor: AppColors.surface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: AppColors.primary),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: AppColors.danger),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: AppColors.danger),
      ),
    );
  }
}

class _FormLabel extends StatelessWidget {
  const _FormLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: AppColors.textMuted,
        ),
      ),
    );
  }
}

String _formError(Object error) {
  if (error is FormatException) return error.message;
  if (error is StateError && error.message == 'Tidak ada sesi aktif') {
    return 'Sesi berakhir. Silakan masuk kembali.';
  }
  if (error is StateError && error.message.startsWith('Laporan terkunci')) {
    return error.message;
  }
  if (error is FileSystemException) {
    return 'Foto tidak tersedia. Periksa penyimpanan atau pilih foto kembali.';
  }
  return 'Penyimpanan laporan tidak tersedia. Coba kembali pada perangkat yang didukung.';
}
