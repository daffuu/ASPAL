abstract interface class AccountLocalDataGateway {
  Future<int> getUnsentItemCount(String userId);

  Future<void> clearUserData(String userId);
}
