import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart'
    as client_enum;
import 'package:synctv_app/core/presentation/media_title.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_billboard.dart';

/// An already decoded, authorized image. Its owner controls its lifetime.
typedef SpotlightArtwork = ({ui.Image image, String sourceLabel});

const _spotlightActionColor = Color(0xcc39393b);

class CinemaRoomCard extends StatelessWidget {
  final bool spotlight;
  final double navigationInset;
  final SpotlightArtwork? artwork;
  final MediaTitle? media;
  final String details;
  final String roomName;
  final String description;
  final int onlineMemberCount;
  final int onlineGuestCount;
  final String creatorName;
  final String creatorAvatarUrl;
  final bool creatorBlocked;
  final client_enum.ResourceAvailability availability;
  final bool isBanned;
  final VoidCallback? onTap;
  final VoidCallback? onFavoritePressed;
  final VoidCallback? onLongPress;
  final bool isFavorite;
  final bool favoriteLoading;
  final bool isOwner;
  final bool joined;
  final bool canJoin;
  final client_enum.RoomDiscoveryAccess discoveryAccess;
  final bool showScaleAnimation;

  const CinemaRoomCard({
    super.key,
    this.spotlight = false,
    this.navigationInset = 0,
    this.artwork,
    this.media,
    this.details = '',
    required this.roomName,
    this.description = '',
    required this.onlineMemberCount,
    required this.onlineGuestCount,
    this.creatorName = '',
    this.creatorAvatarUrl = '',
    this.creatorBlocked = false,
    this.availability =
        client_enum.ResourceAvailability.RESOURCE_AVAILABILITY_UNSPECIFIED,
    this.isBanned = false,
    required this.onTap,
    this.onFavoritePressed,
    this.onLongPress,
    this.isFavorite = false,
    this.favoriteLoading = false,
    this.isOwner = false,
    this.joined = false,
    this.canJoin = false,
    this.discoveryAccess =
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNSPECIFIED,
    this.showScaleAnimation = false,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final isUnavailable =
        isBanned ||
        availability ==
            client_enum
                .ResourceAvailability
                .RESOURCE_AVAILABILITY_CREATOR_INACTIVE ||
        discoveryAccess ==
            client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNAVAILABLE;
    final statusLabel = isBanned ? l10n.roomBanned : _accessLabel(context);
    final isGuestAccess =
        discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_GUEST;
    final statusColor = isUnavailable
        ? theme.colorScheme.error
        : isGuestAccess
        ? theme.colorScheme.tertiary
        : theme.colorScheme.onSurface;
    final audienceText = l10n.roomOnlineTotal(
      onlineMemberCount + onlineGuestCount,
    );
    final audienceTooltip = l10n.roomPresenceSummary(
      onlineMemberCount,
      onlineGuestCount,
    );

    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final mayPreview = joined && !isUnavailable && !creatorBlocked;
    final art = mayPreview ? artwork : null;
    final playing = mayPreview ? media : null;
    final synopsis = description.trim();
    final canRead =
        !spotlight &&
        !isUnavailable &&
        !creatorBlocked &&
        onTap != null &&
        synopsis.isNotEmpty;
    final backdrop = _RoomCover(
      navigationInset: navigationInset,
      spotlight: spotlight,
      artwork: art,
    );
    final favorite = onFavoritePressed == null
        ? null
        : IconButtonTheme(
            data: IconButtonThemeData(
              style: IconButton.styleFrom(
                backgroundColor: spotlight
                    ? _spotlightActionColor
                    : Colors.black54,
                foregroundColor: Colors.white,
                hoverColor: Colors.white24,
                shape: const CircleBorder(),
              ),
            ),
            child: AppIconButton(
              tooltip: isFavorite ? l10n.removeFavorite : l10n.favoriteRoom,
              icon: Icons.bookmark_border_rounded,
              selectedIcon: Icons.bookmark_rounded,
              selected: isFavorite,
              loading: favoriteLoading,
              onPressed: onFavoritePressed,
            ),
          );
    final badgeBackground = theme.colorScheme.surface.withValues(alpha: 0.93);
    Widget header(bool active) => Positioned(
      left: 10,
      right: 10,
      top: 10,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AppBadge(
                  borderRadius: BorderRadius.circular(4),
                  label: Text(
                    statusLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  color: statusColor,
                  backgroundColor: badgeBackground,
                ),
                if (creatorBlocked) ...[
                  const SizedBox(height: 4),
                  AppBadge(
                    borderRadius: BorderRadius.circular(4),
                    icon: Icons.block_rounded,
                    label: Text(
                      l10n.blockedCreator,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    color: theme.colorScheme.error,
                    backgroundColor: badgeBackground,
                  ),
                ],
              ],
            ),
          ),
          if (canRead && (active || MediaQuery.sizeOf(context).width < 900))
            IconButtonTheme(
              data: IconButtonThemeData(
                style: IconButton.styleFrom(
                  backgroundColor: Colors.black54,
                  foregroundColor: Colors.white,
                  shape: const CircleBorder(),
                ),
              ),
              child: AppIconButton(
                tooltip: l10n.roomInformation,
                icon: Icons.info_outline,
                onPressed: () => showAppDialog<void>(
                  context: context,
                  builder: (dialogContext) => AppDialog(
                    title: Text(roomName),
                    body: Text(synopsis),
                    actions: [
                      AppActionButton(
                        label: l10n.close,
                        onPressed: () => Navigator.of(dialogContext).pop(),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (favorite != null) ...[const SizedBox(width: 6), favorite],
        ],
      ),
    );

    final radius = BorderRadius.circular(spotlight ? 0 : 7);
    Widget card(bool active) => AppInkSurface(
      color: theme.scaffoldBackgroundColor,
      borderRadius: radius,
      onTap: spotlight ? null : onTap,
      onLongPress: spotlight ? null : onLongPress,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final cover = spotlight || MediaQuery.disableAnimationsOf(context)
              ? backdrop
              : ClipRect(
                  child: AnimatedScale(
                    duration: const Duration(milliseconds: 360),
                    curve: Curves.easeOutCubic,
                    scale: active ? 1.035 : 1,
                    child: backdrop,
                  ),
                );
          if (spotlight) {
            final action = joined
                ? l10n.continueWatching
                : isGuestAccess
                ? l10n.enterAsGuest
                : discoveryAccess ==
                      client_enum
                          .RoomDiscoveryAccess
                          .ROOM_DISCOVERY_ACCESS_SIGN_IN
                ? l10n.signInToJoin
                : l10n.joinRoom;
            return _Spotlight(
              cover: cover,
              sourceLabel: art?.sourceLabel,
              media: playing,
              room: this,
              status: statusLabel,
              unavailable: isUnavailable,
              action: action,
              favorite: favorite,
              audience: audienceText,
              audienceTooltip: audienceTooltip,
              width: constraints.maxWidth,
            );
          }
          final extra = (scale - 1).clamp(0.0, double.infinity);
          final compact = constraints.maxHeight < 226 + extra * 64;
          // Keep the room action distinct from the bookmark and the access
          // warning. The latter two must remain legible at large text sizes.
          final showCue =
              onTap != null &&
              !creatorBlocked &&
              !isUnavailable &&
              scale <= 1.3 &&
              constraints.maxHeight >= 170;
          final cue = showCue
              ? _PosterCue(
                  active: active,
                  compact: compact,
                  signIn:
                      discoveryAccess ==
                      client_enum
                          .RoomDiscoveryAccess
                          .ROOM_DISCOVERY_ACCESS_SIGN_IN,
                )
              : null;
          if (compact) {
            // At large text sizes keep the access warning, title and presence
            // separate. The description is supplementary on a short rail.
            final roomForDescription =
                constraints.maxHeight >=
                (creatorBlocked ? 105 : 66) + 66 * scale;
            return Stack(
              fit: StackFit.expand,
              children: [
                cover,
                ?cue,
                _CompactRoomCard(
                  roomName: roomName,
                  media: playing,
                  wide: constraints.maxWidth >= 420 && scale <= 1.25,
                  description: active && roomForDescription && canRead
                      ? synopsis
                      : '',
                  creatorName: creatorName,
                  audienceText: audienceText,
                  audienceTooltip: audienceTooltip,
                  stackMetadata:
                      scale > 1.5 && constraints.maxHeight >= 110 * scale,
                ),
                header(active),
              ],
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: AppPanelSurface(
                  color: Colors.transparent,
                  borderRadius: radius,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [cover, ?cue, header(active)],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 2,
                  vertical: 10,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _CardHeading(
                      roomName: roomName,
                      media: playing,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 7),
                    _RoomMetadata(
                      stacked: scale > 1.5,
                      creator: playing == null
                          ? _RoomCreator(
                              name: creatorName,
                              avatarUrl: creatorAvatarUrl,
                            )
                          : _RoomLabel(name: roomName),
                      label: audienceText,
                      tooltip: audienceTooltip,
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );

    return _RoomFrame(
      radius: radius,
      interactive: onTap != null || onLongPress != null,
      scaleOnFocus: showScaleAnimation,
      builder: card,
    );
  }

  String _accessLabel(BuildContext context) {
    final l10n = context.l10n;
    if (isBanned ||
        availability ==
            client_enum
                .ResourceAvailability
                .RESOURCE_AVAILABILITY_CREATOR_INACTIVE ||
        discoveryAccess ==
            client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNAVAILABLE) {
      return l10n.roomUnavailableShort;
    }
    if (isOwner) return l10n.createdByMe;
    if (joined) return l10n.roomJoined;
    if (discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_GUEST) {
      return l10n.roomGuestAccess;
    }
    if (discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_PASSWORD) {
      return l10n.passwordRequiredShort;
    }
    if (discoveryAccess ==
        client_enum
            .RoomDiscoveryAccess
            .ROOM_DISCOVERY_ACCESS_REQUEST_APPROVAL) {
      return l10n.roomApprovalRequired;
    }
    if (discoveryAccess ==
        client_enum
            .RoomDiscoveryAccess
            .ROOM_DISCOVERY_ACCESS_PENDING_APPROVAL) {
      return l10n.roomApprovalPending;
    }
    if (discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_SIGN_IN) {
      return l10n.signInToJoin;
    }
    if (discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_INVITATION) {
      return l10n.roomInvitationOnly;
    }
    if (discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_FULL) {
      return l10n.roomFull;
    }
    if (discoveryAccess ==
        client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_COOLDOWN) {
      return l10n.roomJoinCooldown;
    }
    return canJoin ? l10n.roomJoinable : l10n.roomUnavailableShort;
  }
}

class _PosterCue extends StatelessWidget {
  const _PosterCue({
    required this.active,
    required this.compact,
    required this.signIn,
  });

  final bool active;
  final bool compact;
  final bool signIn;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: ExcludeSemantics(
      child: Align(
        alignment: compact ? const Alignment(0, -0.30) : Alignment.center,
        child: AnimatedOpacity(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 150),
          opacity: active ? 1 : 0,
          child: DecoratedBox(
            decoration: const BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
              boxShadow: [BoxShadow(blurRadius: 14, color: Colors.black38)],
            ),
            child: SizedBox.square(
              dimension: compact ? 38 : 46,
              child: Icon(
                signIn ? Icons.login_rounded : Icons.play_arrow_rounded,
                size: signIn ? 20 : 28,
                color: Colors.black,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Let the name elide first. Adjacent episodes of a long series must remain
/// distinguishable even in a narrow rail.
class _CardHeading extends StatelessWidget {
  const _CardHeading({
    required this.roomName,
    required this.media,
    required this.style,
  });

  final String roomName;
  final MediaTitle? media;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final name = media?.title ?? roomName;
    final title = Text(
      name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    final item = media;
    if (item == null) return title;
    final code = item.episode ?? item.year;
    return AppTooltip(
      message: item.label,
      excludeFromSemantics: true,
      child: code == null
          ? title
          : LayoutBuilder(
              builder: (context, bounds) => Row(
                children: [
                  Expanded(child: title),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: bounds.maxWidth * .44,
                    ),
                    child: Text(
                      code,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style?.copyWith(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

class _RoomLabel extends StatelessWidget {
  const _RoomLabel({required this.name, this.color});

  final String name;
  final Color? color;

  @override
  Widget build(BuildContext context) => Text(
    name,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color),
  );
}

class _CompactRoomCard extends StatelessWidget {
  const _CompactRoomCard({
    required this.wide,
    required this.roomName,
    required this.media,
    required this.description,
    required this.creatorName,
    required this.audienceText,
    required this.audienceTooltip,
    required this.stackMetadata,
  });

  final String roomName;
  final MediaTitle? media;
  final String description;
  final String creatorName;
  final String audienceText;
  final String audienceTooltip;
  final bool stackMetadata;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Anchor contrast to the text block. The unobstructed part of a short
    // poster should retain the original frame's colour and brightness.
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: const [
              Colors.transparent,
              Color(0xB8000000),
              Color(0xF20A0A0A),
            ],
            stops: stackMetadata ? const [0, 0.22, 1] : const [0, 0.29, 1],
          ),
        ),
        child: Padding(
          padding: wide
              ? const EdgeInsets.fromLTRB(18, 54, 18, 16)
              : EdgeInsets.fromLTRB(12, stackMetadata ? 56 : 36, 12, 11),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _CardHeading(
                roomName: roomName,
                media: media,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: Colors.white,
                  fontSize: wide ? 21 : 18,
                  fontWeight: FontWeight.w700,
                  height: 1.18,
                ),
              ),
              if (description.trim().isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(
                  description.trim(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      (wide
                              ? theme.textTheme.bodyMedium
                              : theme.textTheme.bodySmall)
                          ?.copyWith(
                            color: Colors.white.withValues(alpha: 0.90),
                          ),
                ),
              ],
              const SizedBox(height: 6),
              _RoomMetadata(
                stacked: stackMetadata,
                label: audienceText,
                tooltip: audienceTooltip,
                color: Colors.white70,
                creator: media != null
                    ? _RoomLabel(name: roomName, color: Colors.white70)
                    : Row(
                        children: [
                          const Icon(
                            Icons.person_outline_rounded,
                            size: 14,
                            color: Colors.white70,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              creatorName.trim().isEmpty
                                  ? context.l10n.unknownCreator
                                  : creatorName.trim(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: Colors.white.withValues(alpha: 0.90),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoomCreator extends StatelessWidget {
  const _RoomCreator({required this.name, required this.avatarUrl});

  final String name;
  final String avatarUrl;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = name.trim().isEmpty
        ? context.l10n.unknownCreator
        : name.trim();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AppAvatar(
          name: label,
          imageUrl: avatarUrl,
          radius: 12,
          backgroundColor: theme.colorScheme.primary.withValues(alpha: 0.10),
          foregroundColor: theme.colorScheme.primary,
          textStyle: theme.textTheme.labelSmall?.copyWith(
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}

class _RoomCover extends StatelessWidget {
  const _RoomCover({
    required this.navigationInset,
    required this.spotlight,
    required this.artwork,
  });

  final double navigationInset;
  final bool spotlight;
  final SpotlightArtwork? artwork;

  @override
  Widget build(BuildContext context) {
    if (artwork case final art?) {
      final portrait = art.image.height > art.image.width;
      final frame = RawImage(
        image: art.image,
        fit: portrait ? BoxFit.contain : BoxFit.cover,
      );
      if (!spotlight) {
        return Semantics(
          image: true,
          label: art.sourceLabel,
          child: portrait
              ? ColoredBox(color: Colors.black, child: frame)
              : frame,
        );
      }
      return LayoutBuilder(
        builder: (context, bounds) {
          final width = bounds.maxWidth;
          if (!portrait && bounds.maxHeight <= width) {
            // A 16:9 still filling a 4:1 stage loses over half the scene.
            // Cap the crop and keep its subject alongside the title, even
            // when the screen is wider than both the rails and the artwork.
            final imageRatio = art.image.width / art.image.height;
            final frameWidth = bounds.maxHeight * imageRatio * 1.16;
            if (frameWidth >= width) return frame;
            final gutter = width - frameWidth;
            final right = (cinemaInset(width) - 100).clamp(0.0, gutter * .4);
            return ColoredBox(
              color: const Color(0xff080809),
              child: Padding(
                padding: EdgeInsets.only(left: gutter - right, right: right),
                child: DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        const Color(0xff080809),
                        Colors.transparent,
                        Colors.transparent,
                        right > 0
                            ? const Color(0xff080809)
                            : Colors.transparent,
                      ],
                      stops: const [0, .24, .88, 1],
                    ),
                  ),
                  child: frame,
                ),
              ),
            );
          }
          final ratio = portrait || navigationInset > 0
              ? (art.image.width / art.image.height).clamp(0.0, 16 / 9)
              : 1.0;
          final short = isShortCinemaViewport(MediaQuery.sizeOf(context));
          if (portrait && (width >= 800 || short)) {
            // Keep the whole poster clear of the title, actions and toolbar.
            final safe = short
                ? MediaQuery.paddingOf(context)
                : EdgeInsets.zero;
            final inset = cinemaInset(width);
            final copyWidth = cinemaContentWidth(width, short: short);
            return DecoratedBox(
              decoration: const BoxDecoration(
                gradient: RadialGradient(
                  center: Alignment(0.58, 0),
                  radius: 0.84,
                  colors: [
                    Color(0xff46373e),
                    Color(0xff1b171b),
                    Color(0xff09090a),
                  ],
                ),
              ),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  inset.clamp(safe.left, double.infinity) + copyWidth + 12,
                  navigationInset + 12,
                  inset.clamp(safe.right, double.infinity),
                  24 + safe.bottom,
                ),
                child: Center(
                  child: AspectRatio(
                    aspectRatio: ratio,
                    child: AppPanelSurface(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(7),
                      child: frame,
                    ),
                  ),
                ),
              ),
            );
          }
          // Keep a wide still visible between the navigation and the title
          // without moving the actions when it arrives.
          final top = portrait
              ? 0.0
              : (width - width / ratio).clamp(0.0, navigationInset * .7);
          // Fade the exposed edge of a contained poster into its letterbox.
          final side = portrait && width > bounds.maxHeight * ratio;
          return ColoredBox(
            color: Colors.black,
            child: Padding(
              padding: EdgeInsets.only(top: top),
              child: Align(
                alignment: portrait ? Alignment.topRight : Alignment.topCenter,
                child: AspectRatio(
                  aspectRatio: ratio,
                  child: DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: side
                            ? Alignment.centerLeft
                            : Alignment.bottomCenter,
                        end: side ? Alignment.centerRight : Alignment.topCenter,
                        colors: top > 0
                            ? const [
                                Colors.black,
                                Colors.transparent,
                                Colors.transparent,
                                Colors.black,
                              ]
                            : const [Colors.black, Colors.transparent],
                        stops: top > 0
                            ? const [0, 0.38, 0.82, 1]
                            : portrait
                            ? const [0, 0.26]
                            : const [0, 0.38],
                      ),
                    ),
                    child: frame,
                  ),
                ),
              ),
            ),
          );
        },
      );
    }
    // The surrounding card already carries the room title and access state.
    return const CinemaBackdrop();
  }
}

class _RoomMetadata extends StatelessWidget {
  final Widget creator;
  final bool stacked;
  final Color? color;
  final String label;
  final String tooltip;

  const _RoomMetadata({
    required this.creator,
    required this.stacked,
    this.color,
    required this.label,
    required this.tooltip,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final metric = AppTooltip(
      message: tooltip,
      child: AppBadge(
        icon: Icons.people_alt_outlined,
        iconSize: 16,
        color: color ?? theme.colorScheme.onSurfaceVariant,
        backgroundColor: Colors.transparent,
        padding: EdgeInsets.zero,
        label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );

    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [creator, const SizedBox(height: 4), metric],
      );
    }
    return Row(
      children: [
        Expanded(child: creator),
        const SizedBox(width: 8),
        Expanded(
          child: Align(alignment: Alignment.centerRight, child: metric),
        ),
      ],
    );
  }
}

class _RoomFrame extends StatefulWidget {
  const _RoomFrame({
    required this.radius,
    required this.interactive,
    required this.scaleOnFocus,
    required this.builder,
  });

  final BorderRadius radius;
  final bool interactive;
  final bool scaleOnFocus;
  final Widget Function(bool active) builder;

  @override
  State<_RoomFrame> createState() => _RoomFrameState();
}

class _RoomFrameState extends State<_RoomFrame> {
  bool _hovered = false;
  bool _focused = false;
  int? _pressedPointer;

  void _release(int pointer) {
    if (_pressedPointer == pointer) {
      setState(() => _pressedPointer = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 160);
    final hover = _hovered && widget.interactive;
    final card = widget.builder(hover || _focused);
    final poster = widget.radius != BorderRadius.zero && widget.interactive;
    final scale = _pressedPointer != null && poster
        ? 0.985
        : widget.scaleOnFocus && _focused
        ? 1.02
        : 1.0;
    return Focus(
      canRequestFocus: false,
      onFocusChange: (value) => setState(() => _focused = value),
      child: MouseRegion(
        onEnter: poster ? (_) => setState(() => _hovered = true) : null,
        onExit: poster || _hovered
            ? (_) => setState(() => _hovered = false)
            : null,
        child: Listener(
          onPointerDown: poster && duration != Duration.zero
              ? (event) => setState(() => _pressedPointer = event.pointer)
              : null,
          onPointerMove: (event) => _release(event.pointer),
          onPointerUp: (event) => _release(event.pointer),
          onPointerCancel: (event) => _release(event.pointer),
          child: AnimatedScale(
            duration: duration,
            curve: Curves.easeOutCubic,
            scale: duration == Duration.zero ? 1 : scale,
            child: AnimatedContainer(
              duration: duration,
              foregroundDecoration: BoxDecoration(
                borderRadius: widget.radius,
                border: Border.all(
                  width: _focused ? 3 : 1,
                  color: _focused
                      ? Theme.of(context).colorScheme.primary
                      : hover && poster
                      ? Theme.of(context).colorScheme.onSurface
                            .withValues(alpha: 0.38)
                      : Colors.transparent,
                ),
              ),
              child: card,
            ),
          ),
        ),
      ),
    );
  }
}

class _Spotlight extends StatefulWidget {
  const _Spotlight({
    required this.room,
    required this.cover,
    required this.sourceLabel,
    required this.media,
    required this.favorite,
    required this.status,
    required this.unavailable,
    required this.action,
    required this.audience,
    required this.audienceTooltip,
    required this.width,
  });

  final CinemaRoomCard room;
  final Widget cover;
  final String? sourceLabel;
  final MediaTitle? media;
  final Widget? favorite;
  final String status;
  final bool unavailable;
  final String action;
  final String audience;
  final String audienceTooltip;
  final double width;

  @override
  State<_Spotlight> createState() => _SpotlightState();
}

class _SpotlightState extends State<_Spotlight> {
  final _title = GlobalKey();
  final _description = GlobalKey();
  final _summary = GlobalKey();
  final _scroll = ScrollController(keepScrollOffset: false);
  IconData? _disclosure;
  double? _readingHeight;

  bool get _expanded => _readingHeight != null;
  bool get _canRead =>
      widget.room.onTap != null &&
      !widget.unavailable &&
      !widget.room.creatorBlocked;

  @override
  void didUpdateWidget(_Spotlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_canRead ||
        widget.width != oldWidget.width ||
        widget.media?.label != oldWidget.media?.label ||
        widget.room.roomName != oldWidget.room.roomName ||
        widget.room.description != oldWidget.room.description) {
      _readingHeight = null;
      _disclosure = null;
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  // Use the paragraphs Flutter already laid out. A short summary needs
  // neither an extra button nor a second text measurement.
  bool _isClipped(GlobalKey key) {
    final paragraph = key.currentContext?.findRenderObject();
    return paragraph is RenderParagraph &&
        paragraph.hasSize &&
        paragraph.didExceedMaxLines;
  }

  void _checkOverflow(Duration _) {
    if (!mounted || _expanded || !_canRead) return;
    // The existing information action reveals both paragraphs.
    final icon = _isClipped(_description)
        ? Icons.info_outline_rounded
        : _isClipped(_title)
        ? Icons.expand_more_rounded
        : null;
    if (_disclosure != icon) setState(() => _disclosure = icon);
  }

  void _toggle() {
    final height = _expanded ? null : _summary.currentContext?.size?.height;
    setState(() => _readingHeight = height);
  }

  void _page(int direction) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    _scroll.jumpTo(
      (position.pixels + direction * position.viewportDimension * .8).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final room = widget.room;
    final width = widget.width;
    final text = Theme.of(context).textTheme;
    final small = width < 520;
    final viewport = MediaQuery.sizeOf(context);
    final short = isShortCinemaViewport(viewport);
    final scaledLabel = MediaQuery.textScalerOf(context).scale(16);
    final compactSummary =
        _canRead && small && viewport.height < 620 && scaledLabel > 20;
    final creator = room.creatorName.trim();
    final description = room.description.trim();
    final overflow = _expanded ? TextOverflow.visible : TextOverflow.ellipsis;
    final access = [
      if (widget.media != null) room.roomName,
      if (room.onTap == null || widget.status != widget.action) widget.status,
      if (room.creatorBlocked) context.l10n.blockedCreator,
      if (room.details.isNotEmpty) room.details,
    ].join('   ·   ');
    if (!_expanded && _canRead) {
      WidgetsBinding.instance.addPostFrameCallback(_checkOverflow);
    }
    final intro = <Widget>[
      Row(
        children: [
          if (widget.unavailable || room.creatorBlocked)
            const Icon(Icons.block_rounded, color: Colors.white, size: 18)
          else
            SizedBox(
              width: 3,
              height: 15,
              child: ColoredBox(color: Theme.of(context).colorScheme.primary),
            ),
          const SizedBox(width: 9),
          Flexible(
            child: Text(
              access,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.labelLarge?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.8,
              ),
            ),
          ),
        ],
      ),
      SizedBox(
        height: short
            ? 6
            : small
            ? 9
            : 14,
      ),
    ];
    final title = Semantics(
      // Keep the heading separate when the summary moves into a scroll view.
      // Changing the whole billboard's role would blur its active web button.
      container: true,
      header: true,
      child: Text(
        widget.media?.title ?? room.roomName,
        key: _title,
        maxLines: _expanded ? null : 2,
        overflow: overflow,
        style: text.headlineLarge?.copyWith(
          color: Colors.white,
          height: 1.12,
          fontSize: short
              ? shortCinemaTitleSize(viewport)
              : (width * 0.058).clamp(32.0, 64.0),
          letterSpacing: small ? -0.4 : -1.25,
          fontWeight: FontWeight.w700,
          shadows: const [Shadow(blurRadius: 8, color: Colors.black54)],
        ),
      ),
    );
    final metadata = <Widget>[
      SizedBox(
        height: short
            ? 10
            : small
            ? 12
            : 18,
      ),
      Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 18,
        runSpacing: 6,
        children: [
          if (widget.media case final media? when media.details.isNotEmpty)
            Text(
              media.details,
              style: text.titleSmall?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w600,
                letterSpacing: .4,
              ),
            ),
          if (creator.isNotEmpty)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppAvatar(
                  name: creator,
                  imageUrl: room.creatorAvatarUrl,
                  radius: 11,
                  backgroundColor: const Color(0xd6353535),
                  foregroundColor: Colors.white,
                  textStyle: text.labelMedium,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    creator,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.labelLarge?.copyWith(
                      color: Colors.white.withValues(alpha: .85),
                    ),
                  ),
                ),
              ],
            ),
          AppTooltip(
            message: widget.audienceTooltip,
            child: AppBadge(
              label: Text(
                widget.audience,
                maxLines: _expanded ? null : 1,
                overflow: overflow,
              ),
              icon: Icons.people_alt_outlined,
              iconSize: 16,
              textStyle: text.labelLarge,
              backgroundColor: Colors.transparent,
              color: Colors.white,
              padding: EdgeInsets.zero,
            ),
          ),
        ],
      ),
    ];
    final body = <Widget>[
      if (description.isNotEmpty) ...[
        SizedBox(
          height: short
              ? 6
              : small
              ? 8
              : 16,
        ),
        Text(
          description,
          key: _description,
          maxLines: _expanded
              ? null
              : short || compactSummary
              ? 1
              : small
              ? 2
              : 3,
          overflow: overflow,
          style: text.bodyLarge?.copyWith(
            fontSize: short || small ? 15 : 18,
            height: 1.45,
            color: Colors.white.withValues(alpha: .9),
          ),
        ),
      ],
    ];
    final summary = Column(
      key: _summary,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!_expanded && access.isNotEmpty) ...intro,
        title,
        // Keep the avatar mounted while the description uses this space.
        Visibility(
          key: const ValueKey('presence'),
          visible: !_expanded,
          maintainState: true,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: metadata,
          ),
        ),
        ...body,
      ],
    );
    Widget actions({
      required Widget? primary,
      required List<Widget> secondary,
    }) {
      final gap = width < 360 ? 8.0 : 12.0;
      // Reserve the possible disclosure before the first overflow check.
      // At very large print sizes the label needs a line of its own.
      return LayoutBuilder(
        builder: (context, bounds) {
          final slots = (widget.favorite == null ? 0 : 1) + (_canRead ? 1 : 0);
          final space = bounds.maxWidth - slots * (48 + gap);
          final wrap = space < 148 || (width < 360 && scaledLabel > 26);
          return Wrap(
            spacing: gap,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (primary != null)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: wrap ? bounds.maxWidth : space,
                  ),
                  child: primary,
                ),
              ...secondary,
            ],
          );
        },
      );
    }

    final billboard = CinemaBillboard(
      backdrop: widget.cover,
      navigationInset: room.navigationInset,
      credit: widget.sourceLabel,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_readingHeight case final height?)
            SizedBox(
              height: height,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context)
                    .copyWith(scrollbars: false),
                child: RawScrollbar(
                  controller: _scroll,
                  thumbVisibility: true,
                  thumbColor: Colors.white54,
                  radius: const Radius.circular(2),
                  thickness: 3,
                  child: AppSingleChildScrollView(
                    controller: _scroll,
                    padding: const EdgeInsets.only(right: 10),
                    child: summary,
                  ),
                ),
              ),
            )
          else
            summary,
          if (room.onTap != null || widget.favorite != null) ...[
            SizedBox(
              height: short
                  ? 14
                  : small
                  ? 18
                  : 26,
            ),
            actions(
              primary: room.onTap == null
                  ? null
                  : AppOverlayActionButton(
                      icon: Icons.play_arrow_rounded,
                      label: widget.action,
                      onPressed: room.onTap,
                      minimumSize: const Size(148, 48),
                      padding: EdgeInsets.symmetric(
                        horizontal: width < 390 ? 12 : 22,
                        vertical: small ? 8 : 12,
                      ),
                      foregroundColor: Colors.black,
                      backgroundColor: Colors.white,
                      borderRadius: 5,
                      textStyle: text.titleMedium?.copyWith(
                        color: Colors.black,
                        height: small ? 1.2 : null,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
              secondary: [
                ?widget.favorite,
                if (_disclosure case final icon?)
                  IconButtonTheme(
                    data: IconButtonThemeData(
                      style: IconButton.styleFrom(
                        backgroundColor: _spotlightActionColor,
                        foregroundColor: Colors.white,
                        hoverColor: Colors.white24,
                        shape: const CircleBorder(),
                      ),
                    ),
                    child: Semantics(
                      expanded: _expanded,
                      child: AppIconButton(
                        tooltip: _expanded
                            ? context.l10n.close
                            : context.l10n.roomInformation,
                        icon: _expanded ? Icons.close_rounded : icon,
                        onPressed: _toggle,
                        // Keep Escape for closing details when keyboard-focused.
                        showTooltip: false,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
    // While reading, an incidental tap or long press on the text must
    // neither enter nor manage the room. Explicit controls remain active.
    return CallbackShortcuts(
      bindings: {
        if (_expanded) ...{
          const SingleActivator(LogicalKeyboardKey.escape): _toggle,
          const SingleActivator(LogicalKeyboardKey.pageDown): () => _page(1),
          const SingleActivator(LogicalKeyboardKey.pageUp): () => _page(-1),
        },
      },
      child: InkWell(
        canRequestFocus: false,
        excludeFromSemantics: _expanded || room.onLongPress == null,
        onTap: _expanded ? null : room.onTap,
        onLongPress: _expanded ? null : room.onLongPress,
        child: billboard,
      ),
    );
  }
}
