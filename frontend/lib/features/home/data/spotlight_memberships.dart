import 'package:synctv_app/contracts/public_models.dart';

/// One instance belongs to one preview session. Visible rooms may be checking
/// the same membership page at once. Only share the outstanding network read.
final class SpotlightMemberships {
  SpotlightMemberships(this._refresh);

  final Future<RoomsPage> Function(int page) _refresh;
  final _pending = <int, Future<RoomsPage>>{};

  Future<RoomsPage> page(int number) => _pending.putIfAbsent(
    number,
    () =>
        Future<RoomsPage>.sync(() => _refresh(number))
            .timeout(const Duration(seconds: 7))
            .whenComplete(() {
              _pending.remove(number);
            }),
  );
}
