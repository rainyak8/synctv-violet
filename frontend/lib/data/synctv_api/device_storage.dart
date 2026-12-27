/// All read-modify-write operations run inside [exclusive], across browser tabs.
abstract interface class DeviceStorage {
  bool get supported;
  Future<T> exclusive<T>(Future<T> Function() run);
  Future<String?> read();
  Future<void> write(String value);
  Future<void> clear();
}
