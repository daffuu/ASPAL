import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../../theme/app_theme.dart';
import '../data/report_capture.dart';
import '../domain/models/report.dart';
import '../domain/models/report_validation.dart';

/// Hasil pemilihan dan konfirmasi titik lokasi dari pemilih peta interaktif.
class PickedLocationResult {
  const PickedLocationResult({
    required this.latitude,
    required this.longitude,
    required this.gpsSource,
    required this.confirmed,
    this.gpsAccuracy,
  });

  final double latitude;
  final double longitude;
  final String gpsSource;
  final double? gpsAccuracy;
  final bool confirmed;
}

class ReportLocationMap extends StatelessWidget {
  const ReportLocationMap({
    super.key,
    required this.latitude,
    required this.longitude,
    this.tileProvider,
    this.height = 180,
  });
  final double? latitude;
  final double? longitude;
  final TileProvider? tileProvider;
  final double height;

  @override
  Widget build(BuildContext context) {
    final lat = latitude;
    final lon = longitude;
    if (!hasValidCoordinates(lat, lon)) {
      return const Text('Lokasi belum ditentukan');
    }
    final point = LatLng(lat!, lon!);
    return SizedBox(
      height: height,
      child: _MarkerMap(
        key: ValueKey(point),
        point: point,
        provider: tileProvider,
      ),
    );
  }
}

class _MarkerMap extends StatefulWidget {
  const _MarkerMap({super.key, required this.point, this.provider});
  final LatLng point;
  final TileProvider? provider;
  @override
  State<_MarkerMap> createState() => _MarkerMapState();
}

class _MarkerMapState extends State<_MarkerMap> {
  late final _tiles = widget.provider ?? NetworkTileProvider();
  bool _unavailable = false;

  @override
  Widget build(BuildContext context) {
    if (_unavailable) {
      return Center(
        child: Text(
          'Peta dasar tidak tersedia.\n'
          'Koordinat: ${widget.point.latitude}, ${widget.point.longitude}',
          textAlign: TextAlign.center,
        ),
      );
    }
    return FlutterMap(
      options: MapOptions(
        initialCenter: widget.point,
        initialZoom: 15,
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.none,
        ),
      ),
      children: [
        TileLayer(
          urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
          userAgentPackageName: 'com.example.aspal',
          panBuffer: 0,
          tileProvider: _tiles,
          errorTileCallback: (_, error, stack) {
            scheduleMicrotask(() {
              if (mounted && !_unavailable) setState(() => _unavailable = true);
            });
          },
        ),
        MarkerLayer(
          markers: [
            Marker(
              point: widget.point,
              alignment: Alignment.topCenter,
              child: const Icon(
                Icons.location_on,
                color: Colors.red,
                size: 30,
                semanticLabel: 'Lokasi laporan',
              ),
            ),
          ],
        ),
        const SimpleAttributionWidget(
          source: Text('OpenStreetMap contributors'),
        ),
      ],
    );
  }
}

/// Layar pemilihan titik lokasi interaktif berbasis OpenStreetMap (I3-D).
///
/// Marker tetap berada di tengah peta dan koordinat mengikuti pergeseran peta.
/// Menyediakan alternatif GPS terkini (dengan konfirmasi masih di lokasi),
/// input koordinat manual opsional, serta fallback saat offline.
class ReportLocationPickerScreen extends StatefulWidget {
  const ReportLocationPickerScreen({
    super.key,
    this.initialLatitude,
    this.initialLongitude,
    this.initialGpsSource,
    this.initialAccuracy,
    this.onRequestCurrentGps,
    this.tileProvider,
  });

  static const LatLng defaultCenter = LatLng(-0.9471, 100.3543);

  final double? initialLatitude;
  final double? initialLongitude;
  final String? initialGpsSource;
  final double? initialAccuracy;
  final Future<({CaptureLocation? location, String? warning})> Function()?
  onRequestCurrentGps;
  final TileProvider? tileProvider;

  @override
  State<ReportLocationPickerScreen> createState() =>
      _ReportLocationPickerScreenState();
}

class _ReportLocationPickerScreenState
    extends State<ReportLocationPickerScreen> {
  final _mapController = MapController();
  final _latController = TextEditingController();
  final _lngController = TextEditingController();
  late final TileProvider _tiles = widget.tileProvider ?? NetworkTileProvider();

  late LatLng _selectedPoint;
  late bool _hasCoordinate;
  late String _gpsSource;
  double? _accuracy;
  bool _tilesUnavailable = false;
  bool _showManualInput = false;
  bool _manualDirty = false;
  bool _locatingGps = false;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    final hasInitial = hasValidCoordinates(
      widget.initialLatitude,
      widget.initialLongitude,
    );
    _hasCoordinate = hasInitial;
    _selectedPoint = hasInitial
        ? LatLng(widget.initialLatitude!, widget.initialLongitude!)
        : ReportLocationPickerScreen.defaultCenter;
    _gpsSource = widget.initialGpsSource?.trim().isNotEmpty == true
        ? widget.initialGpsSource!.trim()
        : ReportGpsSource.manual;
    _accuracy = accuracyForGpsSource(_gpsSource, widget.initialAccuracy);
    if (hasInitial) {
      _syncManualFields(_selectedPoint);
    }
  }

  @override
  void dispose() {
    _mapController.dispose();
    _latController.dispose();
    _lngController.dispose();
    super.dispose();
  }

  void _syncManualFields(LatLng point) {
    _latController.text = point.latitude.toStringAsFixed(6);
    _lngController.text = point.longitude.toStringAsFixed(6);
    _manualDirty = false;
  }

  void _onMapPositionChanged(MapCamera camera, bool hasGesture) {
    if (!hasGesture) return;
    final moved =
        (camera.center.latitude - _selectedPoint.latitude).abs() > 1e-7 ||
        (camera.center.longitude - _selectedPoint.longitude).abs() > 1e-7;
    if (!moved && _hasCoordinate) return;
    setState(() {
      _selectedPoint = camera.center;
      _hasCoordinate = true;
      _gpsSource = ReportGpsSource.manual;
      _accuracy = null;
      _statusMessage = null;
      _syncManualFields(camera.center);
    });
  }

  void _onMapTap(TapPosition _, LatLng point) {
    final zoom = _mapController.camera.zoom;
    _mapController.move(point, zoom);
    setState(() {
      _selectedPoint = point;
      _hasCoordinate = true;
      _gpsSource = ReportGpsSource.manual;
      _accuracy = null;
      _statusMessage = null;
      _syncManualFields(point);
    });
  }

  void _zoomBy(double delta) {
    final currentZoom = _mapController.camera.zoom;
    final nextZoom = (currentZoom + delta).clamp(3.0, 19.0);
    _mapController.move(_mapController.camera.center, nextZoom);
  }

  bool _applyManualInputs({bool showFeedback = true}) {
    try {
      final lat = parseCoordinate(_latController.text, 90, 'Latitude');
      final lng = parseCoordinate(_lngController.text, 180, 'Longitude');
      if (!hasValidCoordinates(lat, lng)) {
        if (showFeedback) {
          setState(
            () => _statusMessage = 'Isi kedua nilai Latitude dan Longitude.',
          );
        }
        return false;
      }
      final point = LatLng(lat!, lng!);
      _mapController.move(point, 16);
      setState(() {
        _selectedPoint = point;
        _hasCoordinate = true;
        _gpsSource = ReportGpsSource.manual;
        _accuracy = null;
        _manualDirty = false;
        _statusMessage = null;
      });
      return true;
    } on FormatException catch (e) {
      if (showFeedback) {
        setState(() => _statusMessage = e.message);
      }
      return false;
    }
  }

  Future<void> _useCurrentDeviceGps() async {
    final requestGps = widget.onRequestCurrentGps;
    if (requestGps == null || _locatingGps) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Gunakan GPS Perangkat Terkini?'),
        content: const Text(
          'Pastikan Anda saat ini masih berada tepat di lokasi kerusakan jalan '
          'yang difoto agar koordinat laporan tetap akurat.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.primary),
            child: const Text('Ya, Saya di Lokasi'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _locatingGps = true;
      _statusMessage = null;
    });
    try {
      final result = await requestGps();
      if (!mounted) return;
      final loc = result.location;
      if (loc == null) {
        setState(
          () => _statusMessage =
              result.warning ?? 'Lokasi perangkat belum diperoleh.',
        );
        return;
      }
      final point = LatLng(loc.latitude, loc.longitude);
      _mapController.move(point, 17);
      setState(() {
        _selectedPoint = point;
        _hasCoordinate = true;
        _gpsSource = ReportGpsSource.deviceGps;
        _accuracy = normalizeGpsAccuracy(loc.accuracy);
        _statusMessage = null;
        _syncManualFields(point);
      });
    } finally {
      if (mounted) setState(() => _locatingGps = false);
    }
  }

  void _confirmAndPop() {
    if (_manualDirty) {
      if (!_applyManualInputs(showFeedback: true)) {
        if (!_showManualInput) {
          setState(() => _showManualInput = true);
        }
        return;
      }
    }
    if (!_hasCoordinate ||
        !hasValidCoordinates(
          _selectedPoint.latitude,
          _selectedPoint.longitude,
        )) {
      setState(
        () => _statusMessage = 'Geser peta untuk memilih titik, gunakan GPS terkini, atau isi koordinat manual terlebih dahulu.',
      );
      return;
    }
    Navigator.pop(
      context,
      PickedLocationResult(
        latitude: _selectedPoint.latitude,
        longitude: _selectedPoint.longitude,
        gpsSource: _gpsSource,
        gpsAccuracy: accuracyForGpsSource(_gpsSource, _accuracy),
        confirmed: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final canConfirm =
        (_hasCoordinate &&
            hasValidCoordinates(
              _selectedPoint.latitude,
              _selectedPoint.longitude,
            )) ||
        ((_showManualInput || _manualDirty) &&
            _latController.text.trim().isNotEmpty &&
            _lngController.text.trim().isNotEmpty);

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: const Text(
          'Pilih Titik Lokasi',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        backgroundColor: AppColors.surface,
        foregroundColor: AppColors.text,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final maxHeight = constraints.maxHeight;
          final maxBannerHeight = _tilesUnavailable
              ? math.min(120.0, maxHeight * 0.25)
              : 0.0;
          final minMapHeight = maxHeight >= 360 ? 120.0 : maxHeight * 0.15;
          final maxPanelHeight = math.max(
            0.0,
            maxHeight - maxBannerHeight - minMapHeight,
          );
          return Column(
            children: [
              if (_tilesUnavailable)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxBannerHeight),
                  child: Container(
                    width: double.infinity,
                    color: AppColors.warningBg,
                    child: const SingleChildScrollView(
                      padding: EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.wifi_off_rounded,
                            size: 18,
                            color: AppColors.warningText,
                          ),
                          SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Peta dasar tidak tersedia saat offline. Anda tetap dapat mengonfirmasi koordinat yang sudah diketahui, memakai GPS terkini, memasukkan koordinat manual, atau kembali untuk menyimpan draft.',
                              style: TextStyle(
                                fontSize: 12,
                                color: AppColors.warningText,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              Expanded(
                child: Stack(
                  children: [
                    FlutterMap(
                      mapController: _mapController,
                      options: MapOptions(
                        initialCenter: _selectedPoint,
                        initialZoom: _hasCoordinate ? 17 : 14,
                        interactionOptions: const InteractionOptions(
                          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                        ),
                        onPositionChanged: _onMapPositionChanged,
                        onTap: _onMapTap,
                      ),
                      children: [
                        TileLayer(
                          urlTemplate:
                              'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                          userAgentPackageName: 'com.example.aspal',
                          panBuffer: 0,
                          tileProvider: _tiles,
                          errorTileCallback: (_, error, stack) {
                            scheduleMicrotask(() {
                              if (mounted && !_tilesUnavailable) {
                                setState(() => _tilesUnavailable = true);
                              }
                            });
                          },
                        ),
                        const Align(
                          alignment: Alignment.bottomRight,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: SimpleAttributionWidget(
                              source: Text('OpenStreetMap contributors'),
                            ),
                          ),
                        ),
                      ],
                    ),
                    // Pin marker tengah yang koordinatnya mengikuti pergeseran peta
                    IgnorePointer(
                      child: Center(
                        child: Transform.translate(
                          offset: const Offset(0, -18),
                          child: const Icon(
                            Icons.location_on,
                            key: ValueKey('center-location-pin'),
                            color: AppColors.danger,
                            size: 40,
                            semanticLabel: 'Pin titik lokasi tengah',
                          ),
                        ),
                      ),
                    ),
                    // Panduan singkat di atas peta
                    Positioned(
                      top: 12,
                      left: 12,
                      right: 60,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.surface.withValues(alpha: 0.94),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: const Text(
                          'Geser atau ketuk peta agar pin tepat di titik kerusakan jalan.',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: AppColors.text,
                          ),
                        ),
                      ),
                    ),
                    // Kontrol Zoom +/-
                    Positioned(
                      right: 12,
                      top: 12,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Material(
                            color: AppColors.surface,
                            elevation: 1,
                            borderRadius: BorderRadius.circular(10),
                            child: IconButton(
                              tooltip: 'Perbesar peta',
                              icon: const Icon(Icons.add),
                              onPressed: () => _zoomBy(1),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Material(
                            color: AppColors.surface,
                            elevation: 1,
                            borderRadius: BorderRadius.circular(10),
                            child: IconButton(
                              tooltip: 'Perkecil peta',
                              icon: const Icon(Icons.remove),
                              onPressed: () => _zoomBy(-1),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              // Panel koordinat & aksi di bawah peta
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxPanelHeight),
                child: Container(
                  width: double.infinity,
                  decoration: const BoxDecoration(
                    color: AppColors.surface,
                    border: Border(top: BorderSide(color: AppColors.border)),
                  ),
                  child: SafeArea(
                    top: false,
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Icon(
                                Icons.my_location_rounded,
                                size: 16,
                                color: AppColors.primary,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _hasCoordinate
                                      ? 'Sumber: ${ReportGpsSource.label(_gpsSource)}'
                                      : 'Geser peta untuk menentukan titik lokasi',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.text,
                                  ),
                                ),
                              ),
                              if (_accuracy != null)
                                Text(
                                  '±${_accuracy!.toStringAsFixed(1)} m',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: AppColors.textMuted,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _hasCoordinate
                                ? 'Lat: ${_selectedPoint.latitude.toStringAsFixed(6)} · Long: ${_selectedPoint.longitude.toStringAsFixed(6)}'
                                : 'Koordinat belum dipilih',
                            key: const ValueKey('picker-coordinate-preview'),
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: AppColors.primary,
                            ),
                          ),
                          if (_statusMessage != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              _statusMessage!,
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.dangerText,
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              if (widget.onRequestCurrentGps != null)
                                OutlinedButton.icon(
                                  onPressed: _locatingGps
                                      ? null
                                      : _useCurrentDeviceGps,
                                  icon: _locatingGps
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : const Icon(
                                          Icons.gps_fixed_rounded,
                                          size: 16,
                                        ),
                                  label: const Text('Gunakan GPS Terkini'),
                                ),
                              TextButton.icon(
                                onPressed: () {
                                  if (_showManualInput && _manualDirty) {
                                    _applyManualInputs(showFeedback: false);
                                  }
                                  setState(() {
                                    _showManualInput = !_showManualInput;
                                    _statusMessage = null;
                                  });
                                },
                                icon: Icon(
                                  _showManualInput
                                      ? Icons.keyboard_arrow_up
                                      : Icons.edit_location_alt_outlined,
                                  size: 16,
                                ),
                                label: const Text('Input Koordinat Manual'),
                              ),
                            ],
                          ),
                          if (_showManualInput) ...[
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    key: const ValueKey('picker-manual-lat'),
                                    controller: _latController,
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                          decimal: true,
                                          signed: true,
                                        ),
                                    onChanged: (_) => setState(() {
                                      _manualDirty = true;
                                      _statusMessage = null;
                                    }),
                                    decoration: const InputDecoration(
                                      labelText: 'Latitude',
                                      isDense: true,
                                      border: OutlineInputBorder(),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: TextField(
                                    key: const ValueKey('picker-manual-lng'),
                                    controller: _lngController,
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                          decimal: true,
                                          signed: true,
                                        ),
                                    onChanged: (_) => setState(() {
                                      _manualDirty = true;
                                      _statusMessage = null;
                                    }),
                                    decoration: const InputDecoration(
                                      labelText: 'Longitude',
                                      isDense: true,
                                      border: OutlineInputBorder(),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OutlinedButton(
                                  onPressed: () => _applyManualInputs(),
                                  child: const Text('Terapkan'),
                                ),
                              ],
                            ),
                          ],
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(
                              key: const ValueKey('picker-confirm-location'),
                              onPressed: canConfirm ? _confirmAndPop : null,
                              icon: const Icon(
                                Icons.check_circle_outline,
                                size: 18,
                              ),
                              label: const Text('Konfirmasi Lokasi'),
                              style: FilledButton.styleFrom(
                                backgroundColor: AppColors.primary,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 14,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
