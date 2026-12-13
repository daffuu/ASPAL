class LogoutResult {
  const LogoutResult({
    required this.isLocalCleared,
    required this.isServerNotified,
    this.serverError,
  });

  final bool isLocalCleared;

  final bool isServerNotified;

  final String? serverError;

  bool get hasUnconfirmedServerRevocation => !isServerNotified;
}
