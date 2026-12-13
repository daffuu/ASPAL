// Export Domain Models & Repositories
export 'domain/models/auth_session.dart';
export 'domain/models/logout_result.dart';
export 'domain/models/user.dart';
export 'domain/repositories/account_local_data_gateway.dart';
export 'domain/repositories/auth_repository.dart';
export 'domain/repositories/token_provider.dart';

// Export Data Layer
export 'data/datasources/api_auth_remote_data_source.dart';
export 'data/datasources/auth_local_data_source.dart';
export 'data/datasources/auth_remote_data_source.dart';
export 'data/datasources/composite_account_data_port.dart';
export 'data/datasources/composite_account_local_data_gateway.dart';
export 'data/datasources/mock_auth_remote_data_source.dart';
export 'data/repositories/auth_repository_impl.dart';
export 'data/services/auth_session_port_adapter.dart';
export 'data/services/profile_cache_service.dart';
export 'data/services/secure_storage_service.dart';

// Export Presentation / Controller
export 'presentation/auth_scope.dart';
export 'presentation/controllers/auth_controller.dart';

import '../../core/contracts/ports.dart';
import 'data/datasources/api_auth_remote_data_source.dart';
import 'data/datasources/auth_local_data_source.dart';
import 'data/datasources/auth_remote_data_source.dart';
import 'data/datasources/composite_account_data_port.dart';
import 'data/datasources/composite_account_local_data_gateway.dart';
import 'data/datasources/mock_auth_remote_data_source.dart';
import 'data/repositories/auth_repository_impl.dart';
import 'data/services/auth_session_port_adapter.dart';
import 'data/services/profile_cache_service.dart';
import 'data/services/secure_storage_service.dart';
import 'domain/repositories/account_local_data_gateway.dart';
import 'domain/repositories/auth_repository.dart';
import 'presentation/controllers/auth_controller.dart';

/// Container dan inisialisasi dependensi modul autentikasi ASPAL.
class AuthModule {
  AuthModule._();

  static AuthRepository? _repository;
  static SessionPort? _sessionPort;
  static AuthController? _controller;
  static final CompositeAccountLocalDataGateway gateway =
      CompositeAccountLocalDataGateway();
  static final AccountLocalDataGatewayPortAdapter _gatewayPortAdapter =
      AccountLocalDataGatewayPortAdapter(gateway);
  static final CompositeAccountDataPort accountDataPort =
      CompositeAccountDataPort([_gatewayPortAdapter]);

  static AuthRepository get repository {
    if (_repository == null) {
      init();
    }
    return _repository!;
  }

  /// Port sesi sesuai kontrak P0 (`lib/core/contracts/ports.dart`).
  static SessionPort get sessionPort {
    if (_sessionPort == null) {
      init();
    }
    return _sessionPort!;
  }

  static AuthController get controller {
    if (_controller == null) {
      init();
    }
    return _controller!;
  }

  /// Inisialisasi modul autentikasi.
  ///
  /// - Untuk mode nyata / integrasi, suntikkan [apiClient] dan [syncPort] (kontrak P0)
  ///   serta daftarkan adapter [AccountDataPort] laporan & tindak lanjut ke [accountDataPort].
  /// - [useMockRemote] hanya untuk mode dev/test eksplisit (tidak pernah otomatis
  ///   fallback dari mode nyata ke mock).
  static void init({
    AuthRepository? customRepository,
    SessionPort? customSessionPort,
    AuthController? customController,
    AccountLocalDataGateway? customGateway,
    AccountDataPort? customAccountDataPort,
    List<AccountDataPort>? accountDataPorts,
    SyncPort? syncPort,
    ApiClient? apiClient,
    AuthRemoteDataSource? customRemoteDataSource,
    Future<void> Function(String userId, String? accessToken)?
    onBeforeRemoteLogout,
    bool useMockRemote = false,
  }) {
    if (customGateway != null) {
      gateway.clearGateways();
      gateway.registerGateway(customGateway);
    }

    if (accountDataPorts != null) {
      accountDataPort.clearPorts();
      for (final port in accountDataPorts) {
        accountDataPort.registerPort(port);
      }
    } else if (customAccountDataPort != null) {
      accountDataPort.clearPorts();
      accountDataPort.registerPort(customAccountDataPort);
    } else if (!accountDataPort.ports.contains(_gatewayPortAdapter)) {
      accountDataPort.registerPort(_gatewayPortAdapter);
    }

    if (customRepository != null && customController != null) {
      _repository = customRepository;
      _sessionPort =
          customSessionPort ??
          (customRepository is AuthRepositoryImpl
              ? AuthSessionPortAdapter(customRepository)
              : null);
      _controller = customController;
      return;
    }

    final secureStorage = SecureStorageService();
    final profileCache = ProfileCacheService();
    final localDataSource = AuthLocalDataSourceImpl(
      secureStorageService: secureStorage,
      profileCacheService: profileCache,
    );

    final AuthRemoteDataSource remoteDataSource;
    if (customRemoteDataSource != null) {
      remoteDataSource = customRemoteDataSource;
    } else if (apiClient != null) {
      remoteDataSource = ApiAuthRemoteDataSource(apiClient: apiClient);
    } else {
      remoteDataSource = MockAuthRemoteDataSource();
    }

    final repo =
        customRepository ??
        AuthRepositoryImpl(
          localDataSource: localDataSource,
          remoteDataSource: remoteDataSource,
        );

    _repository = repo;
    _sessionPort =
        customSessionPort ??
        (repo is AuthRepositoryImpl ? AuthSessionPortAdapter(repo) : null);

    _controller =
        customController ??
        AuthController(
          authRepository: _repository!,
          accountLocalDataGateway: customGateway ?? gateway,
          accountDataPort: customAccountDataPort ?? accountDataPort,
          syncPort: syncPort,
          onBeforeRemoteLogout: onBeforeRemoteLogout,
        );
  }

  static void reset() {
    _repository = null;
    _sessionPort = null;
    _controller = null;
    gateway.clearGateways();
    accountDataPort.clearPorts();
    accountDataPort.registerPort(_gatewayPortAdapter);
  }
}
