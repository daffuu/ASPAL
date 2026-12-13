import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../../theme/app_theme.dart';
import '../../../widgets/state_views.dart';
import '../../reports/data/report_photos.dart';
import '../../reports/presentation/report_presentation.dart';
import '../data/followup_repository_impl.dart';
import '../domain/models/followup.dart';
import '../domain/models/road_condition.dart';
import '../domain/repositories/followup_repository.dart';
import 'timeline_widgets.dart';

/// Form tambah/edit/hapus tindak lanjut offline (M4-C: FR-25, FR-27).
class FollowupFormScreen extends StatefulWidget {
  const FollowupFormScreen({
    super.key,
    required this.serverReportId,
    required this.followupRepository,
    this.initialFollowup,
    this.reportSummary,
    this.pickPhotoBytes,
    this.discardPhoto,
  });

  final String serverReportId;
  final FollowupRepository followupRepository;
  final Followup? initialFollowup;
  final String? reportSummary;
  final Future<Uint8List?> Function(ImageSource source)? pickPhotoBytes;
  final Future<void> Function(String path)? discardPhoto;

  @override
  State<FollowupFormScreen> createState() => _FollowupFormScreenState();
}

class _FollowupFormScreenState extends State<FollowupFormScreen> {
  final _noteController = TextEditingController();
  final Set<String> _unsavedPickedPhotoPaths = {};
  RoadCondition? _roadCondition;
  String? _photoLocalPath;
  String? _thumbnailPath;
  int? _photoSizeBytes;
  bool _saving = false;
  bool _pickingPhoto = false;
  String? _error;

  bool get _isEdit => widget.initialFollowup != null;

  bool get _editable {
    final initial = widget.initialFollowup;
    if (initial == null) return true;
    return initial.cachedAt == null && initial.syncStatus.editable;
  }

  @override
  void initState() {
    super.initState();
    final initial = widget.initialFollowup;
    if (initial != null) {
      _roadCondition = initial.content.roadCondition;
      _noteController.text = initial.content.note ?? '';
      _photoLocalPath = initial.content.photoLocalPath;
      _thumbnailPath = initial.content.thumbnailPath;
      _photoSizeBytes = initial.content.photoSizeBytes;
    }
  }

  @override
  void dispose() {
    _noteController.dispose();
    for (final orphan in _unsavedPickedPhotoPaths.toList()) {
      unawaited(_deleteOwnedTempPhoto(orphan));
    }
    _unsavedPickedPhotoPaths.clear();
    super.dispose();
  }

  Future<void> _deleteOwnedTempPhoto(String? photoPath) async {
    if (photoPath == null || photoPath.trim().isEmpty) return;
    try {
      if (widget.discardPhoto != null) {
        await widget.discardPhoto!(photoPath);
        return;
      }
      final repo = widget.followupRepository;
      if (repo is FollowupRepositoryImpl) {
        await repo.discardUnsavedPhoto(photoPath);
        return;
      }
      await const ReportPhotos().discard(photoPath);
    } catch (_) {
      // Pembersihan file sementara tidak boleh mengganggu alur form.
    }
  }

  FollowupContent _buildContent() {
    final note = _noteController.text.trim();
    return FollowupContent(
      roadCondition: _roadCondition,
      note: note.isEmpty ? null : note,
      photoLocalPath: _photoLocalPath,
      thumbnailPath: _thumbnailPath,
      photoSizeBytes: _photoSizeBytes,
    );
  }

  Future<Uint8List?> _pickBytes(ImageSource source) async {
    if (widget.pickPhotoBytes != null) {
      return widget.pickPhotoBytes!(source);
    }
    final picked = await ImagePicker().pickImage(
      source: source,
      maxWidth: 1600,
      imageQuality: 85,
    );
    if (picked == null) return null;
    return picked.readAsBytes();
  }

  Future<void> _attachPhoto(ImageSource source) async {
    if (!_editable || _saving || _pickingPhoto) return;
    setState(() {
      _pickingPhoto = true;
      _error = null;
    });
    try {
      final bytes = await _pickBytes(source);
      if (!mounted) return;
      if (bytes == null) {
        setState(() => _pickingPhoto = false);
        return;
      }
      final saved = await widget.followupRepository.prepareAndPersistPhoto(
        bytes,
      );
      if (!mounted) {
        unawaited(_deleteOwnedTempPhoto(saved.path));
        return;
      }
      final previousUnsaved =
          (_photoLocalPath != null &&
              _photoLocalPath != saved.path &&
              _unsavedPickedPhotoPaths.remove(_photoLocalPath))
          ? _photoLocalPath
          : null;
      _unsavedPickedPhotoPaths.add(saved.path);
      setState(() {
        _photoLocalPath = saved.path;
        _thumbnailPath = null;
        _photoSizeBytes = saved.sizeBytes;
        _pickingPhoto = false;
      });
      if (previousUnsaved != null) {
        unawaited(_deleteOwnedTempPhoto(previousUnsaved));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _pickingPhoto = false;
        _error = formatErrorMessage(
          e,
          fallback: 'Foto tidak dapat diproses (maks 2 MB, JPEG/PNG).',
        );
      });
    }
  }

  void _removePhoto() {
    if (!_editable || _saving || _pickingPhoto) return;
    final removedUnsaved =
        (_photoLocalPath != null &&
            _unsavedPickedPhotoPaths.remove(_photoLocalPath))
        ? _photoLocalPath
        : null;
    setState(() {
      _photoLocalPath = null;
      _thumbnailPath = null;
      _photoSizeBytes = null;
    });
    if (removedUnsaved != null) {
      unawaited(_deleteOwnedTempPhoto(removedUnsaved));
    }
  }

  Future<void> _saveDraft() async {
    if (!_editable || _saving || _pickingPhoto) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final content = _buildContent();
      if (_isEdit) {
        final ok = await widget.followupRepository.updateFollowup(
          widget.initialFollowup!.followupId,
          content,
        );
        if (!ok) {
          throw StateError('Tindak lanjut terkunci dan tidak dapat diubah.');
        }
      } else {
        await widget.followupRepository.createDraft(
          widget.serverReportId,
          content,
        );
      }
      if (content.photoLocalPath != null) {
        _unsavedPickedPhotoPaths.remove(content.photoLocalPath);
      }
      if (!mounted) return;
      _finishAndClose();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = formatErrorMessage(
          e,
          fallback: 'Gagal menyimpan draft tindak lanjut.',
        );
      });
    }
  }

  Future<void> _submit() async {
    if (!_editable || _saving || _pickingPhoto) return;
    if (_roadCondition == null) {
      setState(() => _error = 'Kondisi jalan wajib dipilih sebelum dikirim.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final content = _buildContent();
      await widget.followupRepository.submitFollowup(
        widget.serverReportId,
        content,
        followupId: widget.initialFollowup?.followupId,
      );
      if (content.photoLocalPath != null) {
        _unsavedPickedPhotoPaths.remove(content.photoLocalPath);
      }
      if (!mounted) return;
      _finishAndClose();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = formatErrorMessage(
          e,
          fallback: 'Gagal mengantrekan tindak lanjut.',
        );
      });
    }
  }

  Future<void> _confirmAndDelete() async {
    final initial = widget.initialFollowup;
    if (initial == null || !_editable || _saving || _pickingPhoto) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Hapus Tindak Lanjut?'),
        content: const Text(
          'Tindak lanjut ini akan dihapus permanen dari perangkat.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            child: const Text('Hapus'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final deleted = await widget.followupRepository.deleteFollowup(
        initial.followupId,
      );
      if (!mounted) return;
      if (!deleted) {
        setState(() {
          _saving = false;
          _error = 'Tindak lanjut tidak dapat dihapus.';
        });
        return;
      }
      _finishAndClose();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = formatErrorMessage(e, fallback: 'Gagal menghapus.');
      });
    }
  }

  void _finishAndClose() {
    if (Navigator.canPop(context)) {
      Navigator.pop(context, true);
    } else {
      setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final initial = widget.initialFollowup;
    final hasPhoto =
        (_photoLocalPath?.trim().isNotEmpty ?? false) ||
        (_thumbnailPath?.trim().isNotEmpty ?? false);

    return PopScope(
      canPop: !_saving,
      child: Scaffold(
        appBar: AppBar(
          title: Text(_isEdit ? 'Edit Tindak Lanjut' : 'Tambah Tindak Lanjut'),
          backgroundColor: AppColors.primary,
          foregroundColor: Colors.white,
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.reportSummary != null &&
                  widget.reportSummary!.trim().isNotEmpty) ...[
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.place_outlined,
                        size: 16,
                        color: AppColors.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          widget.reportSummary!,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: AppColors.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],
              if (!_editable && initial != null) ...[
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.warningBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.lock_outline,
                        size: 18,
                        color: AppColors.warningText,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Tindak lanjut berstatus ${initial.syncStatus.label} tidak dapat diubah atau dihapus.',
                          style: const TextStyle(
                            fontSize: 13,
                            color: AppColors.warningText,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],
              if (initial != null &&
                  initial.lastErrorMessage != null &&
                  initial.lastErrorMessage!.trim().isNotEmpty &&
                  _error == null) ...[
                ErrorBanner(
                  message:
                      'Gagal sebelumnya: ${sanitizeUserError(initial.lastErrorMessage)}',
                ),
                const SizedBox(height: 16),
              ],
              if (_error != null) ...[
                ErrorBanner(message: _error!),
                const SizedBox(height: 16),
              ],
              const Text(
                'KONDISI JALAN TERKINI *',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: AppColors.textMuted,
                ),
              ),
              const SizedBox(height: 8),
              for (final condition in RoadCondition.values) ...[
                _ConditionOption(
                  condition: condition,
                  selected: _roadCondition == condition,
                  enabled: _editable && !_saving,
                  onTap: () => setState(() {
                    _roadCondition = condition;
                    _error = null;
                  }),
                ),
                const SizedBox(height: 8),
              ],
              const SizedBox(height: 12),
              const Text(
                'CATATAN (OPSIONAL)',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: AppColors.textMuted,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('followup-note-field'),
                controller: _noteController,
                enabled: _editable && !_saving,
                maxLines: 4,
                decoration: InputDecoration(
                  hintText: 'Tambahkan keterangan kondisi jalan di lapangan...',
                  filled: true,
                  fillColor: AppColors.surface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(color: AppColors.border),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(color: AppColors.border),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                'FOTO PENDUKUNG (OPSIONAL, MAKS 2 MB)',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: AppColors.textMuted,
                ),
              ),
              const SizedBox(height: 8),
              if (hasPhoto) ...[
                TimelinePhoto(
                  localPath: _photoLocalPath,
                  thumbnailPath: _thumbnailPath,
                  height: 180,
                ),
                const SizedBox(height: 8),
                if (_editable)
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: (_saving || _pickingPhoto)
                          ? null
                          : _removePhoto,
                      icon: const Icon(Icons.delete_outline, size: 16),
                      label: const Text('Hapus Foto'),
                      style: TextButton.styleFrom(
                        foregroundColor: AppColors.danger,
                      ),
                    ),
                  ),
              ],
              if (_editable)
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: (_saving || _pickingPhoto)
                            ? null
                            : () => _attachPhoto(ImageSource.camera),
                        icon: const Icon(Icons.camera_alt_outlined, size: 18),
                        label: const Text('Kamera'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: (_saving || _pickingPhoto)
                            ? null
                            : () => _attachPhoto(ImageSource.gallery),
                        icon: const Icon(
                          Icons.photo_library_outlined,
                          size: 18,
                        ),
                        label: const Text('Galeri'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              if (_editable) ...[
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: (_saving || _pickingPhoto) ? null : _submit,
                  icon: const Icon(Icons.send_rounded, size: 18),
                  label: const Text('Kirim Tindak Lanjut'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: (_saving || _pickingPhoto) ? null : _saveDraft,
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: const Text('Simpan Draft'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.primary,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
                if (_isEdit) ...[
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    onPressed: (_saving || _pickingPhoto)
                        ? null
                        : _confirmAndDelete,
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('Hapus Tindak Lanjut'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.danger,
                      backgroundColor: const Color(0xFFFEF2F2),
                      side: const BorderSide(color: Color(0xFFFECACA)),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ConditionOption extends StatelessWidget {
  const _ConditionOption({
    required this.condition,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final RoadCondition condition;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, accent) = switch (condition) {
      RoadCondition.masihRusak => (
        Icons.warning_amber_rounded,
        AppColors.danger,
      ),
      RoadCondition.sedangDiperbaiki => (Icons.construction, AppColors.warning),
      RoadCondition.sudahDiperbaiki => (
        Icons.verified_outlined,
        AppColors.success,
      ),
    };

    return Material(
      color: selected
          ? AppColors.primary.withValues(alpha: 0.06)
          : AppColors.surface,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: enabled ? onTap : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? AppColors.primary : AppColors.border,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Row(
            children: [
              Icon(icon, color: accent, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  condition.label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: AppColors.text,
                  ),
                ),
              ),
              Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                color: selected ? AppColors.primary : AppColors.textMuted,
                size: 20,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
