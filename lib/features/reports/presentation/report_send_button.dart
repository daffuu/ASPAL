import 'dart:async';

import 'package:flutter/material.dart';

import '../domain/models/report.dart';
import '../domain/models/sync_status.dart';
import '../domain/repositories/report_repository.dart';

class ReportSendButton extends StatefulWidget {
  const ReportSendButton({
    super.key,
    required this.repository,
    required this.refresh,
    this.report,
  });
  final ReportRepository repository;
  final VoidCallback refresh;
  final Report? report;
  @override
  State<ReportSendButton> createState() => _ReportSendButtonState();
}

class _ReportSendButtonState extends State<ReportSendButton> {
  bool busy = false;
  StreamSubscription<Object?>? subscription;
  void listen() {
    subscription?.cancel();
    final repo = widget.repository;
    if (repo is ReportSending) {
      subscription = (repo as ReportSending).queueChanges.listen((_) {
        if (mounted) widget.refresh();
      });
    }
  }

  @override
  void initState() {
    super.initState();
    listen();
  }

  @override
  void didUpdateWidget(ReportSendButton old) {
    super.didUpdateWidget(old);
    if (old.repository != widget.repository) listen();
  }

  @override
  void dispose() {
    subscription?.cancel();
    super.dispose();
  }

  Future<void> send() async {
    setState(() => busy = true);
    final single = widget.report;
    final repo = widget.repository;
    final actions = repo as ReportSending;
    try {
      final user = await actions.activeAccount();
      if (single != null && single.userId != user) {
        throw StateError('Akun berubah');
      }
      final failed = single == null
          ? await repo.getReportsByStatus(SyncStatus.gagalTerkirim)
          : [single];
      if (!mounted) return;
      final selected = <String>{};
      if (failed.isNotEmpty) {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => StatefulBuilder(
            builder: (ctx, update) => AlertDialog(
              title: Text(
                single == null
                    ? 'Kirim semua laporan lengkap?'
                    : 'Kirim ulang laporan?',
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final r in failed)
                      CheckboxListTile(
                        value: selected.contains(r.reportId),
                        title: Text(
                          r.content.description ??
                              r.content.category ??
                              r.reportId,
                        ),
                        onChanged: (v) => update(() {
                          if (v == true) {
                            selected.add(r.reportId);
                          } else {
                            selected.remove(r.reportId);
                          }
                        }),
                      ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Batal'),
                ),
                TextButton(
                  onPressed: single != null && selected.isEmpty
                      ? null
                      : () => Navigator.pop(ctx, true),
                  child: const Text('Konfirmasi'),
                ),
              ],
            ),
          ),
        );
        if (ok != true || !mounted) return;
      }
      final skipped = await actions.sendReports(
        user,
        selected,
        includeDrafts: single == null,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              skipped > 0
                  ? '$skipped laporan belum lengkap atau lokasinya belum dikonfirmasi. Periksa foto, lokasi, dan data.'
                  : 'Antrean diperiksa.',
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Antrean belum dapat diproses. Periksa kembali status laporan.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => busy = false);
        widget.refresh();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.repository is! ReportSending ||
        (widget.report != null &&
            widget.report!.syncStatus != SyncStatus.gagalTerkirim)) {
      return const SizedBox.shrink();
    }
    return TextButton(
      onPressed: busy ? null : send,
      child: Text(widget.report == null ? 'Kirim Semua' : 'Kirim Ulang'),
    );
  }
}
