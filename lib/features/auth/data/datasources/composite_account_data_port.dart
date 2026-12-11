import 'dart:collection';

import '../../../../core/contracts/ports.dart';
import '../../domain/repositories/account_local_data_gateway.dart';

/// Adapter untuk menjembatani [AccountLocalDataGateway] eksisting ke kontrak P0
/// [AccountDataPort] tanpa memutus kompatibilitas modul laporan yang sudah berjalan.
class AccountLocalDataGatewayPortAdapter implements AccountDataPort {
  const AccountLocalDataGatewayPortAdapter(this.gateway);

  final AccountLocalDataGateway gateway;

  @override
  Future<int> countUnsent(String userId) {
    return gateway.getUnsentItemCount(userId);
  }

  @override
  Future<void> clearAccount(String userId) {
    return gateway.clearUserData(userId);
  }
}

/// Implementasi komposit kontrak P0 [AccountDataPort] yang dipakai Zaki (M1-C)
/// untuk menggabungkan adapter data lokal milik Hasyfi (reports) dan Daffa (followups).
class CompositeAccountDataPort implements AccountDataPort {
  CompositeAccountDataPort([List<AccountDataPort>? ports])
    : _ports = ports != null
          ? List<AccountDataPort>.from(ports)
          : <AccountDataPort>[];

  final List<AccountDataPort> _ports;

  UnmodifiableListView<AccountDataPort> get ports =>
      UnmodifiableListView(_ports);

  void registerPort(AccountDataPort port) {
    if (!_ports.contains(port)) {
      _ports.add(port);
    }
  }

  void unregisterPort(AccountDataPort port) {
    _ports.remove(port);
  }

  void clearPorts() {
    _ports.clear();
  }

  @override
  Future<int> countUnsent(String userId) async {
    var total = 0;
    for (final port in _ports) {
      total += await port.countUnsent(userId);
    }
    return total;
  }

  @override
  Future<void> clearAccount(String userId) async {
    for (final port in _ports) {
      await port.clearAccount(userId);
    }
  }
}
