import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart'
    as client_enum;
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/theme/app_colors.dart';

/// An already decoded, authorized image. Its owner controls its lifetime.
typedef SpotlightArtwork = ({ui.Image image, String sourceLabel});

class CinemaRoomCard extends StatelessWidget {
  final bool spotlight;
  final SpotlightArtwork? artwork;
  final String details;
  final String roomName;
  final String description;
  final String coverUrl;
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
    this.artwork,
    this.details = '',
    required this.roomName,
    this.description = '',
    this.coverUrl = '',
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
        : theme.colorScheme.primary;
    final audienceText = l10n.roomOnlineTotal(
      onlineMemberCount + onlineGuestCount,
    );
    final audienceTooltip = l10n.roomPresenceSummary(
      onlineMemberCount,
      onlineGuestCount,
    );

    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final backdrop = _RoomCover(
      roomName: roomName,
      coverUrl: coverUrl.trim(),
      spotlight: spotlight,
      artwork: spotlight && !isUnavailable && !creatorBlocked ? artwork : null,
    );
    final favorite = onFavoritePressed == null
        ? null
        : AppIconButton(
            tooltip: isFavorite ? l10n.removeFavorite : l10n.favoriteRoom,
            icon: Icons.bookmark_border_rounded,
            selectedIcon: Icons.bookmark_rounded,
            selected: isFavorite,
            loading: favoriteLoading,
            onPressed: onFavoritePressed,
            style: AppIconButtonStyle.filled,
          );
    final badgeBackground = theme.colorScheme.surface.withValues(alpha: 0.96);
    final header = Positioned(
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
          if (favorite != null) ...[const SizedBox(width: 6), favorite],
        ],
      ),
    );

    final radius = BorderRadius.circular(spotlight ? 18 : 12);
    Widget card(bool active) => AppInkSurface(
      color: theme.colorScheme.surface,
      borderRadius: radius,
      borderSide: BorderSide(color: theme.dividerColor),
      onTap: onTap,
      onLongPress: onLongPress,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final cover = MediaQuery.disableAnimationsOf(context)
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
              room: this,
              status: statusLabel,
              unavailable: isUnavailable,
              action: action,
              favorite: favorite,
              audience: audienceText,
              audienceTooltip: audienceTooltip,
              width: constraints.maxWidth,
              minHeight: constraints.minHeight,
            );
          }
          final extra = (scale - 1).clamp(0.0, double.infinity);
          if (constraints.maxHeight < 260 + extra * 64) {
            return Stack(
              fit: StackFit.expand,
              children: [
                cover,
                _CompactRoomCard(
                  roomName: roomName,
                  description: description,
                  creatorName: creatorName,
                  audienceText: audienceText,
                  audienceTooltip: audienceTooltip,
                  stackMetadata:
                      scale > 1.5 && constraints.maxHeight >= 110 * scale,
                ),
                header,
              ],
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Stack(fit: StackFit.expand, children: [cover, header]),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      roomName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      description.trim().isEmpty
                          ? l10n.noDescription
                          : description.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 14),
                    _RoomMetadata(
                      stacked: scale > 1.5,
                      creator: _RoomCreator(
                        name: creatorName,
                        avatarUrl: creatorAvatarUrl,
                      ),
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

class _CompactRoomCard extends StatelessWidget {
  const _CompactRoomCard({
    required this.roomName,
    required this.description,
    required this.creatorName,
    required this.audienceText,
    required this.audienceTooltip,
    required this.stackMetadata,
  });

  final String roomName;
  final String description;
  final String creatorName;
  final String audienceText;
  final String audienceTooltip;
  final bool stackMetadata;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: const [
                Colors.transparent,
                Color(0xB30A090F),
                Color(0xF20A090F),
              ],
              stops: stackMetadata ? const [0, 0.30, 1] : const [0.08, 0.50, 1],
            ),
          ),
        ),
        Positioned(
          left: 12,
          right: 12,
          bottom: 11,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                roomName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (description.trim().isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(
                  description.trim(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: Colors.white.withValues(alpha: 0.90),
                  ),
                ),
              ],
              const SizedBox(height: 6),
              _RoomMetadata(
                stacked: stackMetadata,
                label: audienceText,
                tooltip: audienceTooltip,
                color: Colors.white,
                creator: Row(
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
      ],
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
    required this.roomName,
    required this.coverUrl,
    required this.spotlight,
    required this.artwork,
  });

  final String roomName;
  final String coverUrl;
  final bool spotlight;
  final SpotlightArtwork? artwork;

  @override
  Widget build(BuildContext context) {
    final fallback = spotlight
        ? const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomLeft,
                end: Alignment.topRight,
                colors: [
                  Color(0xFF13121B),
                  Color(0xFF262337),
                  Color(0xFF403653),
                ],
              ),
            ),
            child: SizedBox.expand(),
          )
        : SizedBox.expand(child: CinemaBackdrop(seed: roomName));

    Widget labeled(Widget image, String source) => Stack(
      fit: StackFit.expand,
      children: [
        image,
        Positioned(
          top: 16,
          left: 16,
          right: 16,
          child: Align(
            alignment: Alignment.topRight,
            child: AppBadge(
              label: Text(source, maxLines: 1, overflow: TextOverflow.ellipsis),
              color: Colors.white,
              backgroundColor: const Color(0xCF090911),
            ),
          ),
        ),
      ],
    );

    if (artwork case final art?) {
      final portrait = art.image.height > art.image.width;
      return labeled(
        Stack(
          fit: StackFit.expand,
          children: [
            fallback,
            RawImage(
              image: art.image,
              fit: portrait ? BoxFit.contain : BoxFit.cover,
              alignment: portrait ? Alignment.centerRight : Alignment.center,
            ),
          ],
        ),
        art.sourceLabel,
      );
    }
    if (coverUrl.isEmpty) return fallback;
    return LayoutBuilder(
      builder: (context, constraints) => AppImageThumbnail(
        url: coverUrl,
        width: constraints.maxWidth,
        height: constraints.maxHeight,
        borderRadius: BorderRadius.zero,
        errorChild: fallback,
        frameBuilder: !spotlight
            ? null
            : (context, image, frame, _) => frame == null
                  ? fallback
                  : labeled(
                      image,
                      '${context.l10n.room} · ${context.l10n.cover}',
                    ),
      ),
    );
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

  @override
  Widget build(BuildContext context) {
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 160);
    final hover = _hovered && widget.interactive;
    final card = widget.builder(hover || _focused);
    return Focus(
      canRequestFocus: false,
      onFocusChange: (value) => setState(() => _focused = value),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedContainer(
          duration: duration,
          foregroundDecoration: BoxDecoration(
            borderRadius: widget.radius,
            border: Border.all(
              width: _focused ? 3 : 1,
              color: _focused
                  ? Theme.of(context).colorScheme.primary
                  : hover
                  ? AppColors.primaryDark
                  : Colors.transparent,
            ),
          ),
          child: widget.scaleOnFocus && duration != Duration.zero
              ? AnimatedScale(
                  scale: _focused ? 1.02 : 1,
                  duration: duration,
                  child: card,
                )
              : card,
        ),
      ),
    );
  }
}

class _Spotlight extends StatelessWidget {
  const _Spotlight({
    required this.room,
    required this.cover,
    required this.favorite,
    required this.status,
    required this.unavailable,
    required this.action,
    required this.audience,
    required this.audienceTooltip,
    required this.width,
    required this.minHeight,
  });

  final CinemaRoomCard room;
  final Widget cover;
  final Widget? favorite;
  final String status;
  final bool unavailable;
  final String action;
  final String audience;
  final String audienceTooltip;
  final double width;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final wide = width >= 800;
    final small = width < 520;
    final inset = (width * 0.05).clamp(20.0, 72.0);
    final creator = room.creatorName.trim().isEmpty
        ? context.l10n.unknownCreator
        : room.creatorName.trim();
    final description = room.description.trim();
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(child: cover),
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: wide
                  ? const LinearGradient(
                      colors: [
                        Color(0xF0090911),
                        Color(0xD0090911),
                        Color(0x00090911),
                      ],
                      stops: [0, 0.46, 0.81],
                    )
                  : LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: const [
                        Color(0xFF090911),
                        Color(0xD6090911),
                        Color(0x00090911),
                      ],
                      stops:
                          room.artwork != null ||
                              room.coverUrl.isNotEmpty ||
                              MediaQuery.textScalerOf(context).scale(14) > 20
                          ? const [0, 0.75, 1]
                          : small && minHeight < 420
                          ? const [0, 0.61, 0.96]
                          : const [0, 0.40, 0.83],
                    ),
            ),
          ),
        ),
        Align(
          alignment: wide ? Alignment.centerLeft : Alignment.bottomLeft,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              inset,
              wide ? inset : minHeight * 0.30,
              inset,
              inset,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: wide ? width * 0.48 : width,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        unavailable
                            ? Icons.block_rounded
                            : room.joined
                            ? Icons.check_circle_outline_rounded
                            : room.discoveryAccess ==
                                  client_enum
                                      .RoomDiscoveryAccess
                                      .ROOM_DISCOVERY_ACCESS_PASSWORD
                            ? Icons.lock_outline_rounded
                            : Icons.meeting_room_outlined,
                        size: 17,
                        color: unavailable
                            ? const Color(0xFFFFB4AB)
                            : AppColors.primaryDark,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          [
                            status,
                            if (room.creatorBlocked)
                              context.l10n.blockedCreator,
                            if (room.details.isNotEmpty) room.details,
                          ].join('   ·   '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: text.labelLarge?.copyWith(
                            color: unavailable
                                ? const Color(0xFFFFB4AB)
                                : const Color(0xFFE0CFF8),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  SizedBox(height: small ? 8 : 14),
                  Semantics(
                    header: true,
                    child: Text(
                      room.roomName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: text.headlineLarge?.copyWith(
                        color: Colors.white,
                        height: 1.13,
                        fontSize: (width * 0.062).clamp(29.0, 60.0),
                        letterSpacing: small ? -0.5 : -1,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (description.isNotEmpty) ...[
                    SizedBox(height: small ? 8 : 14),
                    Text(
                      description,
                      maxLines: small ? 2 : 3,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyLarge?.copyWith(
                        fontSize: small ? 14 : 16,
                        height: 1.5,
                        color: const Color(0xFFE1DEE8),
                      ),
                    ),
                  ],
                  SizedBox(height: small ? 12 : 20),
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 20,
                    runSpacing: 8,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AppAvatar(
                            name: creator,
                            imageUrl: room.creatorAvatarUrl,
                            radius: 13,
                            backgroundColor: const Color(0xFF49385F),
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
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ],
                      ),
                      AppTooltip(
                        message: audienceTooltip,
                        child: AppBadge(
                          label: Text(
                            audience,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          icon: Icons.people_alt_outlined,
                          iconSize: 18,
                          textStyle: text.labelLarge,
                          backgroundColor: Colors.transparent,
                          color: const Color(0xFFE1DEE8),
                          padding: EdgeInsets.zero,
                        ),
                      ),
                    ],
                  ),
                  if (room.onTap != null || favorite != null) ...[
                    SizedBox(height: small ? 18 : 30),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (room.onTap != null)
                          AppOverlayActionButton(
                            icon: room.joined
                                ? Icons.play_arrow_rounded
                                : Icons.login_rounded,
                            label: action,
                            onPressed: room.onTap,
                            minimumSize: const Size(144, 48),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 22,
                              vertical: 12,
                            ),
                            foregroundColor: const Color(0xFF100F14),
                            backgroundColor: Colors.white,
                            borderRadius: 10,
                            textStyle: text.titleMedium?.copyWith(
                              color: const Color(0xFF100F14),
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ?favorite,
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
