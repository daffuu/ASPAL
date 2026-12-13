import '../models/auth_session.dart';
import '../models/logout_result.dart';
import '../models/user.dart';
import 'token_provider.dart';

abstract interface class AuthRepository implements TokenProvider {
  Future<AuthSession> register({
    required String name,
    required String email,
    required String password,
  });

  Future<AuthSession> login({required String email, required String password});

  Future<LogoutResult> logout();

  Future<AuthSession?> restoreSession();

  Future<AuthSession> refreshSession();

  Future<User> getProfile();

  Future<User> updateProfile({required String displayName});

  Future<void> updatePassword({
    required String currentPassword,
    required String newPassword,
  });

  Future<User?> getCachedProfile();
}
