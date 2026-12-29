import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PointerDeviceKind, SemanticsAction, Tristate;

import 'package:flutter/gestures.dart'
    show PointerScrollEvent, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/features/media_playback/viewer_quality.dart';
import 'package:synctv_app/features/room/application/danmaku_stream_controller.dart';
import 'package:synctv_app/l10n/app_localizations.dart';
import 'package:synctv_app/features/room/presentation/widgets/custom_video_player.dart';
import 'package:synctv_app/features/room/presentation/widgets/playback_context_menu.dart';
import 'package:synctv_app/features/room/domain/media_document_parsing.dart';
import 'package:synctv_app/features/room/presentation/widgets/playback_options_control.dart';
import 'package:synctv_app/features/room/application/player_volume_preferences_controller.dart';
import 'package:synctv_app/features/room/application/browser_autoplay_controller.dart';
import 'package:synctv_app/features/room/application/playback_overlay_preferences_controller.dart';
import 'package:synctv_app/features/media_p2p/application/p2p_media_preferences_controller.dart';
import 'package:synctv_app/features/media_p2p/domain/p2p_media_preferences.dart';
import 'package:synctv_app/features/room/application/danmaku_source.dart';
import 'package:synctv_app/features/room/application/subtitle_source.dart';
import 'package:synctv_app/features/room/application/subtitle_selection_controller.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/room/domain/playback_resource_localizer.dart';
import 'package:synctv_app/features/room/infrastructure/picture_in_picture_service.dart';
import 'package:synctv_app/features/room/domain/danmaku_model.dart';
import 'package:video_player/video_player.dart';
import 'package:synctv_app/features/room/presentation/widgets/danmaku_overlay.dart';

import '../../../../test_app.dart';

final class _EmptyDanmakuSource implements DanmakuSource {
  const _EmptyDanmakuSource();

  @override
  Future<String?> loadDocument(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async => null;

  @override
  Stream<String> openEventStream(
    Uri uri, {
    Map<String, String> headers = const {},
  }) => const Stream.empty();
}

final class _EmptySubtitleSource implements SubtitleSource {
  const _EmptySubtitleSource();

  @override
  Future<Uint8List?> load(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async => null;
}

final class _RecordingSubtitleSource implements SubtitleSource {
  _RecordingSubtitleSource([this.text = 'Subtitle']);
  final String text;
  final List<Uri> requests = [];
  final List<Map<String, String>> requestHeaders = [];

  @override
  Future<Uint8List?> load(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    requests.add(uri);
    requestHeaders.add(Map<String, String>.from(headers));
    return utf8.encode('WEBVTT\n\n00:00:00.000 --> 00:00:10.000\n$text');
  }
}

final class _BilibiliJsonSubtitleSource implements SubtitleSource {
  const _BilibiliJsonSubtitleSource();

  @override
  Future<Uint8List?> load(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async => Uint8List.fromList(
    '{"body":[{"from":1.0,"to":3.0,"content":"Bilibili subtitle"}]}'.codeUnits,
  );
}

final class _ControlledSubtitleSource implements SubtitleSource {
  final requests = <Uri>[];
  final documents = <Uri, Completer<Uint8List?>>{};

  @override
  Future<Uint8List?> load(Uri uri, {Map<String, String> headers = const {}}) {
    requests.add(uri);
    return documents.putIfAbsent(uri, Completer<Uint8List?>.new).future;
  }
}

final class _MemoryPlayerVolumeStore implements PlayerVolumePreferencesStore {
  PlayerVolumePreferenceValues values = const PlayerVolumePreferenceValues();

  @override
  Future<PlayerVolumePreferenceValues> load() async => values;

  @override
  Future<void> save(PlayerVolumePreferenceValues values) async {
    this.values = values;
  }
}

PlayerVolumePreferencesController _volumePreferences() =>
    PlayerVolumePreferencesController(store: _MemoryPlayerVolumeStore());

final class _MemoryP2pPreferencesStore implements P2pMediaPreferencesStore {
  P2pMediaPreferenceValues value = const P2pMediaPreferenceValues();

  @override
  Future<P2pMediaPreferenceValues> load() async => value;

  @override
  Future<void> save(P2pMediaPreferenceValues values) async {
    value = values;
  }
}

final class _MemoryOverlayPreferencesStore
    implements PlaybackOverlayPreferencesStore {
  PlaybackOverlayPreferenceValues value =
      const PlaybackOverlayPreferenceValues();

  @override
  Future<PlaybackOverlayPreferenceValues> load() async => value;

  @override
  Future<void> save(PlaybackOverlayPreferenceValues values) async {
    value = values;
  }
}

P2pMediaPreferencesController _p2pPreferences() =>
    P2pMediaPreferencesController(store: _MemoryP2pPreferencesStore());

PlaybackOverlayPreferencesController _overlayPreferences() =>
    PlaybackOverlayPreferencesController(
      store: _MemoryOverlayPreferencesStore(),
    );

class _RecordingVideoPlayerController extends VideoPlayerController {
  _RecordingVideoPlayerController(VideoPlayerValue initialValue)
    : super.networkUrl(Uri.parse('https://example.com/video.mp4')) {
    value = initialValue;
  }

  final List<Duration> seekPositions = [];
  Completer<void>? pendingSeek;
  Completer<void>? pendingCommand;
  var playCalls = 0;
  var pauseCalls = 0;
  Object? nextPlayError;
  final List<double> volumes = [];
  final List<double> playbackSpeeds = [];

  @override
  Future<void> seekTo(Duration position) async {
    seekPositions.add(position);
    if (pendingSeek case final gate?) await gate.future;
    value = value.copyWith(position: position, isCompleted: false);
  }

  @override
  Future<void> play() async {
    playCalls++;
    if (nextPlayError case final error?) {
      nextPlayError = null;
      throw error;
    }
    value = value.copyWith(isPlaying: true, isCompleted: false);
    if (pendingCommand case final gate?) await gate.future;
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    value = value.copyWith(isPlaying: false);
    if (pendingCommand case final gate?) await gate.future;
  }

  @override
  Future<void> setVolume(double volume) async {
    volumes.add(volume);
    value = value.copyWith(volume: volume);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    playbackSpeeds.add(speed);
    value = value.copyWith(playbackSpeed: speed);
    if (pendingCommand case final gate?) await gate.future;
  }
}

/// Spawned isolates do not complete inside fake async; parse inline instead.
Future<R> parseInline<Q, R>(R Function(Q) callback, Q message) async =>
    callback(message);

/// Reads the controls layer's ignoring flag through a dynamic access; the
/// widget type is private to the player library.
bool _bottomBarVisible(WidgetTester tester) {
  final dynamic layer = tester.widget(
    find.byKey(const Key('playback_controls_layer')),
  );
  return !layer.ignoring;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    // Most tooltip assertions below use English. Individual players can
    // still request another locale regardless of the browser's language.
    binding.platformDispatcher.localesTestValue = const [Locale('en')];
    addTearDown(binding.platformDispatcher.clearLocalesTestValue);
    documentParseRunner = parseInline;
  });

  testWidgets(
    'subtitle choices survive player replacement and stay resource scoped',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final selection = SubtitleSelectionController();
      addTearDown(selection.dispose);
      final source = _RecordingSubtitleSource();
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          position: Duration(seconds: 2),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);
      final volume = _volumePreferences();

      Future<void> mount(int generation, {String resource = 'first'}) async {
        await tester.pumpWidget(
          MaterialApp(
            builder: buildThemedTestApp,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: CustomVideoPlayer(
                key: ValueKey(generation),
                volumePreferences: volume,
                subtitleSource: source,
                subtitleSelection: selection,
                controller: controller,
                title: 'Video',
                playbackResourceIdentity: resource,
                interactionMode: VideoPlayerInteractionMode.desktop,
                subtitles: const {
                  'en': {
                    'name': 'English',
                    'url': 'https://example.test/en.vtt',
                  },
                  'fr': {
                    'name': 'French',
                    'url': 'https://example.test/fr.vtt',
                  },
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      Future<void> choose(String label) async {
        await tester.tap(find.byKey(const Key('playback_subtitles_button')));
        await tester.pumpAndSettle();
        final selected = label == 'French' ? 'English' : 'French';
        for (final choice in [selected, label]) {
          final semantics = tester.getSemantics(find.bySemanticsLabel(choice));
          expect(
            semantics.getSemanticsData().flagsCollection.isSelected,
            choice == selected ? Tristate.isTrue : Tristate.isFalse,
            reason: choice,
          );
        }
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await mount(0);

      expect(source.requests.last.path, '/en.vtt');
      await choose('French');
      expect(source.requests.last.path, '/fr.vtt');
      await mount(1);
      expect(source.requests.last.path, '/fr.vtt');
      expect(find.text('Subtitle'), findsOneWidget);
      await choose('Turn off subtitles');
      final requestCount = source.requests.length;
      await mount(2);
      expect(source.requests.length, requestCount);
      expect(find.text('Subtitle'), findsNothing);
      await mount(3, resource: 'second');
      expect(source.requests.last.path, '/en.vtt');
      expect(find.text('Subtitle'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('player controls stay visible in ${brightness.name} theme', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1200, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          themeMode: brightness == Brightness.dark
              ? ThemeMode.dark
              : ThemeMode.light,
          builder: buildThemedTestApp,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SizedBox(
              width: 1000,
              height: 560,
              child: CustomVideoPlayer(
                volumePreferences: _volumePreferences(),
                subtitleSource: const _EmptySubtitleSource(),
                controller: controller,
                title: 'Video',
                interactionMode: VideoPlayerInteractionMode.desktop,
                subtitles: const {
                  'en': {'name': 'English'},
                },
                onSync: () {},
                onToggleFullScreen: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      for (final key in [
        const Key('desktop_volume_button'),
        const Key('playback_sync_button'),
        const Key('playback_subtitles_button'),
        const Key('playback_fullscreen_button'),
      ]) {
        final iconButton = tester.widget<IconButton>(
          find.descendant(
            of: find.byKey(key),
            matching: find.byType(IconButton),
          ),
        );
        expect(
          iconButton.style?.foregroundColor?.resolve(const {}),
          Colors.white,
        );
      }
    });
  }

  testWidgets('fullscreen changes orientation and restores system defaults', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        calls.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
      ),
    );
    addTearDown(controller.dispose);

    Widget player(bool fullscreen) => MaterialApp(
      builder: buildThemedTestApp,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: CustomVideoPlayer(
        key: const Key('player'),
        volumePreferences: _volumePreferences(),
        subtitleSource: const _EmptySubtitleSource(),
        controller: controller,
        title: 'Video',
        isFullScreen: fullscreen,
      ),
    );

    await tester.pumpWidget(player(false));
    calls.clear();
    await tester.pumpWidget(player(true));
    await tester.pump();

    expect(
      calls.where(
        (call) => call.method == 'SystemChrome.setPreferredOrientations',
      ),
      isNotEmpty,
    );
    expect(
      calls.any(
        (call) =>
            call.method == 'SystemChrome.setPreferredOrientations' &&
            (call.arguments as List).contains(
              'DeviceOrientation.landscapeLeft',
            ),
      ),
      isTrue,
    );

    calls.clear();
    await tester.pumpWidget(player(false));
    await tester.pump();
    expect(
      calls.any(
        (call) =>
            call.method == 'SystemChrome.setPreferredOrientations' &&
            (call.arguments as List).isEmpty,
      ),
      isTrue,
    );
  });

  test('picture-in-picture selects a supported platform backend', () {
    expect(
      pictureInPictureBackendForPlatform(TargetPlatform.android),
      PictureInPictureBackend.android,
    );
    expect(
      pictureInPictureBackendForPlatform(TargetPlatform.iOS),
      PictureInPictureBackend.unavailable,
    );
    for (final platform in [
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    ]) {
      expect(
        pictureInPictureBackendForPlatform(platform),
        PictureInPictureBackend.desktopWindow,
      );
    }
    expect(
      pictureInPictureBackendForPlatform(TargetPlatform.android, isWeb: true),
      PictureInPictureBackend.web,
    );
  });

  test('mobile platforms use gesture-only player interaction', () {
    expect(
      videoPlayerInteractionModeForPlatform(TargetPlatform.android),
      VideoPlayerInteractionMode.mobile,
    );
    expect(
      videoPlayerInteractionModeForPlatform(TargetPlatform.iOS),
      VideoPlayerInteractionMode.mobile,
    );
  });

  test('desktop platforms use pointer player interaction', () {
    for (final platform in [
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.fuchsia,
    ]) {
      expect(
        videoPlayerInteractionModeForPlatform(platform),
        VideoPlayerInteractionMode.desktop,
      );
    }
  });

  test('playback speed menu orders slower speeds toward the bottom', () {
    expect(playerPlaybackSpeedOptions, [2.0, 1.5, 1.25, 1.0, 0.75, 0.5]);
  });

  test('narrow playback controls retain only essential visible actions', () {
    final visibility = PlayerControlVisibility.forWidth(300, desktop: true);

    expect(visibility.showTime, isTrue);
    expect(visibility.showFullscreen, isTrue);
    expect(visibility.showVolume, isFalse);
    expect(visibility.showSync, isFalse);
    expect(visibility.showExtraControls, isFalse);
    expect(visibility.showSpeed, isFalse);
    expect(visibility.showVideoDanmaku, isFalse);
    expect(visibility.showChatDanmaku, isFalse);
    expect(visibility.showSubtitles, isFalse);
    expect(visibility.showPictureInPicture, isFalse);
    expect(visibility.showSettings, isFalse);
  });

  test('medium playback controls prioritize fullscreen volume and sync', () {
    final visibility = PlayerControlVisibility.forWidth(550, desktop: true);

    expect(visibility.showTime, isTrue);
    expect(visibility.showFullscreen, isTrue);
    expect(visibility.showVolume, isTrue);
    expect(visibility.showSync, isTrue);
    expect(visibility.showExtraControls, isFalse);
    expect(visibility.showSpeed, isFalse);
    expect(visibility.showSettings, isTrue);
  });

  test('wide playback controls expose all secondary actions', () {
    final visibility = PlayerControlVisibility.forWidth(1000, desktop: true);

    expect(visibility.showTime, isTrue);
    expect(visibility.showFullscreen, isTrue);
    expect(visibility.showVolume, isTrue);
    expect(visibility.showSync, isTrue);
    expect(visibility.showExtraControls, isTrue);
    expect(visibility.showSpeed, isTrue);
    expect(visibility.showVideoDanmaku, isTrue);
    expect(visibility.showChatDanmaku, isFalse);
    expect(visibility.showSubtitles, isTrue);
    expect(visibility.showPictureInPicture, isTrue);
    expect(visibility.showSendDanmaku, isTrue);
    expect(visibility.showSettings, isTrue);
  });

  test('subtitle text removes WebVTT inline timing and style tags', () {
    expect(
      sanitizeSubtitleText(
        'comes out of the box\noff<00:23:35.919><c> industry</c>'
        '<00:23:36.480><c> adoption</c>',
      ),
      'comes out of the box\noff industry adoption',
    );
  });

  test('subtitle labels prefer user-facing metadata over internal keys', () {
    expect(
      subtitleDisplayLabel('sub_0', {
        'name': 'English (auto-generated)',
        'language': 'en',
      }),
      'English (auto-generated)',
    );
    expect(
      subtitleDisplayLabel('sub_1', {'name': '', 'language': 'zh-Hans'}),
      'zh-Hans',
    );
    expect(subtitleDisplayLabel('sub_2', const {}), 'sub_2');
  });

  test('live playback position includes elapsed time without a duration', () {
    expect(
      playbackPositionLabel(
        isLive: true,
        position: const Duration(hours: 1, minutes: 2, seconds: 3),
        liveLabel: 'Live',
      ),
      'Live · 01:02:03',
    );
    expect(
      livePlaybackPosition(
        playerPosition: const Duration(seconds: 12),
        liveStartedAt: 1785919599,
        now: DateTime.fromMillisecondsSinceEpoch(
          1785937599 * 1000,
          isUtc: true,
        ),
      ),
      const Duration(hours: 5),
    );
    expect(
      livePlaybackPosition(
        playerPosition: const Duration(seconds: 12),
        liveStartedAt: null,
        now: DateTime.fromMillisecondsSinceEpoch(1785937599 * 1000),
      ),
      const Duration(seconds: 12),
    );
  });

  test('completed VOD playback restarts within the EOF tolerance', () {
    final value = VideoPlayerValue(
      duration: const Duration(seconds: 30),
      position: const Duration(milliseconds: 29900),
      isInitialized: true,
    );

    expect(shouldRestartCompletedPlayback(value, isLive: false), isTrue);
    expect(shouldRestartCompletedPlayback(value, isLive: true), isFalse);
  });

  test('active VOD playback resumes from its current position', () {
    final value = VideoPlayerValue(
      duration: const Duration(seconds: 30),
      position: const Duration(seconds: 20),
      isInitialized: true,
    );

    expect(shouldRestartCompletedPlayback(value, isLive: false), isFalse);
  });

  test(
    'seek resumes an EOF-stopped player when room playback is active',
    () async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(seconds: 30),
          position: Duration(seconds: 30),
          isInitialized: true,
          isCompleted: true,
        ),
      );

      await seekVideoPlayback(
        controller,
        position: const Duration(seconds: 10),
        expectedToBePlaying: true,
      );

      expect(controller.seekPositions, [const Duration(seconds: 10)]);
      expect(controller.playCalls, 1);
      expect(controller.pauseCalls, 0);
      expect(controller.value.isPlaying, isTrue);
    },
  );

  test(
    'seek keeps local playback paused when room playback is paused',
    () async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(seconds: 30),
          position: Duration(seconds: 5),
          isInitialized: true,
          isPlaying: true,
        ),
      );

      await seekVideoPlayback(
        controller,
        position: const Duration(seconds: 10),
        expectedToBePlaying: false,
      );

      expect(controller.seekPositions, [const Duration(seconds: 10)]);
      expect(controller.playCalls, 0);
      expect(controller.pauseCalls, 1);
      expect(controller.value.isPlaying, isFalse);
    },
  );

  group('delayed seeks', () {
    late _RecordingVideoPlayerController controller;
    late DanmakuController danmaku;
    late List<Duration> reported;

    _RecordingVideoPlayerController player(int seconds) {
      final value = _RecordingVideoPlayerController(
        VideoPlayerValue(
          duration: const Duration(minutes: 10),
          position: Duration(seconds: seconds),
          isInitialized: true,
          isPlaying: true,
          size: const Size(1920, 1080),
        ),
      );
      addTearDown(value.dispose);
      return value;
    }

    setUp(() {
      controller = player(25);
      danmaku = DanmakuController(const _EmptyDanmakuSource());
      addTearDown(danmaku.dispose);
      reported = [];
    });

    Widget app({
      String entry = 'A',
      bool enabled = true,
      bool pip = false,
      ThemeData? theme,
    }) => MaterialApp(
      theme: theme,
      builder: buildThemedTestApp,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: pip
          ? PictureInPicturePlaybackSurface(
              controller: controller,
              danmakuController: danmaku,
              emptyState: const SizedBox.shrink(),
              canControlPlayback: enabled,
              playbackResourceIdentity: entry,
              onSeek: reported.add,
            )
          : CustomVideoPlayer(
              controller: controller,
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              title: 'Movie',
              playbackResourceIdentity: entry,
              canControlPlayback: enabled,
              onUserSeek: reported.add,
            ),
    );

    Slider timeline(WidgetTester tester, {bool pip = false}) => tester.widget(
      pip
          ? find.byKey(const Key('picture_in_picture_progress_slider'))
          : find.descendant(
              of: find.byKey(const Key('playback_progress_slider')),
              matching: find.byType(Slider),
            ),
    );

    Completer<void> drag(
      WidgetTester tester,
      double value, {
      bool pip = false,
    }) {
      final gate = controller.pendingSeek = Completer<void>();
      final slider = timeline(tester, pip: pip);
      slider.onChangeStart!(slider.value);
      slider.onChanged!(value);
      slider.onChangeEnd!(value);
      return gate;
    }

    final target = find.byKey(const Key('playback_seek_target'));

    testWidgets('a slow seek shows the requested time until playback resumes', (
      tester,
    ) async {
      await tester.pumpWidget(app());
      final gate = drag(tester, 121700);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 399));
      expect(target, findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      expect(tester.widget<Text>(target).data, '02:01');
      expect(find.byKey(const Key('playback_time_preview')), findsNothing);
      expect(controller.value.position, const Duration(seconds: 25));
      expect(reported, isEmpty);

      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 24));
      controller.value = controller.value.copyWith(isBuffering: true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(tester.widget<Text>(target).data, '02:01');
      expect(reported, [const Duration(milliseconds: 121700)]);

      controller.value = controller.value.copyWith(isBuffering: false);
      await tester.pump();
      expect(target, findsNothing);
      controller.value = controller.value.copyWith(
        position: const Duration(seconds: 127),
        isBuffering: true,
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(target, findsNothing);
      expect(find.byKey(const Key('playback_buffering')), findsOneWidget);
    });

    testWidgets(
      'a second seek replaces a stalled target without a stray command',
      (tester) async {
        await tester.pumpWidget(app());
        final older = drag(tester, 45000);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(tester.widget<Text>(target).data, '00:45');
        final latest = drag(tester, 285000);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(tester.widget<Text>(target).data, '04:45');
        older.complete();
        await tester.pump();
        expect(timeline(tester).value, 285000);
        expect(tester.widget<Text>(target).data, '04:45');
        expect(reported, isEmpty);
        latest.complete();
        await tester.pump();
        expect(reported, [const Duration(seconds: 285)]);
        expect(target, findsNothing);
      },
    );

    testWidgets('permission and episode changes retire pending time feedback', (
      tester,
    ) async {
      await tester.pumpWidget(app());
      for (final updated in [app(enabled: false), app(entry: 'B')]) {
        await tester.pumpWidget(app());
        final gate = drag(tester, 78000);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(target, findsOneWidget);
        await tester.pumpWidget(updated);
        expect(target, findsNothing);
        gate.complete();
        await tester.pump();
        expect(target, findsNothing);
        expect(reported, isEmpty);
      }
    });

    testWidgets('a failed seek releases the preview and accepts another seek', (
      tester,
    ) async {
      await tester.pumpWidget(app());
      final failed = drag(tester, 56000);
      await tester.pump();
      expect(timeline(tester).value, 56000);
      failed.completeError(StateError('sensitive source information'));
      await tester.pump();
      controller.value = controller.value.copyWith(
        position: const Duration(seconds: 27),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('sensitive source'), findsNothing);
      expect(find.text('Operation failed: Playback progress'), findsOneWidget);
      expect(timeline(tester).value, 27000);
      expect(reported, isEmpty);
      await tester.pump(const Duration(seconds: 5));
      expect(_bottomBarVisible(tester), isFalse);
      drag(tester, 78000).complete();
      await tester.pump();
      expect(reported, [const Duration(seconds: 78)]);
      expect(tester.takeException(), isNull);
    });

    for (final change in [
      'controller',
      'attachment',
      'permission',
      'dispose',
    ]) {
      testWidgets('a late seek cannot act after a $change change', (
        tester,
      ) async {
        await tester.pumpWidget(app());
        final old = controller;
        final pending = drag(tester, 56000);
        await tester.pump();
        old.value = old.value.copyWith(isPlaying: false);
        if (change == 'controller') controller = player(4);
        await tester.pumpWidget(
          change == 'dispose'
              ? const SizedBox()
              : app(
                  entry: change == 'attachment' ? 'B' : 'A',
                  enabled: change != 'permission',
                ),
        );
        if (change != 'dispose') {
          expect(
            timeline(tester).value,
            controller.value.position.inMilliseconds,
          );
        }
        pending.complete();
        await tester.pump();
        expect(old.playCalls, 0);
        expect(reported, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'completing an older request does not clear the latest preview',
      (tester) async {
        await tester.pumpWidget(app());
        final first = drag(tester, 56000);
        final second = drag(tester, 90000);
        first.complete();
        await tester.pump();
        await tester.pump();
        expect(timeline(tester).value, 90000);
        expect(reported, isEmpty);
        second.complete();
        await tester.pump();
        expect(reported, [const Duration(seconds: 90)]);
      },
    );

    testWidgets('a touch gesture survives a theme change but not a new movie', (
      tester,
    ) async {
      final target = find.byKey(const Key('playback_seek_target'));
      Future<TestGesture> scrub() async {
        final gesture = await tester.startGesture(const Offset(200, 200));
        await gesture.moveBy(const Offset(30, 0));
        await gesture.moveBy(const Offset(70, 0));
        await tester.pump();
        expect(target, findsOneWidget);
        return gesture;
      }

      await tester.pumpWidget(app(theme: ThemeData.light()));
      final first = await scrub();
      final position = timeline(tester).value;
      await tester.pumpWidget(app(theme: ThemeData.dark()));
      await tester.pump(const Duration(milliseconds: 300));
      expect(timeline(tester).value, position);
      expect(reported, isEmpty);
      await first.up();
      await tester.pump();
      expect(reported, [Duration(milliseconds: position.round())]);

      final second = await scrub();
      await tester.pumpWidget(app(entry: 'B', theme: ThemeData.dark()));
      await second.moveBy(const Offset(30, 0));
      await second.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(target, findsNothing);
      expect(reported, [Duration(milliseconds: position.round())]);
      expect(controller.seekPositions, reported);
    });

    testWidgets('changing the entry while dragging discards the old release', (
      tester,
    ) async {
      await tester.pumpWidget(app());
      final slider = timeline(tester);
      slider.onChangeStart!(slider.value);
      slider.onChanged!(56000);
      await tester.pumpWidget(app(entry: 'B'));
      slider.onChanged!(58000);
      slider.onChangeEnd!(58000);
      await tester.pump();
      expect(controller.seekPositions, isEmpty);
      expect(timeline(tester).value, 25000);
    });

    testWidgets(
      'picture-in-picture ignores stale failures after an entry change',
      (tester) async {
        await tester.pumpWidget(app(pip: true));
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(
          tester.getCenter(find.byKey(const Key('picture_in_picture_surface'))),
        );
        await tester.pump();
        final pending = drag(tester, 56, pip: true);
        await tester.pump();
        expect(timeline(tester, pip: true).value, 56);
        await tester.pumpWidget(app(pip: true, entry: 'B'));
        pending.completeError(StateError('old media'));
        await tester.pump();
        expect(timeline(tester, pip: true).value, 25);
        expect(reported, isEmpty);
        expect(find.textContaining('Operation failed'), findsNothing);
        drag(tester, 32, pip: true).complete();
        await tester.pump();
        expect(reported, [const Duration(seconds: 32)]);
        await mouse.removePointer();
      },
    );
  });

  group('long original quality stalls', () {
    final action = find.byKey(const Key('playback_switch_smooth'));
    late _RecordingVideoPlayerController controller;
    late List<ViewerQuality> selected;

    _RecordingVideoPlayerController createPlayer() {
      final player = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 4),
          position: Duration(seconds: 12),
          isInitialized: true,
          isPlaying: true,
          size: Size(1280, 720),
        ),
      );
      addTearDown(player.dispose);
      return player;
    }

    setUp(() {
      controller = createPlayer();
      selected = [];
    });

    Widget app({
      ViewerQuality? quality = ViewerQuality.original,
      String entry = 'one',
      bool control = true,
      bool live = false,
      bool desktop = false,
      bool chinese = false,
      VoidCallback? reload,
      ValueChanged<Duration>? onSeek,
    }) => MaterialApp(
      locale: Locale(chinese ? 'zh' : 'en'),
      builder: buildThemedTestApp,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: CustomVideoPlayer(
        controller: controller,
        volumePreferences: _volumePreferences(),
        subtitleSource: const _EmptySubtitleSource(),
        title: 'Weekend movie',
        playbackResourceIdentity: entry,
        onReloadPlayback: reload,
        onUserSeek: onSeek,
        canControlPlayback: control,
        isLive: live,
        interactionMode: desktop
            ? VideoPlayerInteractionMode.desktop
            : VideoPlayerInteractionMode.mobile,
        viewerQuality: quality == null
            ? null
            : (selected: quality, onSelected: selected.add),
      ),
    );

    void buffering(bool value) {
      controller.value = controller.value.copyWith(isBuffering: value);
    }

    final options = find.byKey(const Key('playback_wait_options'));

    Future<void> playSecond(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        controller.value = controller.value.copyWith(
          position:
              controller.value.position + const Duration(milliseconds: 100),
        );
      }
      await tester.pump();
    }

    for (final desktop in [true, false]) {
      testWidgets(
        'stalled clock survives short seek recoveries, desktop=$desktop',
        (tester) async {
          await tester.binding.setSurfaceSize(
            desktop ? const Size(1080, 608) : const Size(568, 260),
          );
          addTearDown(() => tester.binding.setSurfaceSize(null));
          await tester.pumpWidget(app(desktop: desktop, control: false));
          await playSecond(tester);
          for (var i = 0; i < 3; i++) {
            buffering(true);
            await tester.pump(const Duration(milliseconds: 3600));
            expect(action, findsNothing);
            buffering(false);
            await tester.pump(const Duration(milliseconds: 100));
            controller.value = controller.value.copyWith(
              position:
                  controller.value.position + const Duration(milliseconds: 100),
            );
            await tester.pump(const Duration(milliseconds: 299));
            controller.value = controller.value.copyWith(
              position: controller.value.position + const Duration(seconds: 4),
            );
            expect(action, findsNothing);
            await tester.pump(const Duration(milliseconds: 1));
          }
          buffering(true);
          await tester.pump();
          expect(action.hitTestable(), findsOneWidget);
          expect(options, findsNothing);
          expect(selected, isEmpty);
          final callback = tester
              .widget<AppOverlayActionButton>(action)
              .onPressed!;
          buffering(false);
          await tester.pump(const Duration(milliseconds: 50));
          expect(action.hitTestable(), findsOneWidget);
          buffering(true);
          await tester.pump();
          await tester.tap(
            action,
            kind: desktop ? PointerDeviceKind.mouse : PointerDeviceKind.touch,
          );
          callback();
          await tester.pump(const Duration(seconds: 30));
          expect(selected, [ViewerQuality.smooth]);
          expect(action, findsNothing);
          expect(controller.seekPositions, isEmpty);
          expect(controller.pauseCalls, 0);
          expect(controller.playCalls, 0);
          expect(controller.playbackSpeeds, isEmpty);
        },
      );
    }

    testWidgets(
      'stalled clock without a waiting event clears on sustained motion',
      (tester) async {
        await tester.pumpWidget(app());
        await tester.pump(const Duration(seconds: 20));
        expect(action, findsNothing);
        await playSecond(tester);
        await tester.pump(const Duration(milliseconds: 11999));
        expect(action, findsNothing);
        await tester.pump(const Duration(milliseconds: 1));
        expect(action.hitTestable(), findsOneWidget);
        final stale = tester.widget<AppOverlayActionButton>(action).onPressed!;
        await playSecond(tester);
        expect(action, findsNothing);
        stale();
        expect(selected, isEmpty);
        await tester.pump(const Duration(seconds: 12));
        expect(action.hitTestable(), findsOneWidget);
        await tester.pumpWidget(app(entry: 'two'));
        stale();
        await tester.pump(const Duration(seconds: 14));
        expect(selected, isEmpty);
        expect(action, findsNothing);
      },
    );

    for (final change in [
      'pause',
      'live',
      'quality',
      'replacement',
      'permission',
      'attachment',
      'dispose',
    ]) {
      testWidgets('stalled clock invalidates a pending offer on $change', (
        tester,
      ) async {
        await tester.pumpWidget(app());
        await playSecond(tester);
        await tester.pump(const Duration(seconds: 11));
        if (change == 'pause') await controller.pause();
        if (change == 'replacement') controller = createPlayer();
        await tester.pumpWidget(
          change == 'dispose'
              ? const SizedBox()
              : app(
                  live: change == 'live',
                  quality: change == 'quality'
                      ? ViewerQuality.adaptive
                      : ViewerQuality.original,
                  control: change != 'permission',
                  entry: change == 'attachment' ? 'two' : 'one',
                ),
        );
        await tester.pump(const Duration(seconds: 14));
        expect(action, findsNothing);
        expect(selected, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'paused wait offers a local choice without taking playback control',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(280, 158));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        controller.value = controller.value.copyWith(
          position: Duration.zero,
          isPlaying: false,
          isBuffering: true,
        );
        await tester.pumpWidget(app(control: false, chinese: true));
        await tester.pump(const Duration(milliseconds: 399));
        expect(find.text('缓冲中'), findsNothing);
        await tester.pump(const Duration(milliseconds: 1));
        expect(find.text('缓冲中'), findsOneWidget);
        expect(find.bySemanticsLabel('缓冲中'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 7599));
        expect(options, findsNothing);
        await tester.pump(const Duration(milliseconds: 1));
        expect(options.hitTestable(), findsOneWidget);
        expect(tester.getSize(options).height, greaterThanOrEqualTo(44));
        expect(
          tester.getRect(options).overlaps(tester.getRect(find.text('缓冲中'))),
          isFalse,
        );
        expect(action, findsNothing);
        await tester.tap(options);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(selected, isEmpty);
        final smooth = find.byKey(const Key('playback_quality_smooth'));
        await tester.ensureVisible(smooth);
        await tester.pump();
        await tester.tap(smooth);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(selected, [ViewerQuality.smooth]);
        expect(controller.playCalls, 0);
        expect(controller.pauseCalls, 0);
        expect(controller.seekPositions, isEmpty);
        buffering(false);
        await tester.pump();
        expect(options, findsNothing);
        expect(find.text('缓冲中'), findsNothing);
      },
    );

    testWidgets('paused wait keeps focus on the active quality choice', (
      tester,
    ) async {
      controller.value = controller.value.copyWith(
        isPlaying: false,
        isBuffering: true,
      );
      await tester.pumpWidget(app(desktop: true, chinese: true));
      await tester.pump(const Duration(seconds: 8));
      await tester.pump();
      final shortcut = find.bySemanticsLabel('画质');
      expect(shortcut, findsOneWidget);
      final focus = tester.getSemantics(shortcut);
      for (var i = 0; i < 20; i++) {
        if (focus.getSemanticsData().flagsCollection.isFocused ==
            Tristate.isTrue) {
          break;
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.pump();
      }
      expect(
        focus.getSemanticsData().flagsCollection.isFocused,
        Tristate.isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      for (final label in ['原画', '自动', '流畅 480p']) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.pump();
        final item = find.bySemanticsLabel(label);
        expect(item, findsOneWidget);
        final data = tester.getSemantics(item).getSemanticsData();
        expect(data.flagsCollection.isFocused, Tristate.isTrue, reason: label);
        expect(data.hasAction(SemanticsAction.tap), isTrue);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(selected, [ViewerQuality.smooth]);
      expect(controller.playCalls, 0);
      expect(controller.seekPositions, isEmpty);
    });

    testWidgets(
      'pending wait starts after release and ignores a replaced seek',
      (tester) async {
        final reported = <Duration>[];
        controller.value = controller.value.copyWith(isPlaying: false);
        final gate = controller.pendingSeek = Completer<void>();
        await tester.pumpWidget(app(onSeek: reported.add));
        final slider = tester.widget<Slider>(
          find.descendant(
            of: find.byKey(const Key('playback_progress_slider')),
            matching: find.byType(Slider),
          ),
        );
        slider.onChangeStart!(slider.value);
        buffering(true);
        await tester.pump();
        await tester.pump(const Duration(seconds: 10));
        expect(options, findsNothing);
        buffering(false);
        slider.onChangeEnd!(78000);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 7999));
        expect(options, findsNothing);
        await tester.pump(const Duration(milliseconds: 1));
        expect(options.hitTestable(), findsOneWidget);
        expect(action, findsNothing);
        expect(find.byKey(const Key('playback_seek_target')), findsOneWidget);
        expect(reported, isEmpty);
        await tester.tap(options);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byKey(const Key('playback_quality_smooth')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(selected, [ViewerQuality.smooth]);
        controller = createPlayer();
        await tester.pumpWidget(
          app(quality: ViewerQuality.smooth, onSeek: reported.add),
        );
        gate.complete();
        await tester.pump();
        expect(options, findsNothing);
        expect(reported, isEmpty);
        expect(controller.seekPositions, isEmpty);
      },
    );

    testWidgets('paused wait exposes retry only while the source is stalled', (
      tester,
    ) async {
      var attempts = 0;
      controller.value = controller.value.copyWith(
        isPlaying: false,
        isBuffering: true,
      );
      await tester.pumpWidget(app(quality: null, reload: () => attempts++));
      await tester.pump(const Duration(seconds: 8));
      expect(options.hitTestable(), findsOneWidget);
      expect(find.text('Buffering'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      final retry = tester.widget<AppOverlayActionButton>(options).onPressed!;
      await tester.tap(options);
      await tester.pump();
      expect(attempts, 1);
      buffering(false);
      await tester.pump();
      retry();
      expect(attempts, 1);
      expect(options, findsNothing);
      expect(controller.playCalls, 0);
      expect(controller.seekPositions, isEmpty);
    });

    for (final desktop in [true, false]) {
      testWidgets(
        'extended initial buffering opens only local choices on ${desktop ? 'desktop' : 'touch'}',
        (tester) async {
          await tester.binding.setSurfaceSize(
            desktop ? const Size(1080, 608) : const Size(320, 180),
          );
          addTearDown(() => tester.binding.setSurfaceSize(null));
          controller.value = controller.value.copyWith(
            position: Duration.zero,
            isBuffering: true,
          );
          await tester.pumpWidget(app(desktop: desktop, control: false));
          await tester.pump(const Duration(milliseconds: 7999));
          expect(options, findsNothing);
          await tester.pump(const Duration(milliseconds: 1));
          expect(action, findsNothing);
          expect(options.hitTestable(), findsOneWidget);
          expect(selected, isEmpty);
          await tester.tap(options);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.byKey(const Key('free_mode_toggle')), findsNothing);
          expect(selected, isEmpty);
          await tester.tap(find.byKey(const Key('playback_quality_smooth')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(selected, [ViewerQuality.smooth]);
          expect(controller.pauseCalls, 0);
          expect(controller.seekPositions, isEmpty);
        },
      );
    }

    testWidgets(
      'a stalled scrub can expose choices once the gesture has finished',
      (tester) async {
        await tester.pumpWidget(app());
        final slider = tester.widget<Slider>(
          find.descendant(
            of: find.byKey(const Key('playback_progress_slider')),
            matching: find.byType(Slider),
          ),
        );
        slider.onChangeStart!(slider.value);
        buffering(true);
        await tester.pump(const Duration(seconds: 10));
        expect(options, findsNothing);
        slider.onChangeEnd!(78000);
        await tester.pump();
        await tester.pump(const Duration(seconds: 8));
        expect(options.hitTestable(), findsOneWidget);
        expect(action, findsNothing);
        buffering(false);
        await tester.pump();
        expect(options, findsNothing);
        expect(selected, isEmpty);
      },
    );

    for (final change in [
      'recovery',
      'pause',
      'attachment',
      'unavailable',
      'live',
    ]) {
      testWidgets('the long wait shortcut is inert after $change', (
        tester,
      ) async {
        buffering(true);
        await tester.pumpWidget(app());
        await tester.pump(const Duration(seconds: 8));
        final shortcut = tester
            .widget<AppOverlayActionButton>(options)
            .onPressed!;
        if (change == 'recovery') buffering(false);
        if (change == 'pause') await controller.pause();
        await tester.pumpWidget(
          app(
            entry: change == 'attachment' ? 'two' : 'one',
            quality: change == 'unavailable' ? null : ViewerQuality.original,
            live: change == 'live',
          ),
        );
        expect(options, findsNothing);
        shortcut();
        await tester.pump();
        expect(
          find.byKey(const Key('playback_overflow_controls')),
          findsNothing,
        );
        expect(selected, isEmpty);
      });
    }

    testWidgets(
      'an open quality menu does not select a choice for a new episode',
      (tester) async {
        buffering(true);
        await tester.pumpWidget(app());
        await tester.pump(const Duration(seconds: 8));
        await tester.tap(options);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpWidget(app(entry: 'two'));
        await tester.tap(find.byKey(const Key('playback_quality_smooth')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(selected, isEmpty);
      },
    );

    testWidgets('a local original attempt can offer smooth without switching', (
      tester,
    ) async {
      await tester.pumpWidget(
        app(quality: ViewerQuality.browserOriginal, control: false),
      );
      buffering(true);
      await tester.pump(const Duration(seconds: 5));
      expect(action, findsOneWidget);
      expect(selected, isEmpty);
      await tester.tap(action);
      await tester.pump();
      expect(selected, [ViewerQuality.smooth]);
      expect(controller.pauseCalls, 0);
      expect(controller.seekPositions, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'five seconds of continuous waiting offers a single local action at 320',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(320, 180));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(app(chinese: true, control: false));
        buffering(true);
        await tester.pump(const Duration(milliseconds: 4999));
        expect(action, findsNothing);
        buffering(false);
        buffering(true);
        await tester.pump(const Duration(milliseconds: 4999));
        expect(action, findsNothing);
        await tester.pump(const Duration(milliseconds: 1));
        expect(action.hitTestable(), findsOneWidget);
        expect(find.text('切至流畅'), findsOneWidget);
        expect(selected, isEmpty);
        final button = tester.getRect(action);
        expect(button.right, lessThanOrEqualTo(320));
        expect(button.left, greaterThan(180));
        expect(button.bottom, lessThanOrEqualTo(180));
        await tester.tapAt(const Offset(16, 72));
        await tester.pump();
        expect(_bottomBarVisible(tester), isTrue);
        expect(tester.getRect(action).bottom, lessThanOrEqualTo(96));
        final callback = tester
            .widget<AppOverlayActionButton>(action)
            .onPressed!;
        await tester.tap(action);
        callback();
        await tester.pump(const Duration(seconds: 10));
        expect(selected, [ViewerQuality.smooth]);
        expect(controller.pauseCalls, 0);
        expect(controller.seekPositions, isEmpty);
        expect(action, findsNothing);
        buffering(false);
        buffering(true);
        await tester.pump(const Duration(seconds: 5));
        callback();
        expect(selected, [ViewerQuality.smooth]);
        expect(action, findsOneWidget);
        buffering(false);
        await tester.pump();
        expect(action, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'the local quality action accepts the keyboard without pausing',
      (tester) async {
        await tester.pumpWidget(app(desktop: true));
        buffering(true);
        await tester.pump(const Duration(seconds: 5));
        final label = find.text('Use 480p');
        Focus.of(tester.element(label)).requestFocus();
        await tester.pump();
        expect(action.hitTestable(), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(selected, [ViewerQuality.smooth]);
        expect(controller.pauseCalls, 0);
        expect(action, findsNothing);
      },
    );

    testWidgets(
      'initial waiting, pause, live and other quality settings never suggest a switch',
      (tester) async {
        buffering(true);
        await tester.pumpWidget(app());
        await tester.pump(const Duration(seconds: 6));
        expect(action, findsNothing);
        for (final quality in [
          null,
          ViewerQuality.adaptive,
          ViewerQuality.smooth,
          ViewerQuality.hd,
        ]) {
          buffering(false);
          await tester.pumpWidget(app(quality: quality));
          buffering(true);
          await tester.pump(const Duration(seconds: 6));
          expect(action, findsNothing);
        }
        buffering(false);
        await tester.pumpWidget(app(live: true));
        buffering(true);
        await tester.pump(const Duration(seconds: 6));
        expect(action, findsNothing);
        buffering(false);
        await tester.pumpWidget(app());
        buffering(true);
        await tester.pump(const Duration(seconds: 3));
        await controller.pause();
        await tester.pump(const Duration(seconds: 6));
        expect(action, findsNothing);
        expect(selected, isEmpty);
      },
    );

    testWidgets('a seek clears the action until actual playback resumes', (
      tester,
    ) async {
      await tester.pumpWidget(app());
      buffering(true);
      await tester.pump(const Duration(seconds: 5));
      expect(action, findsOneWidget);
      final slider = tester.widget<Slider>(
        find.descendant(
          of: find.byKey(const Key('playback_progress_slider')),
          matching: find.byType(Slider),
        ),
      );
      slider.onChangeStart!(slider.value);
      await tester.pump(const Duration(seconds: 6));
      expect(action, findsNothing);
      final pending = controller.pendingSeek = Completer<void>();
      slider.onChangeEnd!(78000);
      await tester.pump(const Duration(seconds: 6));
      expect(action, findsNothing);
      pending.complete();
      await tester.pump(const Duration(seconds: 6));
      expect(action, findsNothing);
      buffering(false);
      buffering(true);
      await tester.pump(const Duration(seconds: 5));
      expect(action, findsOneWidget);
      expect(selected, isEmpty);
    });

    for (final change in [
      'replacement',
      'attachment',
      'permission',
      'quality',
      'dispose',
    ]) {
      testWidgets('a retained action is inert after $change', (tester) async {
        await tester.pumpWidget(app());
        buffering(true);
        await tester.pump(const Duration(seconds: 5));
        final callback = tester
            .widget<AppOverlayActionButton>(action)
            .onPressed!;
        if (change == 'replacement') controller = createPlayer();
        await tester.pumpWidget(
          change == 'dispose'
              ? const SizedBox()
              : app(
                  entry: change == 'attachment' ? 'two' : 'one',
                  control: change != 'permission',
                  quality: change == 'quality' ? null : ViewerQuality.original,
                ),
        );
        callback();
        await tester.pump(const Duration(seconds: 8));
        expect(action, findsNothing);
        expect(selected, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }
  });

  // Hold the platform reply across an episode switch or permission change.
  // A retained dialog can outlive the player that opened it as well.
  for (final pip in [false, true]) {
    for (final (action, change) in [
      ('play', 'replace'),
      ('pause', 'reuse'),
      ('speed', 'dispose'),
      ('speed', 'regain'),
      ('dialog', 'replace'),
      ('dialog', 'normal'),
      ('replay', 'reuse'),
      ('reverse', 'normal'),
      if (!pip) ('hover', 'reuse'),
      if (!pip) ('seek', 'reuse'),
    ]) {
      testWidgets('pending ${pip ? 'pip' : 'inline'} $action $change', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(
          pip ? const Size(360, 202) : const Size(1200, 700),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final danmaku = DanmakuController(const _EmptyDanmakuSource());
        addTearDown(danmaku.dispose);
        final volume = _volumePreferences();
        _RecordingVideoPlayerController create() {
          final c = _RecordingVideoPlayerController(
            VideoPlayerValue(
              duration: const Duration(minutes: 90),
              position: action == 'replay'
                  ? const Duration(minutes: 90)
                  : const Duration(minutes: 4),
              isCompleted: action == 'replay',
              isPlaying: action == 'pause',
              isInitialized: true,
              size: const Size(1920, 1080),
            ),
          );
          addTearDown(c.dispose);
          return c;
        }

        final original = create();
        final gate = Completer<void>();
        if (action == 'seek' || action == 'replay') {
          original.pendingSeek = gate;
        } else if (action != 'dialog' && action != 'hover') {
          original.pendingCommand = gate;
        }
        final reports = <String>[];
        var controller = original, episode = 'one';
        var canControl = true, visible = true;
        Widget root() {
          final name = episode;
          void state(bool playing) => reports.add('$name state=$playing');
          void speed(double s) => reports.add('$name speed=$s');
          final body = !visible
              ? const SizedBox.shrink()
              : pip
              ? PictureInPicturePlaybackSurface(
                  controller: controller,
                  danmakuController: danmaku,
                  emptyState: const SizedBox.shrink(),
                  canControlPlayback: canControl,
                  onPlaybackStateChanged: state,
                  onPlaybackSpeedChanged: speed,
                  playbackResourceIdentity: name,
                )
              : CustomVideoPlayer(
                  volumePreferences: volume,
                  subtitleSource: const _EmptySubtitleSource(),
                  controller: controller,
                  title: name,
                  playbackResourceIdentity: name,
                  interactionMode: VideoPlayerInteractionMode.desktop,
                  canControlPlayback: canControl,
                  onUserPlaybackStateChanged: state,
                  onUserPlaybackSpeedChanged: speed,
                  onUserSeek: (s) =>
                      reports.add('$name seek=${s.inMilliseconds}'),
                );
          return MaterialApp(
            builder: buildThemedTestApp,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: body,
          );
        }

        Future<void> transition() async {
          if (change == 'dispose') visible = false;
          if (change == 'replace') controller = create();
          if (change == 'revoke' || change == 'regain') canControl = false;
          if (change == 'replace' || change == 'reuse') episode = 'two';
          await tester.pumpWidget(root());
          await tester.pump();
          if (change == 'regain') {
            canControl = true;
            await tester.pumpWidget(root());
            await tester.pump();
          }
        }

        await tester.pumpWidget(root());
        await tester.pump();
        if (pip) {
          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: Offset.zero);
          await mouse.moveTo(
            tester.getCenter(
              find.byKey(const Key('picture_in_picture_surface')),
            ),
          );
          addTearDown(mouse.removePointer);
          await tester.pump();
        }
        if (action == 'hover') {
          final pointer = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await pointer.addPointer(location: Offset.zero);
          addTearDown(pointer.removePointer);
          await pointer.moveTo(
            tester.getCenter(byAppTooltip('Playback speed 1.00x')),
          );
          await tester.pumpAndSettle();
          final choice = find.byKey(
            const ValueKey('playback_speed_option_1.5'),
          );
          expect(choice, findsOneWidget);
          final originalMenu = tester.element(choice);
          await transition();
          // A control re-created under the stationary pointer after
          // permissions return is a new menu, not a retained old one.
          if (originalMenu.mounted) await tester.tap(choice);
          await tester.pumpAndSettle();
        } else if (action == 'speed' || action == 'dialog') {
          final anchor = pip
              ? find.byKey(
                  const Key('picture_in_picture_playback_speed_button'),
                )
              : byAppTooltip('Playback speed 1.00x');
          await tester.tap(anchor);
          await tester.pumpAndSettle();
          if (action == 'dialog') await transition();
          final option = pip
              ? find.byKey(
                  const ValueKey('picture_in_picture_speed_option_1.5'),
                )
              : find.text('1.50x');
          if (option.evaluate().isNotEmpty) await tester.tap(option);
          await tester.pumpAndSettle();
          if (action != 'dialog' || change == 'normal') {
            expect(original.playbackSpeeds, [1.5]);
          }
        } else if (action == 'seek') {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pump();
          expect(original.seekPositions, hasLength(1));
        } else {
          if (pip) {
            await tester.tap(
              find.byKey(const Key('picture_in_picture_play_pause_button')),
            );
          } else {
            await tester.sendKeyEvent(LogicalKeyboardKey.space);
          }
          await tester.pump();
          if (action == 'replay') {
            expect(original.seekPositions, [Duration.zero]);
          } else {
            expect(original.playCalls + original.pauseCalls, 1);
          }
          if (action == 'reverse') {
            original.pendingCommand = null;
            if (pip) {
              await tester.tap(byAppTooltip('Pause'));
            } else {
              await tester.sendKeyEvent(LogicalKeyboardKey.space);
            }
            await tester.pump();
            expect(reports, ['one state=false']);
          }
        }
        if (action != 'dialog' && action != 'hover') await transition();
        gate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          reports.length,
          change == 'normal' || action == 'reverse' ? 1 : 0,
        );
        if (action == 'replay') {
          expect(original.playCalls, change == 'normal' ? 1 : 0);
        }
        if (change == 'replace') expect(controller.playbackSpeeds, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }
  }

  group('cinema controls', () {
    Future<_RecordingVideoPlayerController> mount(
      WidgetTester tester, {
      Size size = const Size(390, 220),
      bool live = false,
      bool playing = true,
      bool owner = true,
      VoidCallback? onPrevious,
      ViewerQualityControl? quality,
      Widget? diagnostics,
      bool fullScreen = false,
      bool captions = false,
      String captionText = 'Subtitle',
      ValueChanged<Duration>? onSeek,
      VoidCallback? onFullScreen,
      TextDirection? direction,
    }) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = _RecordingVideoPlayerController(
        VideoPlayerValue(
          duration: const Duration(hours: 2),
          position: captions
              ? const Duration(seconds: 2)
              : const Duration(minutes: 21, seconds: 39),
          isInitialized: true,
          isPlaying: playing,
          size: const Size(1920, 1080),
          buffered: [
            DurationRange(
              const Duration(minutes: 21),
              const Duration(minutes: 26),
            ),
            DurationRange(
              const Duration(minutes: 77),
              const Duration(minutes: 80),
            ),
          ],
        ),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: direction == null
              ? buildThemedTestApp
              : (_, child) =>
                    Directionality(textDirection: direction, child: child!),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: captions
                ? _RecordingSubtitleSource(captionText)
                : const _EmptySubtitleSource(),
            subtitles: captions
                ? const {
                    'en': {
                      'name': 'English',
                      'url': 'https://example.test/en.vtt',
                    },
                  }
                : null,
            controller: controller,
            isFullScreen: fullScreen,
            title: 'The Midnight Express',
            viewerQuality: quality,
            diagnosticsBuilder: (_) => diagnostics,
            interactionMode: size.width < 500 || fullScreen
                ? VideoPlayerInteractionMode.mobile
                : VideoPlayerInteractionMode.desktop,
            canControlPlayback: owner,
            isLive: live,
            onToggleFullScreen: onFullScreen ?? () {},
            onUserSeek: onSeek,
            onSurfaceFullScreen: () {},
            onSync: () {},
            onPrevious: onPrevious ?? () {},
            onNext: () {},
          ),
        ),
      );
      await tester.pump();
      return controller;
    }

    final track = find.byKey(const Key('playback_progress_slider'));
    Slider slider(WidgetTester tester) => tester.widget<Slider>(
      find.descendant(of: track, matching: find.byType(Slider)),
    );

    testWidgets(
      'a touch scrub moves the clock and rail before and after release',
      (tester) async {
        final controller = await mount(
          tester,
          size: const Size(320, 180),
          playing: false,
        );
        final gate = controller.pendingSeek = Completer<void>();
        final start = slider(tester).value;
        final gesture = await tester.startGesture(const Offset(80, 64));
        await gesture.moveBy(const Offset(30, 0));
        await tester.pump();
        await gesture.moveBy(const Offset(76, 0));
        await tester.pump();
        final target = slider(tester).value;
        expect(target, greaterThan(start));
        expect(slider(tester).secondaryTrackValue, isNull);
        expect(controller.seekPositions, isEmpty);
        final label = find.byKey(const Key('playback_seek_target'));
        expect(
          tester.getRect(label).bottom,
          lessThan(tester.getRect(track).top),
        );
        expect(
          tester.widget<Text>(label).data,
          formatPlayerDuration(Duration(milliseconds: target.round())),
        );
        await gesture.up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(controller.seekPositions, [
          Duration(milliseconds: target.round()),
        ]);
        expect(slider(tester).value, target);
        expect(label, findsOneWidget);
        gate.complete();
        await tester.pump();
        expect(label, findsNothing);
        expect(controller.playCalls, 0);
        expect(controller.pauseCalls, 0);
      },
    );

    for (final press in [false, true]) {
      testWidgets(
        'playback menus dismiss only their own route, long press=$press',
        (tester) async {
          final controller = await mount(
            tester,
            size: const Size(568, 320),
            playing: false,
            fullScreen: true,
          );
          final player = find.byType(CustomVideoPlayer);
          final context = tester.element(player);
          final owner = ModalRoute.of(context)!;
          if (press) {
            await tester.longPressAt(tester.getCenter(player));
          } else {
            await tester.tap(find.byKey(const Key('playback_overflow_button')));
          }
          await tester.pumpAndSettle();
          final menu = press
              ? find.text('Copy debug information')
              : find.byKey(const Key('playback_overflow_controls'));
          expect(menu, findsOneWidget);
          expect(owner.isCurrent, isFalse);
          unawaited(
            showDialog<void>(
              context: context,
              builder: (_) =>
                  const AlertDialog(content: TextField(autofocus: true)),
            ),
          );
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField), 'Private draft');
          final input = tester.widget<EditableText>(find.byType(EditableText));
          PlaybackMenuSettings.dismissFor(owner);
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsOneWidget);
          expect(input.focusNode.hasFocus, isTrue);
          expect(input.controller.text, 'Private draft');
          Navigator.of(context).pop();
          await tester.pumpAndSettle();
          expect(menu, findsOneWidget);
          PlaybackMenuSettings.dismissFor(owner);
          await tester.pumpAndSettle();
          expect(menu, findsNothing);
          expect(owner.isCurrent, isTrue);
          PlaybackMenuSettings.dismissFor(owner);
          await tester.pumpAndSettle();
          expect(owner.isCurrent, isTrue);
          expect(controller.playCalls, 0);
          expect(controller.seekPositions, isEmpty);
        },
      );
    }

    testWidgets('room rotation keeps a large title above bilingual captions', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.65;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await mount(
        tester,
        size: const Size(320, 180),
        playing: false,
        captions: true,
        captionText:
            '下一班火车要等到天亮以后，我们可以先在候车室里避一避雨。\n'
            'The next train leaves after dawn. We can wait for the rain to stop inside the station.',
      );
      await tester.pump(const Duration(milliseconds: 250));
      final title = tester.getRect(find.text('The Midnight Express'));
      final caption = tester.getRect(find.byKey(const Key('playback_caption')));
      expect(title.bottom, lessThanOrEqualTo(caption.top));
      expect(caption.height, greaterThanOrEqualTo(42));
      expect(caption.bottom, lessThanOrEqualTo(tester.getRect(track).top));
    });

    testWidgets('compact seek and quality controls leave captions readable', (
      tester,
    ) async {
      final controller = await mount(
        tester,
        size: const Size(320, 180),
        captions: true,
        quality: (selected: ViewerQuality.original, onSelected: (_) {}),
      );
      await tester.pump(const Duration(milliseconds: 250));
      final rail = slider(tester);
      rail.onChangeStart!(rail.value);
      rail.onChanged!(3000);
      rail.onChangeEnd!(3000);
      await tester.pump();
      controller.value = controller.value.copyWith(isBuffering: true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      await tester.pump(const Duration(milliseconds: 240));
      final caption = tester.getRect(find.byKey(const Key('playback_caption')));
      final time = tester.getRect(
        find.byKey(const Key('playback_seek_target')),
      );
      final quality = find.byKey(const Key('playback_wait_options'));
      expect(quality.hitTestable(), findsOneWidget);
      final action = tester.getRect(quality);
      expect(time.overlaps(caption), isFalse);
      expect(action.overlaps(caption), isFalse);
      expect(time.overlaps(action), isFalse);
    });

    for (final cancel in [false, true]) {
      testWidgets('gesture hover clears the old marker, cancel=$cancel', (
        tester,
      ) async {
        final reports = <Duration>[];
        final controller = await mount(
          tester,
          size: const Size(1200, 700),
          playing: false,
          onSeek: reports.add,
        );
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(200, 200));
        addTearDown(mouse.removePointer);
        final rail = tester.getRect(track);
        Offset at(double x) =>
            Offset(rail.left + 12 + x * (rail.width - 24), rail.center.dy);
        final preview = find.byKey(const Key('playback_time_preview'));
        await mouse.moveTo(at(.25));
        await tester.pump();
        expect(preview, findsOneWidget);
        await mouse.down(at(.25));
        await tester.pump();
        await mouse.moveTo(at(.75));
        await tester.pump();
        expect(reports, isEmpty);
        if (cancel) {
          await mouse.cancel();
        } else {
          await mouse.up();
        }
        await tester.pump();
        expect(preview, findsNothing);
        expect(reports, cancel ? <Duration>[] : [const Duration(minutes: 90)]);
        expect(controller.seekPositions, reports);
        await mouse.moveTo(at(.5));
        await tester.pump();
        expect(
          find.descendant(of: preview, matching: find.text('01:00:00')),
          findsOneWidget,
        );
      });
    }

    for (final picture in [false, true]) {
      testWidgets('gesture interrupted by rotation, picture=$picture', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);
        final reports = <Duration>[];
        final controller = await mount(
          tester,
          size: const Size(390, 844),
          playing: false,
          onSeek: reports.add,
        );
        final before = controller.value.position;
        expect(
          MediaQuery.orientationOf(tester.element(track)),
          Orientation.portrait,
        );
        final start = picture ? const Offset(72, 330) : tester.getCenter(track);
        final finger = await tester.startGesture(start);
        await tester.pump();
        await finger.moveBy(const Offset(38, 0));
        await tester.pump();
        await finger.moveBy(const Offset(80, 0));
        await tester.pump();
        expect(slider(tester).value, isNot(before.inMilliseconds));
        tester.view.physicalSize = const Size(844, 390);
        await tester.binding.setSurfaceSize(const Size(844, 390));
        await tester.pump();
        expect(
          MediaQuery.orientationOf(tester.element(track)),
          Orientation.landscape,
        );
        await finger.up();
        await tester.pump();
        expect(controller.seekPositions, isEmpty);
        expect(reports, isEmpty);
        expect(slider(tester).value, before.inMilliseconds);
        await tester.tapAt(tester.getCenter(track));
        await tester.pump(const Duration(milliseconds: 100));
        expect(reports, [const Duration(hours: 1)]);
      });
    }

    for (final picture in [false, true]) {
      testWidgets('gesture interrupted before recognition, picture=$picture', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);
        final reports = <Duration>[];
        final controller = await mount(
          tester,
          size: const Size(390, 844),
          playing: false,
          onSeek: reports.add,
        );
        final finger = await tester.startGesture(
          picture ? const Offset(72, 330) : tester.getCenter(track),
        );
        await tester.pump();
        await finger.moveBy(const Offset(12, 0));
        await tester.pump();
        tester.view.physicalSize = const Size(844, 390);
        await tester.binding.setSurfaceSize(const Size(844, 390));
        await tester.pump();
        if (picture) {
          await finger.moveBy(const Offset(60, 0));
          await tester.pump();
          await finger.moveBy(const Offset(60, 0));
          await tester.pump();
        }
        await finger.up();
        await tester.pump(const Duration(milliseconds: 120));
        expect(controller.seekPositions, isEmpty);
        expect(reports, isEmpty);
        await tester.tapAt(tester.getCenter(track));
        await tester.pump(const Duration(milliseconds: 100));
        expect(reports, [const Duration(hours: 1)]);
      });
    }

    for (final rotate in [false, true]) {
      testWidgets(
        'gesture interrupted keeps keyboard and semantics, rotate=$rotate',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(390, 844);
          addTearDown(tester.view.reset);
          final reports = <Duration>[];
          final controller = await mount(
            tester,
            size: const Size(390, 844),
            playing: false,
            onSeek: reports.add,
          );
          final start = controller.value.position;
          final focus = Focus.of(tester.element(track))..requestFocus();
          await tester.pump();
          final finger = await tester.startGesture(tester.getCenter(track));
          await finger.moveBy(const Offset(55, 0));
          await tester.pump();
          if (rotate) {
            tester.view.physicalSize = const Size(844, 390);
            await tester.binding.setSurfaceSize(const Size(844, 390));
            await tester.pump();
            await finger.moveBy(const Offset(28, 0));
            await finger.up();
          } else {
            await finger.cancel();
          }
          await tester.pump();
          expect(reports, isEmpty);
          expect(focus.hasPrimaryFocus, isTrue);
          final action = find.semantics.byLabel('Playback progress');
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pump();
          tester.semantics.increase(action);
          await tester.pump();
          tester.semantics.decrease(action);
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
          await tester.pump();
          expect(reports, [
            start + const Duration(seconds: 5),
            start + const Duration(seconds: 10),
            start + const Duration(seconds: 5),
            start,
          ]);
          expect(controller.seekPositions, reports);
          expect(slider(tester).value, start.inMilliseconds);
        },
      );
    }

    testWidgets('gesture survives late completion after the next press', (
      tester,
    ) async {
      final reports = <Duration>[];
      final controller = await mount(
        tester,
        size: const Size(390, 844),
        playing: false,
        onSeek: reports.add,
      );
      final gate = controller.pendingSeek = Completer<void>();
      final center = tester.getCenter(track);
      final first = await tester.startGesture(center, pointer: 11);
      await first.moveBy(const Offset(80, 0));
      await first.up();
      await tester.pump();
      expect(controller.seekPositions, hasLength(1));
      expect(reports, isEmpty);
      final next = await tester.startGesture(center, pointer: 11);
      await next.moveBy(const Offset(-65, 0));
      await tester.pump();
      final target = slider(tester).value;
      expect(target, lessThan(3600000));
      gate.complete();
      await tester.pump();
      expect(reports, isEmpty);
      expect(slider(tester).value, target);
      await next.up();
      await tester.pump();
      expect(reports, [Duration(milliseconds: target.round())]);
      expect(controller.seekPositions, hasLength(2));
      expect(controller.seekPositions.last, reports.single);
    });

    testWidgets('gesture survives rotation once the seek is committed', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final reports = <Duration>[];
      final controller = await mount(
        tester,
        size: const Size(390, 844),
        playing: false,
        onSeek: reports.add,
      );
      final gate = controller.pendingSeek = Completer<void>();
      await tester.tapAt(tester.getCenter(track));
      await tester.pump();
      expect(controller.seekPositions, [const Duration(hours: 1)]);
      expect(reports, isEmpty);
      tester.view.physicalSize = const Size(844, 390);
      await tester.binding.setSurfaceSize(const Size(844, 390));
      await tester.pump();
      gate.complete();
      await tester.pump();
      expect(reports, controller.seekPositions);
      expect(slider(tester).value, 3600000);
    });

    testWidgets('gesture survives a resize in the same orientation', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final reports = <Duration>[];
      await mount(
        tester,
        size: const Size(390, 844),
        playing: false,
        onSeek: reports.add,
      );
      final finger = await tester.startGesture(tester.getCenter(track));
      await tester.pump();
      await finger.moveBy(const Offset(70, 0));
      await tester.pump();
      final target = slider(tester).value;
      tester.view.physicalSize = const Size(390, 640);
      await tester.binding.setSurfaceSize(const Size(390, 640));
      await tester.pump();
      await finger.up();
      await tester.pump();
      expect(reports, [Duration(milliseconds: target.round())]);
    });

    testWidgets('hover previews a clamped time without seeking', (
      tester,
    ) async {
      final controller = await mount(tester, size: const Size(1200, 700));
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: const Offset(200, 200));
      final bounds = tester.getRect(track);
      final preview = find.byKey(const Key('playback_time_preview'));
      for (final (x, label) in [
        (bounds.center.dx, '01:00:00'),
        (bounds.left + 2, '00:00'),
        (bounds.right - 2, '02:00:00'),
      ]) {
        await pointer.moveTo(Offset(x, bounds.center.dy));
        await tester.pump();
        expect(
          find.descendant(of: preview, matching: find.text(label)),
          findsOneWidget,
        );
        final marker = tester.getRect(preview);
        expect(marker.left, greaterThanOrEqualTo(bounds.left));
        expect(marker.right, lessThanOrEqualTo(bounds.right));
      }
      await pointer.moveTo(const Offset(100, 100));
      await tester.pump();
      expect(preview, findsNothing);
      expect(controller.seekPositions, isEmpty);
      await pointer.removePointer();
    });

    testWidgets(
      'the focused timeline steps by five seconds and leaves shortcuts alone',
      (tester) async {
        final controller = await mount(tester, size: const Size(1200, 700));
        Focus.of(tester.element(track)).requestFocus();
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        expect(controller.seekPositions, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(controller.seekPositions, [
          const Duration(minutes: 21, seconds: 44),
        ]);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(
          controller.seekPositions.last,
          const Duration(minutes: 21, seconds: 39),
        );
      },
    );

    for (final size in const [
      Size(320, 180),
      Size(568, 320),
      Size(844, 390),
      Size(1024, 576),
    ]) {
      testWidgets('captions and touch controls clear the safe area at $size', (
        tester,
      ) async {
        final fullScreen = size.width > 320;
        const notch = FakeViewPadding(left: 44, right: 34, bottom: 20);
        tester.view.devicePixelRatio = 1;
        if (fullScreen) tester.view.padding = notch;
        addTearDown(tester.view.reset);
        var fullscreenTaps = 0;
        final controller = await mount(
          tester,
          size: size,
          fullScreen: fullScreen,
          captions: true,
          onFullScreen: () => fullscreenTaps++,
        );
        await tester.pump(const Duration(milliseconds: 300));
        final caption = tester.getRect(
          find.byKey(const Key('playback_caption')),
        );
        final rail = tester.getRect(track);
        expect(caption.top, greaterThan(0));
        expect(caption.bottom, lessThanOrEqualTo(rail.top));
        expect(rail.left, greaterThanOrEqualTo(fullScreen ? notch.left : 0));
        expect(
          rail.right,
          lessThanOrEqualTo(size.width - (fullScreen ? notch.right : 0)),
        );
        for (final key in [
          'playback_next_button',
          'playback_previous_button',
          'playback_play_pause_button',
          'playback_overflow_button',
          'playback_fullscreen_button',
          if (size.width >= 844) 'playback_sync_button',
          if (size.width >= 1024) ...[
            'playback_subtitles_button',
            'playback_video_danmaku_button',
          ],
        ]) {
          final button = tester.getRect(find.byKey(Key(key)));
          expect(button.shortestSide, greaterThanOrEqualTo(44));
          expect(
            button.left,
            greaterThanOrEqualTo(fullScreen ? notch.left : 0),
          );
          expect(
            button.right,
            lessThanOrEqualTo(size.width - (fullScreen ? notch.right : 0)),
          );
          expect(
            button.bottom,
            lessThanOrEqualTo(size.height - (fullScreen ? notch.bottom : 0)),
          );
        }
        final fullscreen = tester.getRect(
          find.byKey(const Key('playback_fullscreen_button')),
        );
        await tester.tapAt(fullscreen.centerRight - const Offset(2, 0));
        expect(fullscreenTaps, 1);
        expect(controller.pauseCalls, 0);
        expect(controller.seekPositions, isEmpty);
      });
    }

    for (final size in const [Size(320, 180), Size(568, 320)]) {
      testWidgets('swiping across transport buttons never seeks at $size', (
        tester,
      ) async {
        final fullscreen = size.width > 320;
        tester.view.devicePixelRatio = 1;
        if (fullscreen) {
          tester.view.padding = const FakeViewPadding(
            left: 44,
            right: 34,
            bottom: 20,
          );
        }
        addTearDown(tester.view.reset);
        final reports = <Duration>[];
        final controller = await mount(
          tester,
          size: size,
          playing: false,
          fullScreen: fullscreen,
          onSeek: reports.add,
        );
        final play = find.byKey(const Key('playback_play_pause_button'));
        final next = find.byKey(const Key('playback_next_button'));
        final start = slider(tester).value;
        final touch = await tester.startGesture(tester.getCenter(play));
        await touch.moveBy(const Offset(24, 0));
        await touch.moveTo(tester.getCenter(next));
        await tester.pump();
        expect(slider(tester).value, start);
        expect(find.byKey(const Key('playback_seek_target')), findsNothing);
        await touch.up();
        await tester.pump();
        expect(controller.seekPositions, isEmpty);
        expect(reports, isEmpty);
        expect(controller.playCalls, 0);
        expect(controller.pauseCalls, 0);

        final initialVolumeChanges = controller.volumes.length;
        await tester.drag(
          find.byKey(const Key('playback_fullscreen_button')),
          const Offset(0, -80),
        );
        await tester.pump();
        expect(controller.volumes, hasLength(initialVolumeChanges));
        expect(reports, isEmpty);

        // The rail directly above the buttons still owns its entire drag.
        await tester.drag(track, const Offset(48, 0));
        await tester.pump();
        expect(controller.seekPositions, hasLength(1));
        expect(reports, controller.seekPositions);
      });
    }

    testWidgets('only a long press on the picture opens the playback menu', (
      tester,
    ) async {
      final controller = await mount(tester, playing: false);
      final menu = find.text('Copy debug information');
      await tester.longPress(
        find.byKey(const Key('playback_play_pause_button')),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(menu, findsNothing);
      await tester.longPressAt(const Offset(120, 80));
      await tester.pump(const Duration(milliseconds: 500));
      expect(menu, findsOneWidget);
      expect(controller.seekPositions, isEmpty);
    });

    for (final direction in TextDirection.values) {
      testWidgets('gesture survives quick small moves in $direction', (
        tester,
      ) async {
        final reports = <Duration>[];
        await mount(
          tester,
          direction: direction,
          onSeek: reports.add,
          playing: false,
        );
        final r = tester.getRect(track);
        for (final wait in [0, 180]) {
          final touch = await tester.startGesture(r.center);
          await tester.pump(Duration(milliseconds: wait));
          await touch.moveBy(const Offset(12, 0));
          await tester.pump(const Duration(milliseconds: 10));
          expect(reports.length, wait == 0 ? 0 : 1);
          await touch.up();
          await tester.pump();
        }
        final expected =
            (.5 +
                (direction == TextDirection.ltr ? 12 : -12) / (r.width - 24)) *
            7200000;
        expect(reports, hasLength(2));
        for (final value in reports) {
          expect(value.inMilliseconds, closeTo(expected, 1));
        }
      });

      testWidgets(
        'a held rail follows the finger through release in $direction',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.padding = const FakeViewPadding(
            left: 44,
            right: 34,
            bottom: 20,
          );
          addTearDown(tester.view.reset);
          final reports = <Duration>[];
          final controller = await mount(
            tester,
            size: const Size(568, 320),
            playing: false,
            direction: direction,
            fullScreen: true,
            onSeek: reports.add,
          );
          final rail = tester.getRect(track);
          Offset at(double t) {
            final fraction = direction == TextDirection.rtl ? 1 - t : t;
            return Offset(
              rail.left + 12 + fraction * (rail.width - 24),
              rail.center.dy,
            );
          }

          final touch = await tester.startGesture(at(.25));
          await tester.pump(const Duration(milliseconds: 185));
          expect(slider(tester).value, closeTo(1800000, 1));
          await touch.moveTo(at(.75));
          await tester.pump();
          expect(slider(tester).value, closeTo(5400000, 1));
          controller.value = controller.value.copyWith(
            position: const Duration(seconds: 35),
          );
          await tester.pump();
          expect(slider(tester).value, closeTo(5400000, 1));
          await touch.moveTo(at(.50));
          await tester.pump();
          expect(slider(tester).value, closeTo(3600000, 1));
          expect(controller.seekPositions, isEmpty);
          expect(reports, isEmpty);
          await touch.up();
          await tester.pump();
          expect(controller.seekPositions, [const Duration(hours: 1)]);
          expect(reports, controller.seekPositions);
        },
      );
    }

    testWidgets(
      'a direct rail tap after a cancelled hold uses only the new point',
      (tester) async {
        final reports = <Duration>[];
        final controller = await mount(
          tester,
          onSeek: reports.add,
          playing: false,
        );
        final center = tester.getCenter(track);
        final touch = await tester.startGesture(center);
        await tester.pump(const Duration(milliseconds: 180));
        await touch.moveBy(const Offset(-84, 0));
        await tester.pump();
        await touch.cancel();
        await tester.pump();
        expect(reports, isEmpty);
        expect(slider(tester).value, controller.value.position.inMilliseconds);
        await tester.tapAt(center);
        await tester.pump();
        expect(reports, [const Duration(hours: 1)]);
        expect(controller.seekPositions, reports);
      },
    );

    for (final finish in ['release', 'drag and release', 'drag and cancel']) {
      testWidgets(
        'a picture hold keeps the menu separate from playback on $finish',
        (tester) async {
          final reports = <Duration>[];
          final controller = await mount(
            tester,
            onSeek: reports.add,
            playing: false,
          );
          final hold = await tester.startGesture(const Offset(120, 80));
          await tester.pump(const Duration(milliseconds: 650));
          if (finish != 'release') await hold.moveBy(const Offset(96, 0));
          if (finish == 'drag and cancel') {
            await hold.cancel();
          } else {
            await hold.up();
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('Copy debug information'), findsOneWidget);
          expect(reports, isEmpty);
          expect(controller.seekPositions, isEmpty);
          expect(controller.playCalls, 0);
          expect(controller.pauseCalls, 0);
        },
      );
    }

    for (final surface in ['movie', 'title', 'slider']) {
      testWidgets('pointer cancellation over $surface never commits a seek', (
        tester,
      ) async {
        final reports = <Duration>[];
        final controller = await mount(
          tester,
          size: const Size(320, 180),
          onSeek: reports.add,
        );
        final start = slider(tester).value;
        final touch = await tester.startGesture(
          surface == 'movie'
              ? const Offset(80, 64)
              : surface == 'title'
              ? const Offset(50, 20)
              : tester.getCenter(track),
        );
        await touch.moveBy(const Offset(30, 0));
        await tester.pump();
        await touch.moveBy(const Offset(60, 0));
        await tester.pump();
        await touch.cancel();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump();
        expect(controller.seekPositions, isEmpty);
        expect(reports, isEmpty);
        expect(slider(tester).value, start);
        expect(find.byKey(const Key('playback_seek_target')), findsNothing);
      });
    }

    testWidgets(
      'a touch drag seeks once and stays separate from double-tap and previous',
      (tester) async {
        var previous = 0;
        final controller = await mount(tester, onPrevious: () => previous++);
        const picture = Offset(180, 80);
        await tester.tapAt(picture);
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tapAt(picture);
        await tester.pump(const Duration(milliseconds: 400));
        expect(controller.pauseCalls, 1);
        expect(controller.seekPositions, isEmpty);
        final drag = await tester.startGesture(tester.getCenter(track));
        await drag.moveBy(const Offset(28, 0));
        await drag.moveBy(const Offset(52, 0));
        await tester.pump();
        expect(controller.seekPositions, isEmpty);
        expect(find.byKey(const Key('playback_time_preview')), findsOneWidget);
        await drag.up();
        await tester.pump();
        expect(controller.seekPositions, hasLength(1));
        expect(
          controller.seekPositions.single,
          greaterThan(const Duration(hours: 1)),
        );
        expect(controller.playCalls, 0);
        expect(controller.pauseCalls, 1);
        expect(previous, 0);
        await tester.tap(find.byKey(const Key('playback_previous_button')));
        await tester.pump();
        expect(previous, 1);
        expect(controller.seekPositions, hasLength(1));
        expect(controller.playCalls, 0);
        expect(controller.pauseCalls, 1);
      },
    );

    testWidgets('a spectator cannot preview, seek or pause by touch', (
      tester,
    ) async {
      final controller = await mount(tester, owner: false);
      await tester.drag(track, const Offset(90, 0));
      await tester.pump();
      expect(find.byKey(const Key('playback_time_preview')), findsNothing);
      await tester.tapAt(const Offset(180, 80));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(const Offset(180, 80));
      await tester.pump(const Duration(milliseconds: 400));
      expect(controller.seekPositions, isEmpty);
      expect(controller.pauseCalls, 0);
      expect(controller.playCalls, 0);
    });

    for (final size in const [
      Size(320, 180),
      Size(390, 220),
      Size(580, 340),
      Size(1280, 720),
    ]) {
      testWidgets('timeline spans the picture above the controls at $size', (
        tester,
      ) async {
        await mount(tester, size: size);
        final timeline = tester.getRect(track);
        expect(timeline.width, greaterThanOrEqualTo(size.width - 48));
        expect(
          timeline.bottom,
          lessThanOrEqualTo(
            tester.getRect(find.byKey(const Key('playback_next_button'))).top,
          ),
        );
        expect(find.text('21:39'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'buffer rail never crosses a gap or the end, including for spectators',
      (tester) async {
        final controller = await mount(tester, owner: false);
        expect(slider(tester).onChanged, isNull);
        expect(
          slider(tester).secondaryTrackValue,
          const Duration(minutes: 26).inMilliseconds,
        );
        controller.value = controller.value.copyWith(
          position: const Duration(minutes: 30),
        );
        await tester.pump();
        expect(slider(tester).secondaryTrackValue, isNull);
        controller.value = controller.value.copyWith(
          buffered: [DurationRange(Duration.zero, const Duration(hours: 3))],
        );
        await tester.pump();
        expect(slider(tester).secondaryTrackValue, slider(tester).max);
        controller.value = controller.value.copyWith(duration: Duration.zero);
        await tester.pump();
        expect(slider(tester).secondaryTrackValue, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'dragging previews the destination without seeking or showing stale buffer',
      (tester) async {
        final controller = await mount(tester, size: const Size(1200, 700));
        final initial = slider(tester);
        initial.onChangeStart!(initial.value);
        initial.onChanged!(4023150);
        await tester.pump();
        expect(find.text('01:07:03'), findsNWidgets(2));
        expect(find.text('+45:24'), findsOneWidget);
        controller.value = controller.value.copyWith(
          position: const Duration(minutes: 21, seconds: 44),
        );
        await tester.pump();
        expect(find.text('+45:24'), findsOneWidget);
        expect(slider(tester).secondaryTrackValue, isNull);
        expect(controller.seekPositions, isEmpty);
        await tester.pump(const Duration(seconds: 5));
        expect(_bottomBarVisible(tester), isTrue);
        initial.onChangeEnd!(4023150);
        await tester.pump();
        expect(controller.seekPositions, [
          const Duration(milliseconds: 4023150),
        ]);
      },
    );

    testWidgets(
      'a touch scrub previews an absolute time and reports once after landing',
      (tester) async {
        final reports = <Duration>[];
        final controller = await mount(tester, onSeek: reports.add);
        final gate = controller.pendingSeek = Completer<void>();
        final clock = find.byKey(const Key('playback_position_clock'));
        final normalColor = tester.widget<Text>(clock).style!.color;
        final drag = await tester.startGesture(tester.getCenter(track));
        for (final pixels in [30.0, 55.0, -12.0, 15.0]) {
          await drag.moveBy(Offset(pixels, 0));
          await tester.pump();
        }
        final target = Duration(milliseconds: slider(tester).value.round());
        final time = formatPlayerDuration(target);
        expect(tester.widget<Text>(clock).data, time);
        expect(tester.widget<Text>(clock).style!.color, isNot(normalColor));
        final preview = find.byKey(const Key('playback_time_preview'));
        expect(
          find.descendant(of: preview, matching: find.byType(Text)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: preview, matching: find.text(time)),
          findsOneWidget,
        );
        expect(controller.seekPositions, isEmpty);
        expect(reports, isEmpty);
        await drag.up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(controller.seekPositions, [target]);
        expect(reports, isEmpty);
        expect(preview, findsNothing);
        expect(
          tester
              .widget<Text>(find.byKey(const Key('playback_seek_target')))
              .data,
          time,
        );
        expect(tester.widget<Text>(clock).style!.color, isNot(normalColor));
        gate.complete();
        await tester.pump();
        expect(reports, [target]);
        expect(tester.widget<Text>(clock).data, time);
        expect(tester.widget<Text>(clock).style!.color, normalColor);
      },
    );

    for (final size in const [
      Size(320, 180),
      Size(568, 320),
      Size(844, 390),
      Size(1200, 675),
    ]) {
      testWidgets('a long bilingual cue clears seek and transport at $size', (
        tester,
      ) async {
        const lines =
            '下一班火车要等到天亮以后，我们可以先在候车室里避一避雨。\n'
            'The next train leaves after dawn. We can wait for the rain to stop inside the station.';
        final controller = await mount(
          tester,
          size: size,
          fullScreen: size.width > 320 && size.width < 1000,
          captions: true,
          captionText: lines,
        );
        await tester.pump(const Duration(milliseconds: 300));
        final rail = slider(tester);
        rail.onChangeStart!(rail.value);
        rail.onChanged!(7800);
        await tester.pump();
        expect(find.text(lines), findsOneWidget);
        expect(
          tester
              .renderObject<RenderParagraph>(find.text(lines))
              .didExceedMaxLines,
          isFalse,
        );
        final caption = tester.getRect(
          find.byKey(const Key('playback_caption')),
        );
        expect(caption.top, greaterThan(0));
        expect(caption.bottom, lessThanOrEqualTo(tester.getRect(track).top));
        final preview = find.byKey(const Key('playback_time_preview'));
        if (size.width == 320) {
          expect(preview, findsNothing);
        } else {
          expect(preview, findsOneWidget);
          expect(tester.getRect(preview).overlaps(caption), isFalse);
        }
        expect(tester.takeException(), isNull);
        expect(controller.seekPositions, isEmpty);
        final gate = controller.pendingSeek = Completer<void>();
        rail.onChangeEnd!(7800);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        final pendingCaption = tester.getRect(
          find.byKey(const Key('playback_caption')),
        );
        final busy = tester.getRect(
          find.byKey(const Key('playback_buffering')),
        );
        expect(busy.overlaps(pendingCaption), isFalse);
        expect(
          tester
              .renderObject<RenderParagraph>(find.text(lines))
              .didExceedMaxLines,
          isFalse,
        );
        expect(controller.seekPositions, [const Duration(milliseconds: 7800)]);
        gate.complete();
        await tester.pump();
      });
    }

    testWidgets(
      'one tap on the picture restores idle touch controls without pausing',
      (tester) async {
        final controller = await mount(tester);
        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(milliseconds: 350));
        expect(_bottomBarVisible(tester), isFalse);

        await tester.tapAt(const Offset(180, 80));
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 350));
        expect(_bottomBarVisible(tester), isTrue);
        expect(controller.pauseCalls, 0);
        expect(controller.seekPositions, isEmpty);

        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(milliseconds: 350));
        expect(_bottomBarVisible(tester), isFalse);
      },
    );

    testWidgets(
      'fullscreen edge double taps seek, the centre pauses and cancellation sends nothing',
      (tester) async {
        final reports = <Duration>[];
        final controller = await mount(
          tester,
          size: const Size(844, 390),
          fullScreen: true,
          onSeek: reports.add,
        );
        Future<void> twice(double dx, {bool cancel = false}) async {
          final point = Offset(dx, 145);
          await tester.tapAt(point);
          await tester.pump(const Duration(milliseconds: 80));
          final second = await tester.startGesture(point);
          if (cancel) {
            await second.cancel();
          } else {
            await second.up();
          }
          await tester.pump(const Duration(milliseconds: 400));
        }

        await twice(724, cancel: true);
        expect(reports, isEmpty);
        expect(controller.seekPositions, isEmpty);
        await twice(724);
        await twice(110);
        expect(reports, [
          const Duration(minutes: 21, seconds: 49),
          const Duration(minutes: 21, seconds: 39),
        ]);
        expect(controller.seekPositions, reports);
        expect(controller.pauseCalls, 0);
        await twice(420);
        expect(controller.pauseCalls, 1);
        expect(controller.seekPositions, hasLength(2));
      },
    );

    testWidgets(
      'J and L seek by ten seconds and volume keys wake a hidden player',
      (tester) async {
        final controller = await mount(tester, size: const Size(1200, 700));
        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(milliseconds: 350));
        expect(_bottomBarVisible(tester), isFalse);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(_bottomBarVisible(tester), isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
        await tester.pump();
        expect(controller.seekPositions, [
          const Duration(minutes: 21, seconds: 29),
          const Duration(minutes: 21, seconds: 39),
        ]);
        expect(controller.pauseCalls, 0);
      },
    );

    testWidgets('live playback omits the seek rail', (tester) async {
      await mount(tester, live: true);
      expect(track, findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a short captioned frame keeps the seek preview in the clock', (
      tester,
    ) async {
      final controller = await mount(
        tester,
        size: const Size(320, 180),
        captions: true,
      );
      await tester.pump(const Duration(milliseconds: 300));
      final sliderControl = slider(tester);
      sliderControl.onChangeStart!(sliderControl.value);
      sliderControl.onChanged!(4023150);
      await tester.pump();
      expect(find.byKey(const Key('playback_caption')), findsOneWidget);
      expect(find.text('01:07:03'), findsOneWidget);
      expect(find.byKey(const Key('playback_time_preview')), findsNothing);
      expect(controller.seekPositions, isEmpty);
      sliderControl.onChangeEnd!(4023150);
      await tester.pump();
      expect(controller.seekPositions, [const Duration(milliseconds: 4023150)]);
    });

    testWidgets('each mobile player Tab stop exposes one focused action', (
      tester,
    ) async {
      final controller = await mount(tester, playing: false);
      for (final label in [
        'Playback progress',
        'Previous video',
        'Play',
        'Next video',
        'More actions',
        'Fullscreen',
      ]) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.pump();
        final action = find.bySemanticsLabel(label);
        expect(action, findsOneWidget);
        final data = tester.getSemantics(action).getSemanticsData();
        expect(data.flagsCollection.isFocused, Tristate.isTrue, reason: label);
        if (label == 'Playback progress') {
          expect(data.value, '21:39 / 02:00:00');
          expect(data.hasAction(SemanticsAction.increase), isTrue);
          expect(data.hasAction(SemanticsAction.decrease), isTrue);
        } else {
          expect(data.hasAction(SemanticsAction.tap), isTrue);
        }
      }
      expect(controller.seekPositions, isEmpty);
      expect(controller.playCalls, 0);
    });

    testWidgets('keyboard focus keeps mobile transport actions visible', (
      tester,
    ) async {
      var previous = 0;
      final controller = await mount(
        tester,
        size: const Size(320, 180),
        onPrevious: () => previous++,
      );
      final button = find.byKey(const Key('playback_previous_button'));
      final icon = tester.element(
        find.descendant(of: button, matching: find.byType(Icon)),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      Focus.of(icon).requestFocus();
      await tester.pump();
      expect(Focus.of(icon).hasPrimaryFocus, isTrue);
      await tester.pump(const Duration(seconds: 6));
      expect(_bottomBarVisible(tester), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(previous, 1);
      expect(controller.pauseCalls, 0);
      expect(controller.playCalls, 0);
    });

    testWidgets('a keyboard action reveals hidden mobile controls', (
      tester,
    ) async {
      await mount(tester, size: const Size(320, 180));
      await tester.pump(const Duration(seconds: 5));
      expect(_bottomBarVisible(tester), isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.pump();
      expect(_bottomBarVisible(tester), isTrue);
      await tester.pump(const Duration(seconds: 5));
      expect(_bottomBarVisible(tester), isTrue);
    });

    testWidgets('a remote start dismisses idle controls after a long pause', (
      tester,
    ) async {
      final controller = await mount(
        tester,
        size: const Size(940, 540),
        playing: false,
      );
      await tester.pump(const Duration(seconds: 8));
      expect(_bottomBarVisible(tester), isTrue);
      controller.value = controller.value.copyWith(isPlaying: true);
      await tester.pump(const Duration(seconds: 4));
      expect(_bottomBarVisible(tester), isFalse);
    });

    testWidgets('speed can be selected by keyboard and remains visible', (
      tester,
    ) async {
      final controller = await mount(tester, size: const Size(1200, 700));
      final button = byAppTooltip('Playback speed 1.00x');
      final icon = tester.element(
        find.descendant(of: button, matching: find.byType(Icon)),
      );
      Focus.of(icon).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(SimpleDialog), findsOneWidget);
      final choice = find.text('1.50x');
      Focus.of(tester.element(choice)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(controller.playbackSpeeds, [1.5]);
      expect(find.text('1.5×'), findsOneWidget);
    });

    testWidgets(
      'large text leaves space for the title, diagnostics and quality menu',
      (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await mount(
          tester,
          size: const Size(320, 180),
          diagnostics: const Wrap(
            children: [Text('Delay 168 ms'), Text('Deviation 0.60 s')],
          ),
          quality: (selected: ViewerQuality.smooth, onSelected: (_) {}),
        );
        expect(
          tester.getSize(find.text('The Midnight Express')).width,
          greaterThan(90),
        );
        await tester.tap(find.byKey(const Key('playback_overflow_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('playback_quality_action')).hitTestable(),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('brief stalls do not flash the buffering overlay', (
      tester,
    ) async {
      final controller = await mount(tester);
      final overlay = find.byKey(const Key('playback_buffering'));
      controller.value = controller.value.copyWith(isBuffering: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(overlay, findsNothing);
      controller.value = controller.value.copyWith(isBuffering: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(overlay, findsNothing);
      controller.value = controller.value.copyWith(isBuffering: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(overlay, findsOneWidget);
      controller.value = controller.value.copyWith(isBuffering: false);
      await tester.pump();
      expect(overlay, findsNothing);
    });

    testWidgets(
      'desktop controls hide without pointer motion and return on keyboard navigation',
      (tester) async {
        var previous = 0;
        final controller = await mount(
          tester,
          size: const Size(1200, 700),
          onPrevious: () => previous++,
        );
        await tester.pump(const Duration(seconds: 4));
        expect(_bottomBarVisible(tester), isFalse);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(_bottomBarVisible(tester), isTrue);
        await tester.pump(const Duration(seconds: 5));
        expect(_bottomBarVisible(tester), isTrue);
        final button = find.byKey(const Key('playback_previous_button'));
        final icon = tester.element(
          find.descendant(of: button, matching: find.byType(Icon)),
        );
        Focus.of(icon).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(previous, 1);
        expect(controller.pauseCalls, 0);
      },
    );
  });

  testWidgets('progress slider seeks and reports the same millisecond target', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(seconds: 100),
        position: Duration(seconds: 10),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    final reportedSeeks = <Duration>[];

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              onUserSeek: reportedSeeks.add,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final slider = tester.widget<Slider>(
      find.descendant(
        of: find.byKey(const Key('playback_progress_slider')),
        matching: find.byType(Slider),
      ),
    );
    const targetMilliseconds = 73250.0;
    slider.onChangeStart!(targetMilliseconds);
    slider.onChanged!(targetMilliseconds);
    slider.onChangeEnd!(targetMilliseconds);
    await tester.pump();

    const target = Duration(milliseconds: 73250);
    expect(controller.seekPositions, [target]);
    expect(reportedSeeks, [target]);
  });

  testWidgets('live playback hides playback speed control', (tester) async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse('https://example.com/live.m3u8'),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Live',
              isLive: true,
              canControlPlayback: true,
            ),
          ),
        ),
      ),
    );

    expect(byAppTooltip('Playback speed'), findsNothing);
  });

  testWidgets('autoplay mute is visible and clears on player interaction', (
    tester,
  ) async {
    final volumePreferences = _volumePreferences();
    final autoplay = BrowserAutoplayController(
      volumePreferences: volumePreferences,
      enabled: true,
    );
    addTearDown(autoplay.dispose);
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 12),
        isInitialized: true,
        size: Size(1920, 1080),
        volume: 0.65,
      ),
    )..nextPlayError = PlatformException(code: 'NotAllowedError');
    addTearDown(controller.dispose);
    await autoplay.play(controller);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: volumePreferences,
              browserAutoplay: autoplay,
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final unmute = find.byKey(const Key('playback_autoplay_unmute'));
    expect(unmute.hitTestable(), findsOneWidget);
    expect(
      tester.getRect(unmute).overlaps(tester.getRect(find.text('Video'))),
      isFalse,
    );
    expect(controller.value.volume, 0);

    await tester.tapAt(tester.getCenter(find.byType(CustomVideoPlayer)));
    await tester.pump();

    expect(find.byKey(const Key('playback_autoplay_unmute')), findsNothing);
    expect(controller.value.volume, 0.65);
  });

  testWidgets('desktop secondary click opens playback context menu', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 12),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    var loopEnabled = false;

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              canChangePlayMode: true,
              onLoopPlaybackChanged: (enabled) async {
                loopEnabled = enabled;
                return true;
              },
              onShufflePlaybackChanged: (_) async => true,
              onReloadPlayback: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    Future<void> openMenu() async {
      final center = tester.getCenter(find.byType(CustomVideoPlayer));
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await mouse.addPointer(location: center);
      await mouse.down(center);
      await mouse.up();
      await mouse.removePointer();
      await tester.pumpAndSettle();
    }

    await openMenu();
    expect(find.text('Loop video'), findsOneWidget);
    expect(find.text('Shuffle playlist'), findsOneWidget);
    expect(find.text('Reload playback source'), findsOneWidget);
    expect(find.text('Copy debug information'), findsOneWidget);
    expect(find.text('Detailed playback statistics'), findsOneWidget);

    await tester.tap(find.text('Loop video'));
    await tester.pumpAndSettle();
    expect(loopEnabled, isTrue);

    await openMenu();
    await tester.tap(find.text('Detailed playback statistics'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('playback_detailed_statistics')),
      findsOneWidget,
    );
    expect(
      tester
          .getRect(find.byKey(const Key('playback_detailed_statistics')))
          .bottom,
      lessThanOrEqualTo(
        tester.getRect(find.byKey(const Key('playback_progress_slider'))).top,
      ),
    );

    await tester.tap(
      find.byKey(const Key('close_playback_detailed_statistics')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playback_detailed_statistics')), findsNothing);
  });

  testWidgets('live playback context menu omits queue ordering actions', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration.zero,
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Live',
              isLive: true,
              interactionMode: VideoPlayerInteractionMode.desktop,
              canChangePlayMode: true,
              onLoopPlaybackChanged: (_) async => true,
              onShufflePlaybackChanged: (_) async => true,
              onSync: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final center = tester.getCenter(find.byType(CustomVideoPlayer));
    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await mouse.addPointer(location: center);
    await mouse.down(center);
    await mouse.up();
    await mouse.removePointer();
    await tester.pumpAndSettle();

    expect(find.text('Loop video'), findsNothing);
    expect(find.text('Shuffle playlist'), findsNothing);
    expect(find.text('Reload live stream'), findsOneWidget);
    expect(find.text('Copy debug information'), findsOneWidget);
  });

  testWidgets(
    'playback context menu hides play mode actions without permission',
    (tester) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 12),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          builder: buildThemedTestApp,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SizedBox(
              width: 900,
              height: 500,
              child: CustomVideoPlayer(
                volumePreferences: _volumePreferences(),
                subtitleSource: const _EmptySubtitleSource(),
                controller: controller,
                title: 'Video',
                interactionMode: VideoPlayerInteractionMode.desktop,
                canChangePlayMode: false,
                onLoopPlaybackChanged: (_) async => true,
                onShufflePlaybackChanged: (_) async => true,
                onReloadPlayback: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final center = tester.getCenter(find.byType(CustomVideoPlayer));
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await mouse.addPointer(location: center);
      await mouse.down(center);
      await mouse.up();
      await mouse.removePointer();
      await tester.pumpAndSettle();

      expect(find.text('Loop video'), findsNothing);
      expect(find.text('Shuffle playlist'), findsNothing);
      expect(find.text('Reload playback source'), findsOneWidget);
      expect(find.text('Copy debug information'), findsOneWidget);
      expect(find.text('Detailed playback statistics'), findsOneWidget);
    },
  );

  testWidgets('desktop volume slider stays interactive while hovered', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        volume: 0.5,
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer();
    await mouse.moveTo(
      tester.getCenter(find.byKey(const Key('desktop_volume_button'))),
    );
    await tester.pump();

    final slider = find.byKey(const Key('desktop_volume_slider'));
    expect(slider, findsOneWidget);
    expect(find.byType(Scrollbar), findsNothing);
    await mouse.moveTo(tester.getCenter(slider));
    await tester.pump(const Duration(seconds: 2));
    expect(slider, findsOneWidget);
    expect(find.byType(Scrollbar), findsNothing);

    await tester.tapAt(tester.getCenter(slider) - const Offset(0, 30));
    await tester.pump();

    expect(controller.volumes, isNotEmpty);
    expect(controller.value.volume, greaterThan(0.5));
    expect(tester.widget<Slider>(slider).value, greaterThan(0.5));
    expect(controller.seekPositions, isEmpty);

    final volumeBeforeDrag = controller.value.volume;
    await tester.drag(slider, const Offset(0, -24));
    await tester.pump();
    expect(controller.value.volume, isNot(closeTo(volumeBeforeDrag, 0.01)));
    expect(
      tester.widget<Slider>(slider).value,
      closeTo(controller.value.volume, 0.001),
    );

    await mouse.moveTo(const Offset(20, 20));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(slider, findsNothing);
  });

  testWidgets(
    'more actions open upward without moving the control bar and keep fullscreen last',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);
      var freeModeEnabled = false;
      final pictureInPictureActive = ValueNotifier(false);
      addTearDown(pictureInPictureActive.dispose);
      final pictureInPictureChanges = <bool>[];

      await tester.pumpWidget(
        MaterialApp(
          builder: buildThemedTestApp,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 400,
              child: CustomVideoPlayer(
                volumePreferences: _volumePreferences(),
                subtitleSource: const _EmptySubtitleSource(),
                controller: controller,
                title: 'Video',
                interactionMode: VideoPlayerInteractionMode.desktop,
                onFreeModeChanged: (enabled) => freeModeEnabled = enabled,
                pictureInPictureActive: pictureInPictureActive,
                onPictureInPictureChanged: (active) {
                  pictureInPictureChanges.add(active);
                  pictureInPictureActive.value = active;
                },
                onToggleFullScreen: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final overflow = find.byKey(const Key('playback_overflow_button'));
      final fullscreen = find.byKey(const Key('playback_fullscreen_button'));
      expect(overflow, findsOneWidget);
      expect(fullscreen, findsOneWidget);
      expect(
        tester.getRect(overflow).right,
        lessThanOrEqualTo(tester.getRect(fullscreen).left),
      );
      expect(
        tester
            .widget<Icon>(
              find.descendant(of: overflow, matching: find.byType(Icon)),
            )
            .icon,
        Icons.settings_rounded,
      );
      expect(find.byKey(const Key('free_mode_settings_button')), findsNothing);

      final progressTop = tester
          .getRect(find.byKey(const Key('playback_progress_slider')))
          .top;
      await tester.tap(overflow);
      await tester.pumpAndSettle();

      final menu = find.byKey(const Key('playback_overflow_controls'));
      expect(menu, findsOneWidget);
      expect(find.byKey(const Key('free_mode_toggle')), findsOneWidget);
      expect(tester.getRect(menu).bottom, lessThanOrEqualTo(progressTop));
      expect(
        tester.getRect(find.byKey(const Key('playback_progress_slider'))).top,
        progressTop,
      );

      final videoDanmakuRow = find.byKey(
        const ValueKey('playback_overflow_control_slot_2'),
      );
      final chatDanmakuRow = find.byKey(
        const ValueKey('playback_overflow_control_slot_3'),
      );
      final pictureInPictureRow = find.byKey(
        const ValueKey('playback_overflow_control_slot_4'),
      );
      Switch switchIn(Finder row) => tester.widget<Switch>(
        find.descendant(of: row, matching: find.byType(Switch)),
      );

      expect(find.text('Video danmaku'), findsOneWidget);
      expect(find.text('Chat danmaku'), findsOneWidget);
      expect(switchIn(videoDanmakuRow).value, isTrue);
      expect(switchIn(chatDanmakuRow).value, isTrue);
      expect(
        find.descendant(of: pictureInPictureRow, matching: find.byType(Switch)),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('free_mode_toggle')));
      await tester.pump();
      expect(freeModeEnabled, isTrue);

      await tester.tap(find.text('Video danmaku'));
      await tester.pump();
      expect(menu, findsOneWidget);
      expect(switchIn(videoDanmakuRow).value, isFalse);
      expect(switchIn(chatDanmakuRow).value, isTrue);

      await tester.tap(find.text('Picture in picture'));
      await tester.pumpAndSettle();
      expect(pictureInPictureChanges, [isTrue]);
      expect(menu, findsNothing);

      await tester.tap(overflow);
      await tester.pumpAndSettle();
      expect(switchIn(pictureInPictureRow).value, isTrue);
      await tester.tap(find.text('Picture in picture'));
      await tester.pumpAndSettle();
      expect(pictureInPictureChanges, [isTrue, isFalse]);
      expect(menu, findsNothing);
    },
  );

  testWidgets('more actions stack hidden controls into labeled rows', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 400,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              onFreeModeChanged: (_) {},
              onPictureInPictureChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('playback_overflow_button')));
    await tester.pumpAndSettle();

    expect(find.text('Mute'), findsOneWidget);
    expect(find.text('Playback speed'), findsOneWidget);
    expect(find.text('Video danmaku'), findsOneWidget);
    expect(find.text('Chat danmaku'), findsOneWidget);
    expect(find.text('Picture in picture'), findsOneWidget);

    final rows = [
      for (var index = 0; index < 5; index++)
        tester.getRect(
          find.byKey(ValueKey('playback_overflow_control_slot_$index')),
        ),
    ];
    expect(rows.map((row) => row.left).toSet(), hasLength(1));
    expect(rows[2].height, 52);
    expect(rows[3].height, 52);
    expect(rows[4].height, 52);
    final iconLefts = [
      for (var index = 0; index < rows.length; index++)
        tester
            .getRect(
              find
                  .descendant(
                    of: find.byKey(
                      ValueKey('playback_overflow_control_slot_$index'),
                    ),
                    matching: find.byType(Icon),
                  )
                  .first,
            )
            .left,
    ];
    expect(iconLefts.toSet(), hasLength(1));
    for (var index = 1; index < rows.length; index++) {
      expect(rows[index].top, greaterThan(rows[index - 1].bottom));
    }

    await tester.tap(find.text('Playback speed'));
    await tester.pumpAndSettle();
    expect(find.byType(SimpleDialog), findsOneWidget);
    await tester.tap(find.text('1.50x'));
    await tester.pumpAndSettle();
    expect(controller.playbackSpeeds, [1.5]);
    expect(find.byType(SimpleDialog), findsNothing);

    await tester.tap(find.text('Playback speed'));
    await tester.pumpAndSettle();
    final selectedOption = find.ancestor(
      of: find.text('1.50x'),
      matching: find.byType(SimpleDialogOption),
    );
    expect(
      find.descendant(
        of: selectedOption,
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('1x'));
    await tester.pumpAndSettle();
    expect(controller.playbackSpeeds, [1.5, 1.0]);
  });

  testWidgets('playback routes stay interactive in more actions', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    SyncTvPlaybackModeOption? selectedMode;
    const modes = [
      SyncTvPlaybackModeOption(
        key: 'hls',
        urls: [
          SyncTvPlaybackUrlOption(
            name: 'HLS',
            url: 'https://example.test/live.m3u8',
            format: 'm3u8',
          ),
        ],
      ),
      SyncTvPlaybackModeOption(
        key: 'flv',
        urls: [
          SyncTvPlaybackUrlOption(
            name: 'FLV',
            url: 'https://example.test/live.flv',
            format: 'flv',
          ),
        ],
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 400,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              extraBottomControls: [
                PlayerExtraControl(
                  label: 'Playback route',
                  icon: Icons.route_rounded,
                  control: PlaybackRouteControl(
                    modes: modes,
                    selectedModeKey: 'hls',
                    selectedMediaIndex: 0,
                    tooltip: 'Playback route',
                    compact: true,
                    onMediaSelected: (mode, _) async => selectedMode = mode,
                  ),
                ),
                const PlayerExtraControl(
                  label: 'Video track',
                  icon: Icons.high_quality_rounded,
                  control: SizedBox.square(
                    key: Key('adaptive_video_track_stub'),
                    dimension: 40,
                  ),
                ),
                const PlayerExtraControl(
                  label: 'Audio track',
                  icon: Icons.audiotrack_rounded,
                  control: SizedBox.square(
                    key: Key('adaptive_audio_track_stub'),
                    dimension: 40,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const Key('playback_route_button_compact')),
      findsNothing,
    );
    await tester.tap(find.byKey(const Key('playback_overflow_button')));
    await tester.pumpAndSettle();
    expect(find.text('Playback route'), findsOneWidget);
    expect(find.text('Video track'), findsOneWidget);
    expect(find.text('Audio track'), findsOneWidget);
    await tester.tap(find.byKey(const Key('playback_route_button_compact')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('playback_route_option_flv_0')));
    await tester.pumpAndSettle();

    expect(selectedMode?.key, 'flv');
    expect(tester.takeException(), isNull);
  });

  testWidgets('subtitle selection and subtitle style are separate controls', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    final overlay = _overlayPreferences();

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 400,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              overlayPreferences: overlay,
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              subtitles: const {
                'en': {'name': 'English'},
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('playback_overflow_button')));
    await tester.pumpAndSettle();

    expect(find.text('Subtitles'), findsOneWidget);
    expect(find.text('Subtitle settings'), findsOneWidget);
    expect(find.text('Video danmaku settings'), findsNothing);
    expect(find.text('Chat danmaku settings'), findsNothing);

    await tester.tap(find.text('Subtitle settings'));
    await tester.pumpAndSettle();
    expect(find.text('Subtitle style'), findsOneWidget);
    expect(find.text('Video danmaku style'), findsNothing);
    expect(find.text('Chat danmaku style'), findsNothing);
  });

  testWidgets('danmaku settings expose independent controls', (tester) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    final overlay = _overlayPreferences();
    final danmaku = DanmakuController(const _EmptyDanmakuSource())
      ..videoController = controller;
    addTearDown(danmaku.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 400,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              overlayPreferences: overlay,
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              danmakuController: danmaku,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('playback_overflow_button')));
    await tester.pumpAndSettle();

    expect(find.text('Video danmaku settings'), findsOneWidget);
    expect(find.text('Chat danmaku settings'), findsOneWidget);
    await tester.tap(find.text('Video danmaku settings'));
    await tester.pumpAndSettle();
    expect(find.text('Video danmaku style'), findsOneWidget);
    expect(find.text('Chat danmaku style'), findsNothing);
    expect(find.text('Danmaku size'), findsOneWidget);
    expect(find.text('Danmaku opacity'), findsOneWidget);
    expect(find.text('Danmaku speed'), findsOneWidget);
    expect(find.text('Danmaku area'), findsOneWidget);
    expect(find.text('Massive danmaku'), findsOneWidget);
  });

  testWidgets('danmaku layers keep a stable shared item list', (tester) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    final danmaku = DanmakuController(const _EmptyDanmakuSource())
      ..videoController = controller
      ..addItems(const [
        DanmakuItem(
          text: 'video comment',
          startTime: Duration.zero,
          endTime: Duration(seconds: 8),
          color: Colors.white,
        ),
        DanmakuItem(
          text: 'room chat',
          startTime: Duration.zero,
          endTime: Duration(seconds: 8),
          color: Colors.white,
          origin: DanmakuOrigin.chat,
        ),
      ]);
    addTearDown(danmaku.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            overlayPreferences: _overlayPreferences(),
            subtitleSource: const _EmptySubtitleSource(),
            controller: controller,
            title: 'Video',
            interactionMode: VideoPlayerInteractionMode.desktop,
            danmakuController: danmaku,
          ),
        ),
      ),
    );
    await tester.pump();

    Iterable<DanmakuOverlay> layers() =>
        tester.widgetList<DanmakuOverlay>(find.byType(DanmakuOverlay));
    expect(layers().map((layer) => layer.origin), {
      DanmakuOrigin.video,
      DanmakuOrigin.chat,
    });
    expect(
      layers().every((layer) => identical(layer.danmakuList, danmaku.items)),
      isTrue,
    );

    controller.value = controller.value.copyWith(
      position: const Duration(seconds: 1),
    );
    await tester.pump();

    expect(
      layers().every((layer) => identical(layer.danmakuList, danmaku.items)),
      isTrue,
    );
  });

  testWidgets('P2P media toggle lives in more actions and persists changes', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    final p2p = _p2pPreferences();

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 400,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              p2pMediaPreferences: p2p,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('playback_p2p_media_button')), findsNothing);
    await tester.tap(find.byKey(const Key('playback_overflow_button')));
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('playback_overflow_control_slot_4'));
    expect(find.text('P2P media delivery'), findsOneWidget);
    expect(
      find.descendant(of: row, matching: find.byType(Switch)),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Switch>(
            find.descendant(of: row, matching: find.byType(Switch)),
          )
          .value,
      isFalse,
    );

    await tester.tap(find.text('P2P media delivery'));
    await tester.pumpAndSettle();
    expect(p2p.enabled, isTrue);
    expect(find.byKey(const Key('playback_overflow_controls')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('P2P toggle closes more actions before the player is removed', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);
    final p2p = _p2pPreferences();
    final showPlayer = ValueNotifier(true);
    p2p.addListener(() => showPlayer.value = false);
    addTearDown(showPlayer.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: showPlayer,
            builder: (context, visible, _) => SizedBox(
              width: 300,
              height: 400,
              child: visible
                  ? CustomVideoPlayer(
                      volumePreferences: _volumePreferences(),
                      subtitleSource: const _EmptySubtitleSource(),
                      controller: controller,
                      title: 'Video',
                      interactionMode: VideoPlayerInteractionMode.desktop,
                      p2pMediaPreferences: p2p,
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('playback_overflow_button')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('P2P media delivery'));
    await tester.pumpAndSettle();

    expect(p2p.enabled, isTrue);
    expect(find.byKey(const Key('playback_overflow_controls')), findsNothing);
    expect(find.byKey(const Key('playback_overflow_button')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('playback route and more actions use shared control spacing', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 680,
            height: 400,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              extraBottomControls: const [
                PlayerExtraControl(
                  label: 'Playback route',
                  icon: Icons.route_rounded,
                  control: SizedBox.square(
                    key: Key('playback_route_stub'),
                    dimension: 40,
                    child: Icon(Icons.route_rounded),
                  ),
                ),
                PlayerExtraControl(
                  label: 'Video track',
                  icon: Icons.high_quality_rounded,
                  control: SizedBox.square(
                    key: Key('adaptive_video_track_stub'),
                    dimension: 40,
                    child: Icon(Icons.high_quality_rounded),
                  ),
                ),
                PlayerExtraControl(
                  label: 'Audio track',
                  icon: Icons.audiotrack_rounded,
                  control: SizedBox.square(
                    key: Key('adaptive_audio_track_stub'),
                    dimension: 40,
                    child: Icon(Icons.audiotrack_rounded),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final route = tester.getRect(find.byKey(const Key('playback_route_stub')));
    final videoTrack = tester.getRect(
      find.byKey(const Key('adaptive_video_track_stub')),
    );
    final audioTrack = tester.getRect(
      find.byKey(const Key('adaptive_audio_track_stub')),
    );
    final moreActions = tester.getRect(
      find.byKey(const Key('playback_overflow_button')),
    );
    expect(videoTrack.left - route.right, closeTo(4, 0.01));
    expect(audioTrack.left - videoTrack.right, closeTo(4, 0.01));
    expect(moreActions.left - audioTrack.right, closeTo(4, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('playback speed menu opens upward on desktop hover', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        isPlaying: true,
        size: Size(1920, 1080),
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final speed = byAppTooltip('Playback speed 1.00x');
    expect(speed, findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(speed));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final option = find.text('2x');
    final menu = find.byKey(const Key('playback_speed_menu_hover_region'));
    expect(option, findsOneWidget);
    expect(menu, findsOneWidget);
    expect(tester.getRect(option).bottom, lessThan(tester.getRect(speed).top));
    expect(
      tester.getRect(menu).bottom,
      closeTo(tester.getRect(speed).top, 0.01),
    );

    await mouse.moveTo(
      Offset(tester.getCenter(menu).dx, tester.getRect(menu).bottom - 1),
    );
    await tester.pump(const Duration(milliseconds: 1200));
    expect(option, findsOneWidget);

    for (var second = 1; second <= 3; second++) {
      controller.value = controller.value.copyWith(
        position: Duration(seconds: second),
      );
      await tester.pump(const Duration(milliseconds: 16));
      expect(option, findsOneWidget);
    }

    await mouse.moveTo(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(option, findsNothing);

    await tester.tap(speed);
    await tester.pump();
    expect(option, findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    expect(option, findsNothing);
  });

  testWidgets(
    'playback speed stays open while the pointer remains on the button',
    (tester) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          builder: buildThemedTestApp,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SizedBox(
              width: 900,
              height: 500,
              child: CustomVideoPlayer(
                volumePreferences: _volumePreferences(),
                subtitleSource: const _EmptySubtitleSource(),
                controller: controller,
                title: 'Video',
                interactionMode: VideoPlayerInteractionMode.desktop,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final speed = byAppTooltip('Playback speed 1.00x');
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer();
      final speedCenter = tester.getCenter(speed);
      await mouse.moveTo(speedCenter);
      await tester.pump(const Duration(milliseconds: 120));
      final option = find.text('2x');
      expect(option, findsOneWidget);

      await mouse.moveTo(speedCenter);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 350));
      expect(option, findsOneWidget);

      await mouse.moveTo(const Offset(10, 10));
      await tester.pump(const Duration(milliseconds: 350));
      expect(option, findsNothing);
    },
  );

  testWidgets('volume stays open while the pointer remains on the button', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        volume: 0.5,
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final button = find.byKey(const Key('desktop_volume_button'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer();
    final buttonCenter = tester.getCenter(button);
    await mouse.moveTo(buttonCenter);
    await tester.pump();
    final slider = find.byKey(const Key('desktop_volume_slider'));
    expect(slider, findsOneWidget);

    await mouse.moveTo(buttonCenter);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    expect(slider, findsOneWidget);

    await mouse.moveTo(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 350));
    expect(slider, findsNothing);
  });

  testWidgets(
    'playback refresh keeps downloaded subtitles and source changes use the latest URL',
    (tester) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          isInitialized: true,
        ),
      );
      final source = _RecordingSubtitleSource();
      addTearDown(controller.dispose);

      Widget player(
        String subtitleUrl, {
        String identity = 'media-1|direct|0',
      }) => MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: source,
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              playbackResourceIdentity: identity,
              subtitles: {
                'sub_0': {'name': 'English', 'url': subtitleUrl},
              },
            ),
          ),
        ),
      );

      await tester.pumpWidget(player('https://example.com/old.vtt'));
      await tester.pump();
      expect(source.requests, [Uri.parse('https://example.com/old.vtt')]);

      await tester.pumpWidget(player('https://example.com/refreshed.vtt'));
      await tester.pump();
      expect(source.requests, [Uri.parse('https://example.com/old.vtt')]);

      await tester.pumpWidget(
        player(
          'https://example.com/refreshed.vtt',
          identity: 'media-1|proxy|0',
        ),
      );
      await tester.pump();

      expect(source.requests, [
        Uri.parse('https://example.com/old.vtt'),
        Uri.parse('https://example.com/refreshed.vtt'),
      ]);
    },
  );

  testWidgets('loaded subtitles render while paused without a player tick', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        position: Duration(seconds: 2),
        isInitialized: true,
      ),
    );
    addTearDown(controller.dispose);
    final source = _ControlledSubtitleSource();
    final uri = Uri.parse('https://example.com/paused.vtt');
    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: source,
            controller: controller,
            title: 'Paused movie',
            interactionMode: VideoPlayerInteractionMode.desktop,
            subtitles: {
              'sub_0': {'name': 'English', 'url': uri.toString()},
            },
          ),
        ),
      ),
    );
    await tester.pump();
    source.documents[uri]!.complete(
      Uint8List.fromList(
        'WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nPaused subtitle'.codeUnits,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(controller.value.isPlaying, isFalse);
    expect(find.text('Paused subtitle'), findsOneWidget);
    controller.value = controller.value.copyWith(
      position: const Duration(seconds: 4),
    );
    await tester.pump();
    expect(find.text('Paused subtitle'), findsNothing);
  });

  testWidgets('renders Bilibili JSON subtitles', (tester) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 500,
            child: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _BilibiliJsonSubtitleSource(),
              controller: controller,
              title: 'Bilibili',
              interactionMode: VideoPlayerInteractionMode.desktop,
              subtitles: const {
                'sub_0': {
                  'name': 'Chinese',
                  'url': 'https://example.com/subtitle.json',
                  'format': 'json',
                },
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    controller.value = controller.value.copyWith(
      position: const Duration(seconds: 2),
    );
    await tester.pump();

    expect(find.text('Bilibili subtitle'), findsOneWidget);
  });

  testWidgets(
    'subtitle localization uses its own delivery and only reloads for a new swarm',
    (tester) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          isInitialized: true,
        ),
      );
      final source = _RecordingSubtitleSource();
      addTearDown(controller.dispose);
      final localized = Uri.parse('http://127.0.0.1:43123/root');
      final deliveries = <P2pResourceDelivery>[];

      Widget player({required String url, required String swarmId}) =>
          MaterialApp(
            builder: buildThemedTestApp,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: CustomVideoPlayer(
                volumePreferences: _volumePreferences(),
                subtitleSource: source,
                controller: controller,
                title: 'Video',
                playbackResourceIdentity: 'media-1|direct|0',
                subtitles: {
                  'sub_0': {
                    'name': 'English',
                    'url': url,
                    'headers': {'Authorization': 'Bearer origin'},
                    'p2pDelivery': P2pResourceDelivery(
                      swarmId: swarmId,
                      swarmTicket: 'ticket-$url',
                    ),
                  },
                },
                resolveSubtitleResource: (url, headers, delivery) async {
                  deliveries.add(delivery);
                  return LocalizedPlaybackResource(uri: localized);
                },
              ),
            ),
          );

      await tester.pumpWidget(
        player(url: 'https://origin.example/first.vtt', swarmId: 'sm3_first'),
      );
      await tester.pump();
      expect(source.requests, [localized]);
      expect(source.requestHeaders.single, isEmpty);
      expect(deliveries.single.swarmId, 'sm3_first');

      await tester.pumpWidget(
        player(
          url: 'https://origin.example/refreshed.vtt',
          swarmId: 'sm3_first',
        ),
      );
      await tester.pump();
      expect(source.requests, [localized]);

      await tester.pumpWidget(
        player(
          url: 'https://origin.example/replaced.vtt',
          swarmId: 'sm3_second',
        ),
      );
      await tester.pump();
      expect(source.requests, [localized, localized]);
      expect(deliveries.last.swarmId, 'sm3_second');
    },
  );

  testWidgets('subtitle without P2P delivery loads its origin directly', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
      ),
    );
    final source = _RecordingSubtitleSource();
    addTearDown(controller.dispose);
    var localizedCalls = 0;
    var p2pDeactivations = 0;
    final origin = Uri.parse('https://origin.example/subtitle.vtt');
    const originHeaders = {'Authorization': 'Bearer origin'};

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: source,
            controller: controller,
            title: 'Video',
            playbackResourceIdentity: 'media-1|direct|0',
            subtitles: {
              'sub_0': {
                'name': 'English',
                'url': origin.toString(),
                'headers': originHeaders,
              },
            },
            resolveSubtitleResource: (url, headers, delivery) async {
              localizedCalls++;
              return LocalizedPlaybackResource(uri: Uri.parse(url));
            },
            onSubtitleP2pDeactivated: () => p2pDeactivations++,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(localizedCalls, 0);
    expect(p2pDeactivations, 1);
    expect(source.requests, [origin]);
    expect(source.requestHeaders, [originHeaders]);
  });

  testWidgets(
    'playback refresh replaces an in-flight subtitle request with the latest URL',
    (tester) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          isInitialized: true,
        ),
      );
      final source = _ControlledSubtitleSource();
      addTearDown(controller.dispose);

      Widget player(String subtitleUrl) => MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: source,
            controller: controller,
            title: 'Video',
            playbackResourceIdentity: 'media-1|direct|0',
            subtitles: {
              'sub_0': {'name': 'English', 'url': subtitleUrl},
            },
          ),
        ),
      );

      final oldUrl = Uri.parse('https://example.com/old.vtt');
      final latestUrl = Uri.parse('https://example.com/latest.vtt');
      await tester.pumpWidget(player(oldUrl.toString()));
      await tester.pump();
      await tester.pumpWidget(player(latestUrl.toString()));
      await tester.pump();

      expect(source.requests, [oldUrl, latestUrl]);
      source.documents[latestUrl]!.complete(
        Uint8List.fromList(
          'WEBVTT\n\n00:00:00.000 --> 00:00:10.000\nLatest'.codeUnits,
        ),
      );
      await tester.pump();
      source.documents[oldUrl]!.complete(
        Uint8List.fromList(
          'WEBVTT\n\n00:00:00.000 --> 00:00:10.000\nOld'.codeUnits,
        ),
      );
      await tester.pump();

      await tester.pumpWidget(player('https://example.com/newer-snapshot.vtt'));
      await tester.pump();
      expect(source.requests, [oldUrl, latestUrl]);
    },
  );

  testWidgets(
    'playback refresh retries a failed subtitle with the latest URL',
    (tester) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          isInitialized: true,
        ),
      );
      final source = _ControlledSubtitleSource();
      addTearDown(controller.dispose);

      Widget player(String subtitleUrl) => MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: source,
            controller: controller,
            title: 'Video',
            playbackResourceIdentity: 'media-1|direct|0',
            subtitles: {
              'sub_0': {'name': 'English', 'url': subtitleUrl},
            },
          ),
        ),
      );

      final failedUrl = Uri.parse('https://example.com/failed.vtt');
      final latestUrl = Uri.parse('https://example.com/latest.vtt');
      await tester.pumpWidget(player(failedUrl.toString()));
      await tester.pump();
      source.documents[failedUrl]!.complete(null);
      await tester.pump();

      await tester.pumpWidget(player(latestUrl.toString()));
      await tester.pump();
      expect(source.requests, [failedUrl, latestUrl]);
    },
  );

  testWidgets('picture-in-picture control invokes its callback', (
    tester,
  ) async {
    var invocationCount = 0;
    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: PictureInPictureControl(
            tooltip: 'Picture in picture',
            onPressed: () => invocationCount++,
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('picture_in_picture_button')));
    await tester.pump(const Duration(milliseconds: 200));

    expect(invocationCount, 1);
  });

  testWidgets('Escape exits fullscreen without entering it from the room', (
    tester,
  ) async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse('https://example.test/video.mp4'),
    );
    addTearDown(controller.dispose);
    var fullscreen = false;
    var toggles = 0;
    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: CustomVideoPlayer(
              volumePreferences: _volumePreferences(),
              subtitleSource: const _EmptySubtitleSource(),
              controller: controller,
              title: 'Video',
              interactionMode: VideoPlayerInteractionMode.desktop,
              isFullScreen: fullscreen,
              onToggleFullScreen: () => setState(() {
                fullscreen = !fullscreen;
                toggles++;
              }),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(toggles, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pump();
    expect(fullscreen, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(fullscreen, isFalse);
    expect(toggles, 2);
  });

  testWidgets('desktop P shortcut enters picture-in-picture', (tester) async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse('https://example.com/video.mp4'),
    );
    var invocationCount = 0;
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: const _EmptySubtitleSource(),
            controller: controller,
            title: 'Video',
            interactionMode: VideoPlayerInteractionMode.desktop,
            onPictureInPictureChanged: (active) {
              expect(active, isTrue);
              invocationCount++;
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);

    expect(invocationCount, 1);
  });

  testWidgets('picture-in-picture playback options switch source and quality', (
    tester,
  ) async {
    String? selected;
    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        home: Scaffold(
          body: Center(
            child: PictureInPicturePlaybackOptionsControl(
              tooltip: 'Playback route',
              icon: Icons.route_rounded,
              buttonKey: const Key('picture_in_picture_playback_route_toggle'),
              optionKeyPrefix: 'picture_in_picture_playback_route_option',
              choices: const [
                PictureInPicturePlaybackChoice(
                  value: 'direct|0',
                  groupLabel: 'Direct',
                  label: '360p',
                  selected: true,
                ),
                PictureInPicturePlaybackChoice(
                  value: 'direct|1',
                  groupLabel: 'Direct',
                  label: '1080p',
                  selected: false,
                ),
                PictureInPicturePlaybackChoice(
                  value: 'proxy|0',
                  groupLabel: 'Proxy',
                  label: '360p',
                  selected: false,
                ),
              ],
              onSelected: (value) => selected = value,
            ),
          ),
        ),
      ),
    );

    expect(find.text('Direct'), findsNothing);
    await tester.tap(
      find.byKey(const Key('picture_in_picture_playback_route_toggle')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Direct'), findsOneWidget);
    expect(find.text('Proxy'), findsOneWidget);
    await tester.tap(
      find.byKey(
        const ValueKey('picture_in_picture_playback_route_option_direct|1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(selected, 'direct|1');
  });

  testWidgets('picture-in-picture exposes volume and playback speed controls', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 202));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        size: Size(1920, 1080),
        volume: 0.25,
      ),
    );
    final danmakuController = DanmakuController(const _EmptyDanmakuSource());
    double? selectedSpeed;
    addTearDown(controller.dispose);
    addTearDown(danmakuController.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: PictureInPicturePlaybackSurface(
          controller: controller,
          danmakuController: danmakuController,
          emptyState: const SizedBox.shrink(),
          canControlPlayback: true,
          onPlaybackSpeedChanged: (speed) => selectedSpeed = speed,
        ),
      ),
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(
      tester.getCenter(find.byKey(const Key('picture_in_picture_surface'))),
    );
    await tester.pump();

    final volumeButton = find.byKey(
      const Key('picture_in_picture_volume_button'),
    );
    final speedButton = find.byKey(
      const Key('picture_in_picture_playback_speed_button'),
    );
    expect(volumeButton, findsOneWidget);
    expect(speedButton, findsOneWidget);

    await tester.tap(volumeButton);
    await tester.pumpAndSettle();
    final volumeSlider = find.byKey(
      const Key('picture_in_picture_volume_slider'),
    );
    expect(volumeSlider, findsOneWidget);
    await tester.tap(volumeSlider);
    await tester.pump();
    expect(controller.volumes, isNotEmpty);

    await tester.tapAt(const Offset(2, 2));
    await tester.pumpAndSettle();
    await mouse.moveTo(
      tester.getCenter(find.byKey(const Key('picture_in_picture_surface'))),
    );
    await tester.pump();
    await tester.tap(speedButton);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('picture_in_picture_speed_options_list')),
      findsOneWidget,
    );
    expect(find.byType(Scrollbar), findsNothing);
    await tester.tap(
      find.byKey(const ValueKey('picture_in_picture_speed_option_1.5')),
    );
    await tester.pumpAndSettle();

    expect(controller.playbackSpeeds, [1.5]);
    expect(selectedSpeed, 1.5);

    await mouse.moveTo(
      tester.getCenter(find.byKey(const Key('picture_in_picture_surface'))),
    );
    await tester.pump();
    await tester.tap(speedButton);
    await tester.pumpAndSettle();
    final speedList = find.byKey(
      const Key('picture_in_picture_speed_options_list'),
    );
    final speedListCenter = tester.getCenter(speedList);
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: speedListCenter,
        scrollDelta: const Offset(0, 100),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey('picture_in_picture_speed_option_0.5')),
      findsOneWidget,
    );
  });

  testWidgets('picture-in-picture keeps an empty playback surface mounted', (
    tester,
  ) async {
    final danmakuController = DanmakuController(const _EmptyDanmakuSource());
    var exitCount = 0;
    var previousCount = 0;
    var nextCount = 0;
    var syncCount = 0;
    var dragCount = 0;
    addTearDown(danmakuController.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: PictureInPicturePlaybackSurface(
          controller: null,
          danmakuController: danmakuController,
          emptyState: const Text('Waiting for playback'),
          exitTooltip: 'Return to room',
          playbackOptionsControls: const [
            SizedBox(key: Key('test_playback_options')),
          ],
          diagnostics: const SizedBox(key: Key('test_playback_diagnostics')),
          onPrevious: () => previousCount++,
          onNext: () => nextCount++,
          onSync: () => syncCount++,
          onDragStart: () => dragCount++,
          onExit: () => exitCount++,
        ),
      ),
    );

    expect(find.byKey(const Key('picture_in_picture_surface')), findsOneWidget);
    expect(find.text('Waiting for playback'), findsOneWidget);
    expect(
      find.byKey(const Key('picture_in_picture_exit_button')),
      findsNothing,
    );
    expect(find.byKey(const Key('test_playback_options')), findsNothing);
    expect(find.byKey(const Key('test_playback_diagnostics')), findsNothing);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(
      tester.getCenter(find.byKey(const Key('picture_in_picture_surface'))),
    );
    await tester.pump();
    expect(
      find.byKey(const Key('picture_in_picture_exit_button')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('test_playback_options')), findsOneWidget);
    expect(
      find.byKey(const Key('picture_in_picture_playback_options_button_0')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('test_playback_diagnostics')), findsOneWidget);
    await tester.tap(
      find.byKey(const Key('picture_in_picture_previous_button')),
    );
    await tester.tap(find.byKey(const Key('picture_in_picture_next_button')));
    await tester.tap(find.byKey(const Key('picture_in_picture_sync_button')));
    expect(previousCount, 1);
    expect(nextCount, 1);
    expect(syncCount, 1);
    final surface = find.byKey(const Key('picture_in_picture_surface'));
    await tester.tap(surface);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.dragFrom(tester.getCenter(surface), const Offset(20, 0));
    expect(dragCount, 1);
    expect(exitCount, 0);
    await tester.tap(find.byKey(const Key('picture_in_picture_exit_button')));
    expect(exitCount, 1);
    await tester.tap(surface);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(surface);
    await tester.pumpAndSettle();
    expect(exitCount, 2);
  });

  testWidgets('playback navigation invokes previous and next callbacks', (
    tester,
  ) async {
    var previousCount = 0;
    var nextCount = 0;
    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        home: Scaffold(
          body: PlaybackNavigationControls(
            previousTooltip: 'Previous video',
            nextTooltip: 'Next video',
            onPrevious: () => previousCount++,
            onNext: () => nextCount++,
            center: const SizedBox(
              key: Key('playback_center_control'),
              width: 40,
              height: 40,
            ),
          ),
        ),
      ),
    );

    expect(find.byKey(const Key('playback_previous_button')), findsOneWidget);
    expect(find.byKey(const Key('playback_next_button')), findsOneWidget);
    final previousCenter = tester.getCenter(
      find.byKey(const Key('playback_previous_button')),
    );
    final playbackCenter = tester.getCenter(
      find.byKey(const Key('playback_center_control')),
    );
    final nextCenter = tester.getCenter(
      find.byKey(const Key('playback_next_button')),
    );
    expect(previousCenter.dx, lessThan(playbackCenter.dx));
    expect(playbackCenter.dx, lessThan(nextCenter.dx));
    await tester.tap(find.byKey(const Key('playback_previous_button')));
    await tester.tap(find.byKey(const Key('playback_next_button')));
    await tester.pump(const Duration(milliseconds: 200));

    expect(previousCount, 1);
    expect(nextCount, 1);
  });

  testWidgets('playback navigation keeps disabled boundary buttons visible', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        builder: buildThemedTestApp,
        home: Scaffold(
          body: PlaybackNavigationControls(
            previousTooltip: 'Previous video',
            nextTooltip: 'Next video',
          ),
        ),
      ),
    );

    expect(find.byIcon(Icons.skip_previous_rounded), findsOneWidget);
    expect(find.byIcon(Icons.skip_next_rounded), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const Key('playback_previous_button'))),
      const Size(40, 40),
    );
    expect(
      tester.getSize(find.byKey(const Key('playback_next_button'))),
      const Size(40, 40),
    );
  });

  group('narrow mobile playback', () {
    final overflow = find.byKey(const Key('playback_overflow_button'));
    final menu = find.byKey(const Key('playback_overflow_controls'));

    Future<_RecordingVideoPlayerController> mount(
      WidgetTester tester, {
      VoidCallback? onSurfaceFullScreen,
      VoidCallback? onTrueFullScreen,
      VoidCallback? onUseProxy,
      ViewerQualityControl? viewerQuality,
      bool canControlPlayback = true,
      ValueChanged<bool>? onUserPlaybackStateChanged,
    }) async {
      await tester.binding.setSurfaceSize(const Size(375, 812));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          position: Duration(seconds: 15),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: buildThemedTestApp,
          locale: viewerQuality == null ? null : const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AspectRatio(
              aspectRatio: 16 / 9,
              child: CustomVideoPlayer(
                volumePreferences: _volumePreferences(),
                subtitleSource: const _EmptySubtitleSource(),
                controller: controller,
                title: 'Video',
                interactionMode: VideoPlayerInteractionMode.mobile,
                onToggleFullScreen: () => fail('Unexpected fullscreen toggle'),
                onSurfaceFullScreen: onSurfaceFullScreen,
                onTrueFullScreen: onTrueFullScreen,
                onUseProxy: onUseProxy,
                viewerQuality: viewerQuality,
                canControlPlayback: canControlPlayback,
                isPlaybackExpectedToBePlaying: () => true,
                onUserPlaybackStateChanged: onUserPlaybackStateChanged,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return controller;
    }

    testWidgets(
      'true fullscreen stays inline and web fullscreen moves to More',
      (tester) async {
        final actions = <String>[];
        await mount(
          tester,
          onTrueFullScreen: () => actions.add('native'),
          onSurfaceFullScreen: () => actions.add('web'),
        );
        final l10n = AppLocalizations.of(
          tester.element(find.byType(CustomVideoPlayer)),
        );
        expect(
          find.byKey(const Key('playback_surface_fullscreen_button')),
          findsNothing,
        );
        expect(find.byIcon(Icons.smart_display_rounded), findsNothing);
        await tester.tap(find.byKey(const Key('playback_fullscreen_button')));
        // Safari's native fullscreen call needs the original tap gesture.
        expect(actions, ['native']);

        await tester.tap(overflow);
        await tester.pumpAndSettle();
        final web = find.descendant(
          of: menu,
          matching: find.text(l10n.webFullscreen),
        );
        expect(web, findsOneWidget);
        expect(
          find.descendant(
            of: menu,
            matching: find.byIcon(Icons.smart_display_rounded),
          ),
          findsOneWidget,
        );
        await tester.tap(web);
        await tester.pumpAndSettle();
        expect(actions, ['native', 'web']);
        expect(menu, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('More lets a direct viewer switch to the proxy', (
      tester,
    ) async {
      var calls = 0;
      await mount(tester, onUseProxy: () => calls++);
      final action = find.byKey(const Key('playback_route_action'));
      expect(action, findsNothing);
      await tester.tap(overflow);
      await tester.pumpAndSettle();
      expect(find.descendant(of: menu, matching: action), findsOneWidget);
      expect(find.byKey(const Key('playback_quality_action')), findsNothing);
      final l10n = AppLocalizations.of(tester.element(action));
      expect(
        find.descendant(
          of: action,
          matching: find.text(l10n.baiduDirectPlaybackAction),
        ),
        findsOneWidget,
      );
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(menu, findsNothing);
    });

    testWidgets('viewers without room control can change only their quality', (
      tester,
    ) async {
      final changes = <ViewerQuality>[];
      final controller = await mount(
        tester,
        canControlPlayback: false,
        onUseProxy: () => fail('Unexpected proxy switch'),
        onUserPlaybackStateChanged: (_) => fail('Unexpected room command'),
        viewerQuality: (selected: ViewerQuality.hd, onSelected: changes.add),
      );
      final quality = find.byKey(const Key('playback_quality_action'));
      for (final choice in ViewerQuality.values.where(
        (v) => v != ViewerQuality.browserOriginal,
      )) {
        await tester.tap(overflow);
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: quality, matching: find.text('高清 720p')),
          findsOneWidget,
        );
        await tester.tap(quality);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('playback_quality_browserOriginal')),
          findsNothing,
        );
        for (final label in ['原画', '自动', '流畅 480p', '高清 720p']) {
          expect(
            find.descendant(of: menu, matching: find.text(label)),
            findsOneWidget,
          );
        }
        expect(find.byIcon(Icons.radio_button_checked_rounded), findsOneWidget);
        await tester.tap(find.byKey(Key('playback_quality_${choice.name}')));
        await tester.pumpAndSettle();
        expect(menu, findsNothing);
      }
      expect(changes, [
        ViewerQuality.original,
        ViewerQuality.adaptive,
        ViewerQuality.smooth,
      ]);
      expect(controller.playCalls, 0);
      expect(controller.pauseCalls, 0);
      expect(controller.seekPositions, isEmpty);
      expect(controller.playbackSpeeds, isEmpty);
    });

    testWidgets('a viewer can resume locally without controlling the room', (
      tester,
    ) async {
      final reported = <bool>[];
      final controller = await mount(
        tester,
        canControlPlayback: false,
        onUserPlaybackStateChanged: reported.add,
      );
      expect(controller.value.isPlaying, isFalse);
      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await tester.pump();
      expect(controller.playCalls, 1);
      expect(controller.value.isPlaying, isTrue);
      expect(controller.seekPositions, isEmpty);
      expect(reported, isEmpty);
    });
  });

  testWidgets('web build shows separate web and true fullscreen buttons', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
      ),
    );
    addTearDown(controller.dispose);
    var surfaceFullScreenCalls = 0;
    var trueFullScreenCalls = 0;
    var toggleCalls = 0;

    Widget player({
      VoidCallback? onSurfaceFullScreen,
      VoidCallback? onTrueFullScreen,
    }) => MaterialApp(
      builder: buildThemedTestApp,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: CustomVideoPlayer(
          volumePreferences: _volumePreferences(),
          subtitleSource: const _EmptySubtitleSource(),
          controller: controller,
          title: 'Video',
          interactionMode: VideoPlayerInteractionMode.desktop,
          onToggleFullScreen: () => toggleCalls++,
          onSurfaceFullScreen: onSurfaceFullScreen,
          onTrueFullScreen: onTrueFullScreen,
        ),
      ),
    );

    // Surface fullscreen provided (web or desktop): both buttons render and
    // invoke their own callbacks.
    await tester.pumpWidget(
      player(
        onSurfaceFullScreen: () => surfaceFullScreenCalls++,
        onTrueFullScreen: () => trueFullScreenCalls++,
      ),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const Key('playback_surface_fullscreen_button')),
    );
    await tester.pump();
    expect(surfaceFullScreenCalls, 1);
    expect(trueFullScreenCalls, 0);
    await tester.tap(find.byKey(const Key('playback_fullscreen_button')));
    await tester.pump();
    expect(trueFullScreenCalls, 1);
    expect(toggleCalls, 0);

    // Without a true fullscreen callback the second button drives the toggle.
    toggleCalls = 0;
    trueFullScreenCalls = 0;
    await tester.pumpWidget(
      player(
        onSurfaceFullScreen: () => surfaceFullScreenCalls++,
        onTrueFullScreen: null,
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('playback_fullscreen_button')));
    await tester.pump();
    expect(toggleCalls, 1);
    expect(trueFullScreenCalls, 0);

    // No surface fullscreen (mobile): only the single fullscreen button,
    // falling back to the toggle callback.
    toggleCalls = 0;
    trueFullScreenCalls = 0;
    await tester.pumpWidget(player());
    await tester.pump();
    expect(
      find.byKey(const Key('playback_surface_fullscreen_button')),
      findsNothing,
    );
    expect(find.byKey(const Key('playback_fullscreen_button')), findsOneWidget);
    await tester.tap(find.byKey(const Key('playback_fullscreen_button')));
    await tester.pump();
    expect(
      toggleCalls,
      1,
      reason: 'native fallback drives the toggle callback',
    );
  });

  testWidgets('surface fullscreen button is absent while already fullscreen', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
      ),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: const _EmptySubtitleSource(),
            controller: controller,
            title: 'Video',
            isFullScreen: true,
            onToggleFullScreen: () {},
            onSurfaceFullScreen: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const Key('playback_surface_fullscreen_button')),
      findsNothing,
    );
    expect(find.byKey(const Key('playback_fullscreen_button')), findsOneWidget);
  });

  testWidgets('desktop controls hide after mouse idles while playing', (
    tester,
  ) async {
    final controller = _RecordingVideoPlayerController(
      const VideoPlayerValue(
        duration: Duration(minutes: 1),
        isInitialized: true,
        isPlaying: true,
      ),
    );
    addTearDown(controller.dispose);

    await tester.binding.setSurfaceSize(const Size(1200, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: _volumePreferences(),
            subtitleSource: const _EmptySubtitleSource(),
            controller: controller,
            title: 'Video',
            interactionMode: VideoPlayerInteractionMode.desktop,
            onToggleFullScreen: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    final center = tester.getCenter(
      find.byKey(const Key('playback_controls_layer')),
    );
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 8,
    );
    await gesture.addPointer(location: center);
    addTearDown(gesture.removePointer);
    await tester.pump();
    await gesture.moveTo(center + const Offset(1, 0));
    await tester.pump();
    expect(_bottomBarVisible(tester), isTrue, reason: 'hover shows controls');

    // Idle inside the player: the idle hide must still fire.
    await tester.pump(const Duration(seconds: 4));
    expect(
      _bottomBarVisible(tester),
      isFalse,
      reason: 'controls must hide after the mouse goes quiet',
    );

    // Moving again reveals them.
    await gesture.moveTo(center + const Offset(20, 0));
    await tester.pump();
    expect(
      _bottomBarVisible(tester),
      isTrue,
      reason: 'movement shows controls',
    );

    // Pausing stops the idle hide.
    await tester.pump(const Duration(seconds: 4));
    await gesture.moveTo(center - const Offset(20, 0));
    await tester.pump();
    controller.value = controller.value.copyWith(isPlaying: false);
    await tester.pump(const Duration(seconds: 4));
    expect(
      _bottomBarVisible(tester),
      isTrue,
      reason: 'paused playback keeps the controls visible',
    );
  });

  group('desktop keyboard and center controls drive playback', () {
    Widget mountPlayer(
      _RecordingVideoPlayerController controller, {
      PlayerVolumePreferencesController? volumePreferences,
      bool canControlPlayback = true,
      bool isLive = false,
      void Function(bool isPlaying)? onPlaybackStateChanged,
    }) {
      return MaterialApp(
        builder: buildThemedTestApp,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CustomVideoPlayer(
            volumePreferences: volumePreferences ?? _volumePreferences(),
            subtitleSource: const _EmptySubtitleSource(),
            controller: controller,
            title: 'Video',
            interactionMode: VideoPlayerInteractionMode.desktop,
            canControlPlayback: canControlPlayback,
            isLive: isLive,
            onUserPlaybackStateChanged: onPlaybackStateChanged,
          ),
        ),
      );
    }

    /// Volume steps accumulate float noise (0.9 + 0.05); compare cents.
    List<double> centsOf(List<double> volumes) =>
        volumes.map((volume) => (volume * 100).roundToDouble() / 100).toList();

    /// The player restores the persisted volume on mount, so tests that
    /// assert volume changes must preset (and load) the store first.
    Future<PlayerVolumePreferencesController> presetVolume(
      WidgetTester tester, {
      double volume = 1,
      double lastAudibleVolume = 1,
    }) async {
      final store = _MemoryPlayerVolumeStore()
        ..values = PlayerVolumePreferenceValues(
          volume: volume,
          lastAudibleVolume: lastAudibleVolume,
        );
      final preferences = PlayerVolumePreferencesController(store: store);
      await preferences.load();
      return preferences;
    }

    testWidgets('space and K toggle playback and report to the host', (
      tester,
    ) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 2),
          position: Duration(seconds: 30),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);
      final reported = <bool>[];

      await tester.pumpWidget(
        mountPlayer(controller, onPlaybackStateChanged: reported.add),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(controller.playCalls, 1, reason: 'space resumes a paused player');
      expect(reported, [true]);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.pumpAndSettle();
      expect(controller.pauseCalls, 1, reason: 'K pauses a playing player');
      expect(reported, [true, false]);
    });

    testWidgets('resuming from the end restarts the media from the start', (
      tester,
    ) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 2),
          position: Duration(minutes: 2),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(mountPlayer(controller));
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();

      expect(controller.seekPositions, [Duration.zero]);
      expect(controller.playCalls, 1);
    });

    testWidgets('arrow keys seek by five seconds and clamp to the media', (
      tester,
    ) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(seconds: 12),
          position: Duration(seconds: 7),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(mountPlayer(controller));
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(controller.seekPositions, [
        const Duration(seconds: 12),
        const Duration(seconds: 7),
      ]);

      // Two more left arrows run into the start and clamp there.
      controller.value = controller.value.copyWith(
        position: const Duration(seconds: 1),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(controller.seekPositions, hasLength(4));
      expect(controller.seekPositions.last, Duration.zero);
    });

    testWidgets('arrow keys adjust volume in steps and clamp to the range', (
      tester,
    ) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          position: Duration(seconds: 10),
          volume: 0.9,
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);
      final preferences = await presetVolume(tester, volume: 0.9);

      await tester.pumpWidget(
        mountPlayer(controller, volumePreferences: preferences),
      );
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(centsOf(controller.volumes), [0.9, 0.95, 1.0]);

      for (var i = 0; i < 25; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      expect(centsOf(controller.volumes).last, 0.0);
    });

    testWidgets('M cycles between muted and the last audible volume', (
      tester,
    ) async {
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          position: Duration(seconds: 10),
          volume: 0.6,
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);
      final preferences = await presetVolume(
        tester,
        volume: 0.6,
        lastAudibleVolume: 0.6,
      );

      await tester.pumpWidget(
        mountPlayer(controller, volumePreferences: preferences),
      );
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pumpAndSettle();
      expect(centsOf(controller.volumes), [0.6, 0.0, 0.6]);

      // Pressing M from an externally silenced player restores the
      // remembered audible volume rather than the raw 1.0 default.
      controller.value = controller.value.copyWith(volume: 0.0);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pumpAndSettle();
      expect(centsOf(controller.volumes).last, 0.6);
    });

    testWidgets(
      'playback keys stay inert without control permission or on live',
      (tester) async {
        final muted = _RecordingVideoPlayerController(
          const VideoPlayerValue(
            duration: Duration(minutes: 1),
            position: Duration(seconds: 10),
            volume: 0.5,
            isInitialized: true,
            size: Size(1920, 1080),
          ),
        );
        addTearDown(muted.dispose);
        final preferences = await presetVolume(tester, volume: 0.5);

        await tester.pumpWidget(
          mountPlayer(
            muted,
            canControlPlayback: false,
            volumePreferences: preferences,
          ),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(muted.playCalls, 0);
        expect(muted.seekPositions, isEmpty);
        // Volume control needs no playback permission and still works.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        expect(centsOf(muted.volumes), [0.5, 0.55]);

        final live = _RecordingVideoPlayerController(
          const VideoPlayerValue(
            duration: Duration(minutes: 1),
            position: Duration(seconds: 10),
            isInitialized: true,
            size: Size(1920, 1080),
          ),
        );
        addTearDown(live.dispose);
        await tester.pumpWidget(mountPlayer(live, isLive: true));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(live.playCalls, 0);
        expect(live.seekPositions, isEmpty);
      },
    );

    testWidgets('the center play-pause control toggles playback', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      final controller = _RecordingVideoPlayerController(
        const VideoPlayerValue(
          duration: Duration(minutes: 1),
          position: Duration(seconds: 10),
          isInitialized: true,
          size: Size(1920, 1080),
        ),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(mountPlayer(controller));
      await tester.pump();

      final playButton = find.bySemanticsLabel('Play');
      expect(playButton, findsOneWidget);
      await tester.tap(playButton, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(controller.playCalls, 1);

      final pauseButton = find.bySemanticsLabel('Pause');
      expect(pauseButton, findsOneWidget);
      await tester.tap(pauseButton, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(controller.pauseCalls, 1);
      handle.dispose();
    });
  });
}
