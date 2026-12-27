/// Optional capability of a browser with protected, origin-scoped storage.
abstract interface class DeviceLogin {
  bool get deviceLoginSupported;
  bool get canSwitchAccount;

  Future<T> withDeviceChoice<T>(bool trusted, Future<T> Function() action);

  /// Only succeeds after server verification of a previously enrolled account.
  Future<bool> resumeTrustedAccount(String identifier);

  /// Keep the current verified account available in the same browser.
  Future<void> switchAccount();

  /// Remove inactive accounts. Logging out revokes the active account separately.
  Future<void> forgetSavedAccounts();
}
