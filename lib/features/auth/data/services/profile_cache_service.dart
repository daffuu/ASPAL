import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/user.dart';

class ProfileCacheService {
  ProfileCacheService({this.preferences});

  SharedPreferences? preferences;

  static const String keyProfileCache = 'cached_user_profile';

  Future<SharedPreferences> _getPrefs() async {
    return preferences ??= await SharedPreferences.getInstance();
  }

  Future<void> saveProfile(User user) async {
    final prefs = await _getPrefs();
    final data = {
      'user_id': user.userId,
      'display_name': user.displayName,
      'email': user.email,
      'updated_at': (user.updatedAt ?? DateTime.now()).toIso8601String(),
    };
    await prefs.setString(keyProfileCache, jsonEncode(data));
  }

  Future<User?> getProfile() async {
    final prefs = await _getPrefs();
    final raw = prefs.getString(keyProfileCache);
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      return User(
        userId: decoded['user_id'] as String? ?? '',
        displayName: decoded['display_name'] as String? ?? '',
        email: decoded['email'] as String? ?? '',
        updatedAt: decoded['updated_at'] != null
            ? DateTime.tryParse(decoded['updated_at'] as String)
            : null,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> clearProfile() async {
    final prefs = await _getPrefs();
    await prefs.remove(keyProfileCache);
  }
}
