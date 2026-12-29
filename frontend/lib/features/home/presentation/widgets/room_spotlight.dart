import 'dart:async';

import 'package:flutter/material.dart';
import 'package:synctv_app/core/presentation/media_title.dart';
import 'package:synctv_app/features/home/application/spotlight_controller.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';
import 'package:synctv_app/l10n/l10n.dart';

/// Room discovery and the member rail may both include the same public room.
/// Share only mounted, identically authorized previews within this feed.
class RoomSpotlightGroup extends StatefulWidget {
  const RoomSpotlightGroup({
    super.key,
    required this.child,
    this.onSettled,
    this.onReleased,
  });

  final Widget child;
  final ValueChanged<String>? onSettled;
  final ValueChanged<String>? onReleased;

  @override
  State<RoomSpotlightGroup> createState() => _RoomSpotlightGroupState();
}

class _Watch {
  _Watch(this.controller, {required bool defer}) {
    if (defer) {
      // Fast flings can build many rows for less than a frame.
      delay = Timer(const Duration(milliseconds: 180), controller.start);
    } else {
      controller.start();
    }
  }

  final SpotlightController controller;
  Timer? delay;
  int users = 0;
}

class _RoomSpotlightGroupState extends State<RoomSpotlightGroup> {
  final _watches = <Key, _Watch>{};

  SpotlightController acquire(RoomSpotlight card) {
    final watch = _watches.putIfAbsent(
      card.key!,
      () => _Watch(
        SpotlightController(
          card.session,
          card.roomId,
          onUnavailable: card.onUnavailable,
          onSettled: () => widget.onSettled?.call(card.roomId),
        ),
        defer: card.defer,
      ),
    );
    watch.users++;
    return watch.controller;
  }

  void release(Key key) {
    final watch = _watches[key]!;
    if (--watch.users == 0) {
      _watches.remove(key);
      watch.delay?.cancel();
      watch.controller.dispose();
      widget.onReleased?.call(watch.controller.roomId);
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The parent keys this subtree by endpoint, account, session, room and scope.
class RoomSpotlight extends StatefulWidget {
  const RoomSpotlight({
    required Key super.key,
    required this.roomId,
    required this.session,
    required this.builder,
    this.onUnavailable,
    this.defer = false,
  });

  final String roomId;
  final SpotlightSession session;
  final PreviewFailureCallback? onUnavailable;
  final Widget Function(SpotlightArtwork?, MediaTitle?) builder;
  final bool defer;

  @override
  State<RoomSpotlight> createState() => _RoomSpotlightState();
}

class _RoomSpotlightState extends State<RoomSpotlight>
    with WidgetsBindingObserver {
  SpotlightController? _controller;
  _RoomSpotlightGroupState? _group;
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
    } else if (_controller == null) {
      _group = context.findAncestorStateOfType<_RoomSpotlightGroupState>()!;
      _controller = _group!.acquire(widget)..addListener(_changed);
    }
  }

  void _changed() => setState(() {});

  void _release() {
    _controller?.removeListener(_changed);
    _group?.release(widget.key!);
    _group = null;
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
          : (image: art, sourceLabel: context.l10n.spotlightVideoStill),
      MediaTitle.forPreview(_controller?.mediaName),
    );
  }
}
