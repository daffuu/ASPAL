import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';

import '../app_modules.dart';
import '../core/notifications/notification_dedup_store.dart';
import '../features/auth/auth_module.dart';
import '../features/timeline/timeline_module.dart';
import 'app_routes.dart';

class ReportNotificationRouter extends NavigatorObserver {
  ReportNotificationRouter({
    this._dedupStore,
    this._currentUserIdProvider,
    this._isAuthenticatedProvider,
    this._isAuthInitializingProvider,
  });

  final NotificationDedupStore? _dedupStore;
  final String? Function()? _currentUserIdProvider;
  final bool Function()? _isAuthenticatedProvider;
  final bool Function()? _isAuthInitializingProvider;

  final messenger = GlobalKey<ScaffoldMessengerState>();
  final _seen = <String>{};
  static final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$',
  );
  String? _pending;
  String? _pendingTargetUserId;
  String? _pendingEventId;
  String? _pendingFollowupId;
  String? _opening;
  int _generation = 0;
  bool _ready = false;

  void sessionEnded() {
    _generation++;
    _pending = _pendingTargetUserId = _pendingEventId = _pendingFollowupId =
        _opening = null;
    _ready = false;
    _seen.clear();
    messenger.currentState?.clearSnackBars();
  }

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    final name = topRoute.settings.name;
    if (name == AppRoutes.home) _ready = true;
    if (AppRoutes.isPublicRoute(name)) _ready = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => flush());
  }

  void local(String? payload) {
    if (payload == null || !payload.startsWith('report:')) return;
    final isAuth = _isAuthenticatedProvider?.call();
    final isInitializing = _isAuthInitializingProvider?.call() ?? false;
    if (isAuth == false && !isInitializing) return;

    final raw = payload.substring(7);
    final sep = raw.indexOf('|');
    if (sep == -1) {
      queue(raw);
      return;
    }
    final reportId = raw.substring(0, sep).trim();
    final targetUserId = raw.substring(sep + 1).trim();
    if (isAuth != false && targetUserId.isNotEmpty) {
      final currentUserId = _currentUserIdProvider?.call()?.trim();
      if (currentUserId != null &&
          currentUserId.isNotEmpty &&
          targetUserId != currentUserId) {
        return;
      }
    }
    queue(reportId, targetUserId: targetUserId.isEmpty ? null : targetUserId);
  }

  void opened(RemoteMessage message) {
    if (message.data['type'] != 'report_update') return;
    final isAuth = _isAuthenticatedProvider?.call();
    final isInitializing = _isAuthInitializingProvider?.call() ?? false;
    if (isAuth == false && !isInitializing) return;
    if (isAuth != false && !_matchesActiveSession(message)) return;

    final key =
        message.messageId ??
        message.data['event_id']?.toString() ??
        message.data['server_followup_id']?.toString();
    if (key != null && !_seen.add(key)) return;
    if (_seen.length > 128) _seen.remove(_seen.first);

    final targetUserId = message.data['target_user_id']?.toString().trim();
    final normalizedTarget = (targetUserId != null && targetUserId.isNotEmpty)
        ? targetUserId
        : null;
    final userId = _currentUserIdProvider?.call()?.trim();
    final eventId =
        (message.data['event_id'] ?? message.data['server_followup_id'])
            ?.toString()
            .trim();
    final followupId = message.data['server_followup_id']?.toString().trim();

    if (isAuth != false &&
        _dedupStore != null &&
        userId != null &&
        userId.isNotEmpty &&
        eventId != null &&
        eventId.isNotEmpty) {
      unawaited(
        _dedupStore
            .markIfNew(
              userId: userId,
              eventId: eventId,
              serverFollowupId: followupId,
              source: 'fcm_opened',
            )
            .catchError((_) => false),
      );
      queue(message.data['server_report_id'], targetUserId: normalizedTarget);
    } else {
      queue(
        message.data['server_report_id'],
        targetUserId: normalizedTarget,
        eventId: (eventId != null && eventId.isNotEmpty) ? eventId : null,
        followupId: (followupId != null && followupId.isNotEmpty)
            ? followupId
            : null,
      );
    }
  }

  Future<void> foreground(RemoteMessage message) async {
    if (!_matchesActiveSession(message)) return;

    final id = message.data['server_report_id'];
    final valid =
        message.data['type'] == 'report_update' &&
        id is String &&
        _uuid.hasMatch(id);

    final generation = _generation;
    final userId = _currentUserIdProvider?.call()?.trim();
    final eventId =
        (message.data['event_id'] ?? message.data['server_followup_id'])
            ?.toString()
            .trim();
    final followupId = message.data['server_followup_id']?.toString().trim();

    if (_dedupStore != null &&
        userId != null &&
        userId.isNotEmpty &&
        eventId != null &&
        eventId.isNotEmpty) {
      try {
        final isNew = await _dedupStore.markIfNew(
          userId: userId,
          eventId: eventId,
          serverFollowupId: followupId,
          source: 'fcm_foreground',
        );
        if (!isNew || generation != _generation) return;
      } catch (_) {
        // Tetap tampilkan SnackBar bila dedup lokal gagal dibaca.
      }
    }

    final bodyText =
        message.notification?.body ??
        message.data['body']?.toString() ??
        message.notification?.title ??
        message.data['title']?.toString() ??
        'Pembaruan ASPAL';

    messenger.currentState?.showSnackBar(
      SnackBar(
        content: Text(bodyText),
        action: valid
            ? SnackBarAction(
                label: 'Lihat',
                onPressed: () {
                  if (generation == _generation) opened(message);
                },
              )
            : null,
      ),
    );
  }

  bool _matchesActiveSession(RemoteMessage message) {
    final isAuth = _isAuthenticatedProvider?.call();
    if (isAuth == false) return false;
    final targetUserId = message.data['target_user_id']?.toString().trim();
    final currentUserId = _currentUserIdProvider?.call()?.trim();
    if (targetUserId != null &&
        targetUserId.isNotEmpty &&
        currentUserId != null &&
        currentUserId.isNotEmpty &&
        targetUserId != currentUserId) {
      return false;
    }
    return true;
  }

  void queue(
    Object? id, {
    String? targetUserId,
    String? eventId,
    String? followupId,
  }) {
    if (id is! String || !_uuid.hasMatch(id) || id == _opening) return;
    _pending = id;
    _pendingTargetUserId = targetUserId;
    _pendingEventId = eventId;
    _pendingFollowupId = followupId;
    unawaited(flush());
  }

  Future<void> flush() async {
    final id = _pending;
    final nav = navigator;
    if (id == null || !_ready || _opening != null || nav == null) return;
    final auth = AuthModule.controller;
    if (!auth.isAuthenticated) return;
    final user = auth.currentUser?.userId;
    if (user == null) return;

    final targetUserId = _pendingTargetUserId;
    final pendingEventId = _pendingEventId;
    final pendingFollowupId = _pendingFollowupId;
    _pending = _pendingTargetUserId = _pendingEventId = _pendingFollowupId =
        null;

    if (targetUserId != null &&
        targetUserId.isNotEmpty &&
        targetUserId != user) {
      return;
    }

    if (_dedupStore != null &&
        pendingEventId != null &&
        pendingEventId.isNotEmpty) {
      unawaited(
        _dedupStore
            .markIfNew(
              userId: user,
              eventId: pendingEventId,
              serverFollowupId: pendingFollowupId,
              source: 'fcm_opened',
            )
            .catchError((_) => false),
      );
    }

    final generation = _generation;
    bool active() =>
        generation == _generation &&
        auth.isAuthenticated &&
        auth.currentUser?.userId == user &&
        _ready;
    _opening = id;
    var pushed = false;
    try {
      final timeline = AppModules.timeline;
      final detail = await timeline.timelineRepository.fetchReportDetail(id);
      final token = await AuthModule.sessionPort.accessToken();
      if (!active()) return;
      if (detail == null) throw StateError('Report unavailable');
      _opening = null;
      pushed = true;
      unawaited(
        nav.push(
          MaterialPageRoute<void>(
            builder: (_) => PublicReportDetailScreen(
              serverReportId: id,
              timelineRepository: timeline.timelineRepository,
              followupRepository: timeline.followupRepository,
              currentUserId: user,
              authHeaders: token == null
                  ? null
                  : {'Authorization': 'Bearer $token'},
            ),
          ),
        ),
      );
    } catch (_) {
      if (active()) {
        messenger.currentState?.showSnackBar(
          const SnackBar(
            content: Text(
              'Laporan tidak tersedia untuk akun ini atau belum dapat dimuat.',
            ),
          ),
        );
      }
    } finally {
      if (generation == _generation) {
        if (!pushed) {
          _opening = null;
        }
        if (_pending != null) unawaited(flush());
      }
    }
  }
}
