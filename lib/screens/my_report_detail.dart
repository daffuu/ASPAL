import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' show TileProvider;

import '../features/auth/presentation/auth_scope.dart';
import '../features/reports/domain/models/report.dart';
import '../features/reports/domain/models/report_validation.dart';
import '../features/reports/domain/models/sync_status.dart';
import '../features/reports/domain/repositories/report_repository.dart';
import '../features/reports/presentation/report_presentation.dart';
import '../features/reports/presentation/report_send_button.dart';
import '../features/reports/presentation/report_location_map.dart';
import '../features/reports/report_form_service.dart';
import '../widgets/state_views.dart';
import 'offline_geotagging_camera.dart';

class MyReportDetail extends StatefulWidget {
  const MyReportDetail({
    super.key,
    required this.reportId,
    required this.repository,
    this.tileProvider,
    this.mediaBaseUrl,
    this.onAddFollowup,
  });
  final String reportId;
  final ReportRepository repository;
  final TileProvider? tileProvider;
  final String? mediaBaseUrl;
  final Future<void> Function(Report report)? onAddFollowup;
  @override
  State<MyReportDetail> createState() => _MyReportDetailState();
}

class _MyReportDetailState extends State<MyReportDetail> {
  Future<Report?>? _report;
  String? _account;
  Map<String, String>? _authHeaders;
  void _load() {
    _report = widget.repository.getReportById(widget.reportId);
    final repo = widget.repository;
    if (repo is ReportRestoring) {
      (repo as ReportRestoring).activeAuthHeaders().then((headers) {
        if (mounted && headers != null) {
          setState(() => _authHeaders = headers);
        }
      }, onError: (_) {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final id = context.maybeAuthController?.currentUser?.userId;
    if (_report == null || _account != id) {
      _account = id;
      _load();
    }
  }

  @override
  void didUpdateWidget(MyReportDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.reportId != oldWidget.reportId ||
        widget.repository != oldWidget.repository) {
      _load();
    }
  }

  Future<void> _manage(Report report) async {
    final deleted = await Navigator.push<bool>(
      context,
      MaterialPageRoute<bool>(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('Kelola laporan')),
          body: OfflineGeotaggingCamera(
            initialReport: report,
            service: ReportFormService(widget.repository),
            tileProvider: widget.tileProvider,
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (deleted == true) {
      Navigator.pop(context);
    } else {
      setState(_load);
    }
  }

  String? _resolveMediaUrl(String? raw) {
    if (raw == null || raw.isEmpty) return raw;
    final parsed = Uri.tryParse(raw);
    if (parsed != null && parsed.hasScheme) return raw;
    final base = widget.mediaBaseUrl;
    if (base == null || base.isEmpty) return raw;
    final baseUri = Uri.tryParse(base);
    return baseUri == null ? raw : baseUri.resolve(raw).toString();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Detail laporan')),
    body: FutureBuilder<Report?>(
      future: _report,
      builder: (_, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const LoadingView();
        }
        if (snapshot.hasError) {
          return ErrorView(
            message: 'Detail laporan belum dapat dibaca.',
            onRetry: () => setState(_load),
          );
        }
        final report = snapshot.data;
        if (report == null) {
          return const EmptyView(
            message: 'Laporan tidak tersedia untuk akun ini.',
          );
        }
        final data = report.content;
        final error = report.lastErrorMessage?.trim();
        final fields = <String, String>{
          'Kategori': data.category ?? 'Kategori belum dipilih',
          'Tingkat keparahan': data.severity ?? 'Belum diisi',
          'Deskripsi': data.description ?? 'Belum diisi',
          'Latitude': data.latitude?.toString() ?? 'Belum tersedia',
          'Longitude': data.longitude?.toString() ?? 'Belum tersedia',
          if (data.photoSource != null)
            'Sumber foto': ReportPhotoSource.label(data.photoSource),
          if (data.gpsSource != null)
            'Sumber lokasi': ReportGpsSource.label(data.gpsSource),
          if (hasValidCoordinates(data.latitude, data.longitude) ||
              report.syncStatus == SyncStatus.draft)
            'Status lokasi': data.locationConfirmed
                ? 'Terkonfirmasi'
                : 'Belum dikonfirmasi',
          if (data.gpsAccuracy != null) 'Akurasi GPS': '${data.gpsAccuracy} m',
          if (report.roadCondition != null)
            'Kondisi jalan': report.roadCondition!,
          'Dilaporkan': reportTime(report.createdAt),
          'Diperbarui': reportTime(report.updatedAt),
        };
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            ReportPhoto(
              data,
              photoRemoteUrl: _resolveMediaUrl(report.photoRemoteUrl),
              thumbnailUrl: _resolveMediaUrl(report.thumbnailUrl),
              headers: _authHeaders,
            ),
            const SizedBox(height: 12),
            ReportStatusLabel(report.syncStatus),
            ReportLocationMap(
              tileProvider: widget.tileProvider,
              latitude: data.latitude,
              longitude: data.longitude,
            ),
            ReportSendButton(
              repository: widget.repository,
              report: report,
              refresh: () => setState(_load),
            ),
            if (error != null && error.isNotEmpty)
              ErrorBanner(
                message:
                    RegExp(
                      r'Exception|StackTrace|#\d+\s|package:|https?://',
                      caseSensitive: false,
                    ).hasMatch(error)
                    ? 'Pengiriman gagal.'
                    : 'Gagal dikirim: ${error.split('\n').first}',
              ),
            for (final entry in fields.entries)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(entry.key),
                subtitle: Text(entry.value),
              ),
            if (report.syncStatus == SyncStatus.terkirim &&
                report.serverReportId != null &&
                widget.onAddFollowup != null) ...[
              FilledButton.icon(
                onPressed: () async {
                  await widget.onAddFollowup!(report);
                  if (mounted) setState(_load);
                },
                icon: const Icon(Icons.add_comment_outlined),
                label: const Text('Tambah Tindak Lanjut'),
              ),
              const SizedBox(height: 8),
            ],
            if (report.syncStatus.editable)
              OutlinedButton.icon(
                onPressed: () => _manage(report),
                icon: const Icon(Icons.edit_note),
                label: const Text('Edit atau hapus laporan'),
              ),
          ],
        );
      },
    ),
  );
}
