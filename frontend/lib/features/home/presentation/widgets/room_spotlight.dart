import 'package:flutter/material.dart';
import 'package:synctv_app/features/home/application/spotlight_controller.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';
import 'package:synctv_app/l10n/l10n.dart';

/// The parent keys this subtree by endpoint, account, session and room.
class RoomSpotlight extends StatefulWidget {
  const RoomSpotlight({
    super.key,
    required this.roomId,
    required this.session,
    required this.builder,
    this.onUnavailable,
  });

  final String roomId;
  final SpotlightSession session;
  final PreviewFailureCallback? onUnavailable;
  final Widget Function(SpotlightArtwork?) builder;

  @override
  State<RoomSpotlight> createState() => _RoomSpotlightState();
}

class _RoomSpotlightState extends State<RoomSpotlight>
    with WidgetsBindingObserver {
  SpotlightController? _controller;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible =
        ModalRoute.isCurrentOf(context) != false &&
        TickerMode.valuesOf(context).enabled;
    _observe(WidgetsBinding.instance.lifecycleState);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(() => _observe(state));
  }

  void _observe(AppLifecycleState? state) {
    if (!_visible ||
        (state != null && state != AppLifecycleState.resumed) ||
        !widget.session.isCurrent()) {
      _release();
    } else {
      _controller ??=
          SpotlightController(
              widget.session,
              widget.roomId,
              onUnavailable: widget.onUnavailable,
            )
            ..addListener(_changed)
            ..start();
    }
  }

  void _changed() => setState(() {});

  void _release() {
    _controller
      ?..removeListener(_changed)
      ..dispose();
    _controller = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final art = _controller?.image;
    return widget.builder(
      art == null
          ? null
          : (
              image: art.image,
              sourceLabel: art.isPoster
                  ? context.l10n.spotlightLibraryPoster
                  : context.l10n.spotlightVideoStill,
            ),
    );
  }
}
