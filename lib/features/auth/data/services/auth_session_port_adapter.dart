import '../../../../core/contracts/dtos.dart';
import '../../../../core/contracts/ports.dart';
import '../repositories/auth_repository_impl.dart';

/// Adapter implementasi kontrak P0 [SessionPort] milik Zaki.
///
/// Membungkus [AuthRepositoryImpl] agar menjadi satu sumber kebenaran sesi
/// untuk `ApiClient`, `SyncEngine`, dan modul lain tanpa duplikasi state.
class AuthSessionPortAdapter implements SessionPort {
  AuthSessionPortAdapter(this._repository);

  final AuthRepositoryImpl _repository;

  @override
  Future<SessionSnapshot?> currentSession() {
    return _repository.currentSessionSnapshot();
  }

  @override
  Stream<SessionSnapshot?> get sessionChanges => _repository.sessionChanges;

  @override
  Future<String?> accessToken() {
    return _repository.getAccessToken();
  }

  @override
  Future<RefreshOutcome> refreshSession() {
    return _repository.refreshSessionOutcome();
  }

  @override
  Future<void> signOut() async {
    await _repository.logout();
  }
}
