import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mytube_mobile/main.dart';
import 'package:mytube_mobile/telemetry.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class UnavailableDocumentsDirectory extends PathProviderPlatform {
  @override
  Future<String?> getApplicationDocumentsPath() async => null;
}

class FakeVideoPlatform extends VideoPlayerPlatform {
  final players = <StreamController<VideoEvent>>[];
  int playCalls = 0;
  int disposed = 0;
  Duration position = Duration.zero;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final events = StreamController<VideoEvent>(onCancel: () async {});
    players.add(events);
    if (players.length != 1) {
      events.add(
        VideoEvent(
          eventType: VideoEventType.initialized,
          duration: const Duration(minutes: 2),
          size: const Size(160, 90),
        ),
      );
    }
    return players.length - 1;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => players[playerId].stream;

  @override
  Future<void> play(int playerId) async => playCalls++;

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> dispose(int playerId) async {
    disposed++;
    unawaited(players[playerId].close());
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<Duration> getPosition(int playerId) async => position;

  @override
  Future<void> seekTo(int playerId, Duration target) async => position = target;

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.expand();

  void buffer() {
    players.last.add(VideoEvent(eventType: VideoEventType.bufferingStart));
    players.last.add(
      VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: false,
      ),
    );
  }

  void finishBuffering() {
    players.last.add(VideoEvent(eventType: VideoEventType.bufferingEnd));
  }
}

void main() {
  testWidgets('recovers autoplay and keeps the same player when minimized', (
    tester,
  ) async {
    appTelemetry = MobileTelemetry(
      storage: const SecureTelemetryStorage(FlutterSecureStorage()),
      client: MockClient((_) async => http.Response('', 204)),
      startBackground: false,
    );
    addTearDown(appTelemetry.dispose);
    final previous = VideoPlayerPlatform.instance;
    final platform = FakeVideoPlatform();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = previous);
    final previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = UnavailableDocumentsDirectory();
    addTearDown(() => PathProviderPlatform.instance = previousPathProvider);
    const wakeChannel =
        'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMessageHandler(
      wakeChannel,
      (_) async => const StandardMessageCodec().encodeMessage([null]),
    );
    addTearDown(() => messenger.setMockMessageHandler(wakeChannel, null));
    const macWakeChannel = MethodChannel('wakelock_plus_macos');
    messenger.setMockMethodCallHandler(macWakeChannel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(macWakeChannel, null));

    final player = VideoPlayerPage.single(
      job: Job(
        id: 1,
        url: 'https://youtu.be/example',
        status: 'completed',
        title: 'Example',
        uploader: '',
        thumbnailUrl: '',
        error: '',
        createdAt: '',
      ),
      api: ApiService(baseUrl: 'https://example.test', token: ''),
    );
    bool minimized = false;
    bool closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: closed
                ? const Text('Library')
                : player.inShell(
                    minimized: minimized,
                    onMinimized: (value) => setState(() => minimized = value),
                    onClose: () => setState(() => closed = true),
                  ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(platform.players.single.hasListener, isTrue);
    platform.players.single.addError(
      PlatformException(code: 'video', message: 'Offline'),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Connection interrupted. Reconnecting…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(platform.playCalls, 1);

    final videoState = tester.state(find.byType(VideoPlayer));
    await tester.tap(find.byTooltip('Minimize player'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Expand player'), findsOneWidget);
    expect(tester.state(find.byType(VideoPlayer)), same(videoState));
    expect(platform.players.length, 2);
    expect(platform.disposed, 1);

    platform.buffer();
    await tester.pump();
    platform.finishBuffering();
    await tester.pump();
    expect(platform.playCalls, 2);

    platform.buffer();
    await tester.pump();
    await tester.tap(find.byTooltip('Pause'));
    platform.finishBuffering();
    await tester.pump();
    expect(platform.playCalls, 2);

    await tester.tap(find.byTooltip('Expand player'));
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(VideoPlayer)), same(videoState));
    await tester.tap(find.byTooltip('Video info'));
    await tester.pumpAndSettle();
    expect(find.text('Open source'), findsOneWidget);
    Navigator.of(tester.element(find.text('Open source'))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Minimize player'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Close player'));
    await tester.pumpAndSettle();
    expect(platform.disposed, 2);
  });
}
