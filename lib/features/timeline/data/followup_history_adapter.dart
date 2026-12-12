import '../../../core/contracts/contracts.dart';
import '../domain/models/followup.dart';
import 'followup_local_data_source.dart';
import 'timeline_mapper.dart';

const String kHistoryRestorePath = '/me/history';

/// Implementasi kontrak HistoryPort P0 untuk entitas tindak lanjut (Daffa).
class FollowupHistoryAdapter implements HistoryPort {
  FollowupHistoryAdapter({
    required this._local,
    required this._api,
    required this._session,
    this.mediaBaseUrl,
    this._historyPath = kHistoryRestorePath,
    DateTime Function()? now,
  }) : _now = now ?? (() => DateTime.now().toUtc());

  final FollowupLocalDataSource _local;
  final ApiClient _api;
  final SessionPort _session;
  final String? mediaBaseUrl;
  final String _historyPath;
  final DateTime Function() _now;

  @override
  SyncKind get kind => SyncKind.followup;

  HistoryItem _toHistoryItem(Followup item) => HistoryItem(
    kind: SyncKind.followup,
    clientUuid: item.followupId,
    syncStatus: item.syncStatus,
    timestamp: item.createdAt,
    serverId: item.serverFollowupId,
    title: item.content.roadCondition?.label ?? 'Tindak Lanjut (Draft)',
    subtitle: item.syncStatus == SyncStatus.gagalTerkirim
        ? (item.lastErrorMessage ?? item.content.note)
        : item.content.note,
  );

  @override
  Future<List<HistoryItem>> listLocal(String userId, {Object? filter}) async {
    final status = filter is SyncStatus ? filter : null;
    final rows = await _local.listOwned(userId, status: status);
    return rows.map(_toHistoryItem).toList();
  }

  @override
  Future<String?> restorePage(String userId, {String? cursor}) async {
    final response = await _api.request(
      'GET',
      _historyPath,
      query: {'limit': '10', 'cursor': ?cursor},
      auth: true,
    );
    final rawItems = response.data?['items'];
    if (rawItems is List) {
      final now = _now();
      final restored = <Followup>[];
      for (final entry in rawItems) {
        if (entry is! Map) continue;
        final json = Map<String, Object?>.from(entry);
        final kindTag = (json['kind'] ?? json['entity_type']) as String?;
        final isFollowup =
            kindTag == 'followup' ||
            (kindTag == null && json['followup_id'] != null);
        if (!isFollowup) continue;
        if (json['user_id'] != userId) continue;
        restored.add(
          followupFromApiJson(
            json,
            cachedAt: now,
            mediaBaseUrl: mediaBaseUrl,
          ),
        );
      }
      await _local.upsertRestoredSent(userId, restored);
    }
    return response.data?['next_cursor'] as String?;
  }

  @override
  Future<HistoryItem?> getDetail(String clientUuid) async {
    final current = await _session.currentSession();
    if (current == null || !current.isAuthenticated || current.userId.isEmpty) {
      return null;
    }
    final item = await _local.getById(current.userId, clientUuid);
    return item == null ? null : _toHistoryItem(item);
  }
}
