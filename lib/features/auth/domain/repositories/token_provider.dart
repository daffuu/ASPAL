abstract interface class TokenProvider {
  Future<String?> getAccessToken();

  Future<String?> getRefreshToken();

  Future<String?> getUserId();

  Future<bool> isSessionValid();

  Future<String?> refreshToken();
}
