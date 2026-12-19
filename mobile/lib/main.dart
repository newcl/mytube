import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'playback_progress.dart';
import 'player_recovery.dart';
import 'playlist.dart';
import 'mobile_pairing.dart';
import 'lan_discovery.dart';
import 'telemetry.dart';

const String kKeychainAccessGroup = 'E9PT7FP7N6.com.mytube.mytubeMobile';
const String kKeyServerUrl = 'mytube_server_url';
const String kKeyBearerToken = 'mytube_bearer_token';
const String kDefaultApiUrl = 'https://mytubeapi.elladali.com:8443';
const String kLegacyApiUrl = 'https://mytubeapi.elladali.com';
const String kDefaultToken = '';
const String kMobileAppVersion = '1.0.0';
late final MobileTelemetry appTelemetry;

Future<void> _openSource(BuildContext context, String url) async {
  final uri = Uri.tryParse(url);
  if (uri != null &&
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty) {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // Report launcher failures in the same way as an unavailable app.
    }
  }
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Could not open source URL')));
  }
}

void _copySource(BuildContext context, String url) {
  unawaited(Clipboard.setData(ClipboardData(text: url)));
  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(
      content: Text('Source URL copied'),
      duration: Duration(seconds: 2),
    ),
  );
}

// ── Models ───────────────────────────────────────────────────────────────────

class JobProgress {
  final double percent;
  final String speed;
  final String eta;
  JobProgress({required this.percent, required this.speed, required this.eta});
  factory JobProgress.fromJson(Map<String, dynamic> j) => JobProgress(
    percent: (j['percent'] as num?)?.toDouble() ?? 0,
    speed: j['speed'] as String? ?? '',
    eta: j['eta'] as String? ?? '',
  );
}

class Job {
  final int id;
  final String url;
  final String status;
  final String title;
  final String uploader;
  final String thumbnailUrl;
  final String error;
  final JobProgress? progress;
  final String createdAt;
  final String publishedAt;
  bool get isActive => status == 'queued' || status == 'downloading';
  Job({
    required this.id,
    required this.url,
    required this.status,
    required this.title,
    required this.uploader,
    required this.thumbnailUrl,
    required this.error,
    this.progress,
    required this.createdAt,
    this.publishedAt = '',
  });
  factory Job.fromJson(Map<String, dynamic> j) => Job(
    id: j['id'] as int,
    url: j['url'] as String? ?? '',
    status: j['status'] as String? ?? '',
    title: j['title'] as String? ?? '',
    uploader: j['uploader'] as String? ?? '',
    thumbnailUrl: j['thumbnail_url'] as String? ?? '',
    error: j['error'] as String? ?? '',
    progress: j['progress'] != null
        ? JobProgress.fromJson(j['progress'] as Map<String, dynamic>)
        : null,
    createdAt: j['created_at'] as String? ?? '',
    publishedAt: j['published_at'] as String? ?? '',
  );
}

class SubtitleSearchResult {
  const SubtitleSearchResult({
    required this.jobId,
    required this.title,
    required this.uploader,
    this.match = 'subtitle',
    required this.start,
    required this.duration,
    required this.text,
  });

  final int jobId;
  final String title;
  final String uploader;
  final String match;
  final double start;
  final double duration;
  final String text;

  factory SubtitleSearchResult.fromJson(Map<String, dynamic> json) =>
      SubtitleSearchResult(
        jobId: json['job_id'] as int,
        title: json['title'] as String? ?? '',
        uploader: json['uploader'] as String? ?? '',
        match: json['match'] as String? ?? 'subtitle',
        start: (json['start'] as num?)?.toDouble() ?? 0,
        duration: (json['duration'] as num?)?.toDouble() ?? 0,
        text: json['text'] as String? ?? '',
      );
}

// ── API service ───────────────────────────────────────────────────────────────

class ApiService {
  final String baseUrl;
  final String? fallbackBaseUrl;
  final String token;
  ApiService({
    required this.baseUrl,
    required this.token,
    this.fallbackBaseUrl,
  });
  Map<String, String> get _headers => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
  };
  Map<String, String> get mediaHeaders => {'Authorization': 'Bearer $token'};

  Future<http.Response> _getWithFallback(String path) async {
    try {
      return await http
          .get(Uri.parse('$baseUrl$path'), headers: _headers)
          .timeout(const Duration(seconds: 10));
    } on Object {
      final fallback = fallbackBaseUrl;
      if (fallback == null) rethrow;
      return http
          .get(Uri.parse('$fallback$path'), headers: _headers)
          .timeout(const Duration(seconds: 10));
    }
  }

  Future<List<Job>> listJobs({String? status, int? beforeId}) async {
    final params = <String, String>{'limit': '200'};
    if (status != null) params['status'] = status;
    if (beforeId != null) params['before_id'] = '$beforeId';
    final path = '/api/jobs?${Uri(queryParameters: params).query}';
    var res = await _getWithFallback(path);
    if (res.statusCode >= 500 && fallbackBaseUrl != null) {
      res = await http
          .get(Uri.parse('$fallbackBaseUrl$path'), headers: _headers)
          .timeout(const Duration(seconds: 10));
    }
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    final list = jsonDecode(res.body) as List;
    return list.map((j) => Job.fromJson(j as Map<String, dynamic>)).toList();
  }

  Future<List<Job>> listAllJobs({required String status}) async {
    final jobs = <Job>[];
    int? beforeId;
    do {
      final page = await listJobs(status: status, beforeId: beforeId);
      jobs.addAll(page);
      beforeId = page.isEmpty ? null : page.last.id;
      if (page.length < 200) break;
    } while (beforeId != null);
    return jobs;
  }

  Future<List<SubtitleSearchResult>> searchSubtitles(String query) async {
    final encoded = Uri.encodeQueryComponent(query.trim());
    var res = await _getWithFallback('/api/subtitles/search?q=$encoded');
    if (res.statusCode >= 500 && fallbackBaseUrl != null) {
      res = await http
          .get(
            Uri.parse('$fallbackBaseUrl/api/subtitles/search?q=$encoded'),
            headers: _headers,
          )
          .timeout(const Duration(seconds: 10));
    }
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    final payload = jsonDecode(res.body) as Map<String, dynamic>;
    final results = payload['results'] as List? ?? const [];
    return results
        .map(
          (result) =>
              SubtitleSearchResult.fromJson(result as Map<String, dynamic>),
        )
        .toList();
  }

  Future<int> createJob(String url) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/api/jobs'),
          headers: _headers,
          body: jsonEncode({'url': url}),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200 && res.statusCode != 201) {
      throw Exception(res.body.trim());
    }
    return (jsonDecode(res.body) as Map<String, dynamic>)['id'] as int;
  }

  Future<int> retryJob(int id) async {
    final res = await http
        .post(Uri.parse('$baseUrl/api/jobs/$id/retry'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) {
      throw Exception(res.body.trim());
    }
    return (jsonDecode(res.body) as Map<String, dynamic>)['id'] as int;
  }

  Future<void> deleteJob(int id) async {
    Future<http.Response> deleteAt(String endpoint) => http
        .delete(Uri.parse('$endpoint/api/jobs/$id'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    final fallback = fallbackBaseUrl;
    http.Response? res;
    try {
      res = await deleteAt(baseUrl);
    } on Exception {
      if (fallback == null) rethrow;
    }
    if (fallback != null && (res == null || res.statusCode >= 500)) {
      res = await deleteAt(fallback);
    }
    final status = res!.statusCode;
    if (status != 204 && status != 404) {
      throw Exception('HTTP $status');
    }
  }

  String fileUrl(int id) => '$baseUrl/files/$id';
  List<String> fileUrls(int id) => [
    fileUrl(id),
    if (fallbackBaseUrl != null) '$fallbackBaseUrl/files/$id',
  ];
}

// ── Local download manager ────────────────────────────────────────────────────

class LocalDownloadManager {
  LocalDownloadManager({
    required this.baseUrl,
    required this.token,
    this.fallbackBaseUrl,
  });
  final String baseUrl;
  final String? fallbackBaseUrl;
  final String token;

  Future<Directory> _dir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/mytube_offline');
    if (!await dir.exists()) await dir.create();
    return dir;
  }

  File _fileFor(Directory dir, int jobId) => File('${dir.path}/$jobId.mp4');

  Future<bool> isDownloaded(int jobId) async {
    try {
      return _fileFor(await _dir(), jobId).existsSync();
    } catch (_) {
      return false;
    }
  }

  Future<File?> getLocalFile(int jobId) async {
    try {
      final f = _fileFor(await _dir(), jobId);
      return f.existsSync() ? f : null;
    } catch (_) {
      return null;
    }
  }

  Future<Set<int>> localJobIds() async {
    try {
      final dir = await _dir();
      final ids = <int>{};
      await for (final entity in dir.list()) {
        final name = entity.path.split('/').last;
        if (name.endsWith('.mp4')) {
          final id = int.tryParse(name.replaceAll('.mp4', ''));
          if (id != null) ids.add(id);
        }
      }
      return ids;
    } catch (_) {
      return {};
    }
  }

  Future<File> download(int jobId, void Function(double) onProgress) async {
    final dir = await _dir();
    final file = _fileFor(dir, jobId);
    final tmpFile = File('${dir.path}/$jobId.tmp');

    Future<http.StreamedResponse> send(String endpoint) {
      final request = http.Request('GET', Uri.parse('$endpoint/files/$jobId'));
      request.headers['Authorization'] = 'Bearer $token';
      return request.send().timeout(const Duration(minutes: 30));
    }

    http.StreamedResponse response;
    var usedFallback = false;
    try {
      response = await send(baseUrl);
    } on Object {
      final fallback = fallbackBaseUrl;
      if (fallback == null) rethrow;
      usedFallback = true;
      response = await send(fallback);
    }
    if (!usedFallback &&
        response.statusCode >= 500 &&
        fallbackBaseUrl != null) {
      await response.stream.drain<void>();
      response = await send(fallbackBaseUrl!);
    }
    if (response.statusCode != 200) {
      throw Exception('HTTP ${response.statusCode}');
    }

    final total = response.contentLength ?? 0;
    int received = 0;
    final sink = tmpFile.openWrite();
    try {
      await for (final chunk in response.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) onProgress(received / total);
      }
    } finally {
      await sink.close();
    }
    await tmpFile.rename(file.path);
    onProgress(1.0);
    return file;
  }

  Future<void> deleteLocalFile(int jobId) async {
    try {
      final f = _fileFor(await _dir(), jobId);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}

// ── App ───────────────────────────────────────────────────────────────────────

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  const bootstrapStorage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock,
      groupId: kKeychainAccessGroup,
    ),
  );
  appTelemetry = MobileTelemetry(
    storage: const SecureTelemetryStorage(bootstrapStorage),
  );
  await appTelemetry.initialize(
    baseUrl: kDefaultApiUrl,
    token: kDefaultToken,
    appVersion: kMobileAppVersion,
  );
  runApp(const MyTubeApp());
}

class MyTubeApp extends StatelessWidget {
  const MyTubeApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Mytube',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFFF0000),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFFF0000),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      themeMode: ThemeMode.system,
      home: const MainShell(),
    );
  }
}

// ── Main shell ────────────────────────────────────────────────────────────────

class MainShell extends StatefulWidget {
  const MainShell({super.key});
  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> with WidgetsBindingObserver {
  int _index = 0;
  VideoPlayerPage? _player;
  bool _playerMinimized = false;
  ApiService _api = ApiService(baseUrl: kDefaultApiUrl, token: kDefaultToken);
  bool _settingsLoaded = false;
  String _publicApiUrl = kDefaultApiUrl;
  String _token = kDefaultToken;
  int _endpointGeneration = 0;
  Timer? _endpointMonitorTimer;
  late final PlaylistController _playlist;
  late final LanEndpointSelector _lanEndpointSelector;
  final _storage = const FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock,
      groupId: kKeychainAccessGroup,
    ),
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _playlist = PlaylistController();
    _lanEndpointSelector = LanEndpointSelector();
    unawaited(_playlist.load());
    _loadSettings().then((_) => _checkIncomingUrl());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _endpointMonitorTimer?.cancel();
    _lanEndpointSelector.close();
    _playlist.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _settingsLoaded) {
      _startEndpointMonitoring();
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _endpointMonitorTimer?.cancel();
    }
  }

  Future<void> _loadSettings() async {
    String url = kDefaultApiUrl;
    String token = kDefaultToken;
    try {
      final results = await Future.wait([
        _storage.read(key: kKeyServerUrl),
        _storage.read(key: kKeyBearerToken),
      ]).timeout(const Duration(seconds: 5));
      final storedUrl = results[0];
      final storedToken = results[1];
      if (storedUrl == kLegacyApiUrl) {
        url = kDefaultApiUrl;
      } else if (storedUrl != null &&
          storedUrl.isNotEmpty &&
          storedUrl != 'https://mytube.elladali.com' &&
          storedUrl != 'https://api.mytube.elladali.com') {
        url = storedUrl;
      }
      if (storedToken != null && storedToken.startsWith('mt_device_')) {
        token = storedToken;
      } else if (storedToken != null && storedToken.isNotEmpty) {
        // Remove legacy shared/admin credentials. New installs use one-time
        // pairing and keep only a per-device revocable credential.
        unawaited(_storage.delete(key: kKeyBearerToken));
      }
      // Persist corrected defaults back (best-effort)
      unawaited(_storage.write(key: kKeyServerUrl, value: url));
      if (token.isNotEmpty) {
        unawaited(_storage.write(key: kKeyBearerToken, value: token));
      }
    } catch (_) {
      // Keychain unavailable or timed out — proceed with defaults
    }
    if (!mounted) return;
    appTelemetry.configure(baseUrl: url, token: token);
    unawaited(appTelemetry.flush(ignoreBackoff: true));
    setState(() {
      _publicApiUrl = url;
      _token = token;
      _api = ApiService(baseUrl: url, token: token);
      _settingsLoaded = true;
    });
    _startEndpointMonitoring();
  }

  void _startEndpointMonitoring() {
    _endpointMonitorTimer?.cancel();
    unawaited(_selectBestEndpoint(_publicApiUrl, _token, discoveryAttempts: 3));
    _endpointMonitorTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      unawaited(_selectBestEndpoint(_publicApiUrl, _token));
    });
  }

  Future<void> _selectBestEndpoint(
    String publicUrl,
    String token, {
    int discoveryAttempts = 1,
  }) async {
    final generation = ++_endpointGeneration;
    String? lanUrl;
    final currentUrl = _api.baseUrl;
    if (currentUrl.startsWith('http://') &&
        await _lanEndpointSelector.isHealthy(currentUrl)) {
      lanUrl = currentUrl;
    } else {
      lanUrl = await _lanEndpointSelector.discover(attempts: discoveryAttempts);
    }
    if (!mounted || generation != _endpointGeneration) return;
    final nextUrl = lanUrl ?? publicUrl;
    if (_api.baseUrl == nextUrl && _api.token == token) return;
    setState(() {
      _api = ApiService(
        baseUrl: nextUrl,
        token: token,
        fallbackBaseUrl: lanUrl == null ? null : publicUrl,
      );
    });
  }

  Future<void> _checkIncomingUrl() async {
    try {
      const channel = MethodChannel('com.mytube.mobile/share');
      final url = await channel
          .invokeMethod<String>('getPendingUrl')
          .timeout(const Duration(seconds: 3));
      if (url != null && url.isNotEmpty && mounted) {
        await channel.invokeMethod('clearPendingUrl');
        try {
          await _api.createJob(url);
          appTelemetry.track(
            TelemetryEventName.downloadSubmitted,
            outcomeCode: 'share_extension',
          );
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Added to queue: $url'),
                backgroundColor: Colors.green,
              ),
            );
            setState(() => _index = 0);
          }
        } catch (_) {
          appTelemetry.track(
            TelemetryEventName.downloadFailed,
            outcomeCode: 'submit_error',
          );
        }
      }
    } catch (_) {}
  }

  void _openPlayer(VideoPlayerPage player) {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _player = player;
      _playerMinimized = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_settingsLoaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final pages = [
      JobsPage(api: _api, playlist: _playlist, onPlay: _openPlayer),
      PlaylistPage(api: _api, playlist: _playlist, onPlay: _openPlayer),
      SubmitPage(api: _api),
      SettingsPage(
        storage: _storage,
        onSaved: _loadSettings,
        activeApiUrl: _api.baseUrl,
      ),
    ];
    final player = _player;
    final fullscreen = player != null && !_playerMinimized;
    return PopScope(
      canPop: !fullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && fullscreen) setState(() => _playerMinimized = true);
      },
      child: Scaffold(
        body: Stack(
          fit: StackFit.expand,
          children: [
            Offstage(
              offstage: fullscreen,
              child: IndexedStack(index: _index, children: pages),
            ),
            if (player != null)
              player.inShell(
                minimized: _playerMinimized,
                onMinimized: (value) =>
                    setState(() => _playerMinimized = value),
                onClose: () => setState(() => _player = null),
              ),
          ],
        ),
        bottomNavigationBar: fullscreen
            ? null
            : NavigationBar(
                selectedIndex: _index,
                onDestinationSelected: (i) => setState(() => _index = i),
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.video_library_outlined),
                    selectedIcon: Icon(Icons.video_library),
                    label: 'Library',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.queue_music_outlined),
                    selectedIcon: Icon(Icons.queue_music),
                    label: 'Playlist',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.add_circle_outline),
                    selectedIcon: Icon(Icons.add_circle),
                    label: 'Submit',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.settings_outlined),
                    selectedIcon: Icon(Icons.settings),
                    label: 'Settings',
                  ),
                ],
              ),
      ),
    );
  }
}

// ── Jobs page ─────────────────────────────────────────────────────────────────

class JobsPage extends StatefulWidget {
  final ApiService api;
  final PlaylistController playlist;
  final ValueChanged<VideoPlayerPage>? onPlay;
  const JobsPage({
    super.key,
    required this.api,
    required this.playlist,
    this.onPlay,
  });
  @override
  State<JobsPage> createState() => _JobsPageState();
}

class _JobsPageState extends State<JobsPage> with WidgetsBindingObserver {
  List<Job> _jobs = [];
  bool _showQueue = false;
  String _librarySort = 'download_new';
  String _uploaderFilter = '';
  bool _loading = true;
  String? _error;
  Timer? _pollTimer;
  int _refreshGeneration = 0;

  // Bulk-select state
  bool _selectMode = false;
  final Set<int> _selected = {};
  int? _deletionTotal;
  int _deletionDone = 0;
  bool get _deleting => _deletionTotal != null;

  // Local offline downloads
  final Set<int> _locallyDownloaded = {};
  final Map<int, double> _downloading = {};
  final Set<int> _retrying = {};
  final TextEditingController _subtitleQueryController =
      TextEditingController();
  bool _showSubtitleSearch = false;
  bool _subtitleLoading = false;
  bool _subtitleSearched = false;
  List<SubtitleSearchResult> _subtitleResults = [];
  String? _subtitleError;
  LocalDownloadManager get _dlManager => LocalDownloadManager(
    baseUrl: widget.api.baseUrl,
    token: widget.api.token,
    fallbackBaseUrl: widget.api.fallbackBaseUrl,
  );

  void _enterSelectMode(int id) {
    if (_deleting) return;
    setState(() {
      _selectMode = true;
      _selected.add(id);
    });
  }

  void _exitSelectMode() {
    setState(() {
      _selectMode = false;
      _selected.clear();
    });
  }

  void _toggleSelect(int id) {
    if (_deleting) return;
    setState(() {
      if (_selected.contains(id)) {
        _selected.remove(id);
        if (_selected.isEmpty) _selectMode = false;
      } else {
        _selected.add(id);
      }
    });
  }

  Future<void> _deleteVideos(Set<int> ids, {bool all = false}) async {
    if (_deleting || ids.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(all ? 'Delete all videos shown?' : 'Delete selected?'),
        content: Text(
          'Delete ${ids.length} video${ids.length == 1 ? '' : 's'} and their files?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final deletableIds = _visibleJobs.where(_canDelete).map((job) => job.id);
    final pending = ids.intersection(deletableIds.toSet()).toList();
    if (pending.isEmpty) return;
    final api = widget.api;
    final downloads = _dlManager;
    setState(() {
      _selectMode = true;
      _deletionTotal = pending.length;
      _deletionDone = 0;
      _selected
        ..clear()
        ..addAll(pending);
    });
    final failed = <int>{};
    const batchSize = 4;
    for (var offset = 0; offset < pending.length; offset += batchSize) {
      final batch = pending.skip(offset).take(batchSize);
      final results = await Future.wait(
        batch.map((id) async {
          try {
            await api.deleteJob(id);
            unawaited(downloads.deleteLocalFile(id));
            return id;
          } catch (_) {
            failed.add(id);
            return null;
          }
        }),
      );
      if (!mounted) return;
      final deleted = results.whereType<int>().toSet();
      _refreshGeneration++;
      setState(() {
        _deletionDone += results.length;
        _loading = false;
        _jobs.removeWhere((job) => deleted.contains(job.id));
        _locallyDownloaded.removeAll(deleted);
        _selected.removeAll(deleted);
      });
    }
    setState(() {
      _deletionTotal = null;
      _selectMode = failed.isNotEmpty;
    });
    _schedulePoll();
    if (failed.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Could not delete ${failed.length} video${failed.length == 1 ? '' : 's'}. Try again.',
          ),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.playlist.addListener(_playlistChanged);
    _refresh();
    _loadLocalDownloads();
  }

  @override
  void didUpdateWidget(covariant JobsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playlist != widget.playlist) {
      oldWidget.playlist.removeListener(_playlistChanged);
      widget.playlist.addListener(_playlistChanged);
    }
    if (oldWidget.api.baseUrl != widget.api.baseUrl ||
        oldWidget.api.token != widget.api.token) {
      _refresh();
    }
  }

  void _playlistChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadLocalDownloads() async {
    final ids = await _dlManager.localJobIds();
    if (!mounted) return;
    setState(() {
      _locallyDownloaded.clear();
      _locallyDownloaded.addAll(ids);
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _subtitleQueryController.dispose();
    widget.playlist.removeListener(_playlistChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  void _schedulePoll() {
    _pollTimer?.cancel();
    if (_jobs.any((j) => j.isActive)) {
      _pollTimer = Timer(
        const Duration(seconds: 3),
        () => _refresh(silent: true),
      );
    }
  }

  Future<void> _refresh({bool silent = false}) async {
    final generation = ++_refreshGeneration;
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final results = await Future.wait([
        widget.api.listAllJobs(status: 'completed'),
        widget.api.listJobs(status: 'active'),
      ]);
      final jobs = [...results[1], ...results[0]];
      if (!mounted || generation != _refreshGeneration) return;
      setState(() {
        // On a first visit with no library yet, make active work discoverable
        // immediately. Once the user has a library, it remains the default.
        if (_jobs.isEmpty && results[0].isEmpty && results[1].isNotEmpty) {
          _showQueue = true;
        }
        _jobs = jobs;
        _loading = false;
        _error = null;
      });
      _schedulePoll();
    } catch (e) {
      if (!mounted || generation != _refreshGeneration) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _delete(Job job) async {
    if (_deleting || !_canDelete(job)) return;
    try {
      await widget.api.deleteJob(job.id);
      unawaited(_dlManager.deleteLocalFile(job.id));
      if (mounted) {
        _refreshGeneration++;
        setState(() {
          _jobs.removeWhere((j) => j.id == job.id);
          _locallyDownloaded.remove(job.id);
          _loading = false;
        });
        _schedulePoll();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Delete failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<void> _retry(Job job) async {
    if (job.url.isEmpty || _retrying.contains(job.id)) return;
    setState(() => _retrying.add(job.id));
    try {
      final id = await widget.api.retryJob(job.id);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text('Job #$id queued again'),
          duration: const Duration(seconds: 2),
        ),
      );
      await _refresh(silent: true);
    } catch (e) {
      if (mounted) {
        final messenger = ScaffoldMessenger.of(context);
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(
            content: Text('Retry failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _retrying.remove(job.id));
    }
  }

  Future<void> _play(Job job) async {
    await _playAt(job);
  }

  Future<void> _playAt(Job job, {Duration? initialPosition}) async {
    final localFile = await _dlManager.getLocalFile(job.id);
    if (!mounted) return;
    await _presentPlayer(
      context,
      VideoPlayerPage.single(
        job: job,
        api: widget.api,
        localFile: localFile,
        initialPosition: initialPosition,
      ),
      widget.onPlay,
    );
  }

  Future<void> _searchSubtitles() async {
    final query = _subtitleQueryController.text.trim();
    if (query.isEmpty || _subtitleLoading) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _subtitleLoading = true;
      _subtitleSearched = true;
      _subtitleResults = [];
      _subtitleError = null;
    });
    try {
      final results = await widget.api.searchSubtitles(query);
      if (!mounted) return;
      setState(() => _subtitleResults = results);
    } catch (_) {
      if (!mounted) return;
      setState(() => _subtitleError = 'Library search failed. Try again.');
    } finally {
      if (mounted) setState(() => _subtitleLoading = false);
    }
  }

  Future<void> _openSubtitleResult(SubtitleSearchResult result) async {
    Job? job;
    for (final candidate in _jobs) {
      if (candidate.id == result.jobId) {
        job = candidate;
        break;
      }
    }
    if (job == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('That video is no longer available.')),
      );
      return;
    }
    await _playAt(
      job,
      initialPosition: Duration(milliseconds: (result.start * 1000).round()),
    );
  }

  String _subtitleTimestamp(double seconds) {
    final total = seconds.round().clamp(0, 24 * 60 * 60);
    final hours = total ~/ 3600;
    final minutes = (total % 3600) ~/ 60;
    final remainingSeconds = total % 60;
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${remainingSeconds.toString().padLeft(2, '0')}';
    }
    return '$minutes:${remainingSeconds.toString().padLeft(2, '0')}';
  }

  void _addToPlaylist(Job job) {
    final added = widget.playlist.add(
      jobId: job.id,
      url: job.url,
      title: job.title.isEmpty ? job.url : job.title,
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          added ? 'Added to end of playlist' : 'Already in playlist',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _downloadToPhone(Job job) async {
    if (_downloading.containsKey(job.id)) return;
    setState(() => _downloading[job.id] = 0.0);
    try {
      await _dlManager.download(job.id, (progress) {
        if (mounted) setState(() => _downloading[job.id] = progress);
      });
      if (mounted) {
        setState(() {
          _downloading.remove(job.id);
          _locallyDownloaded.add(job.id);
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _downloading.remove(job.id));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Save failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final visibleJobs = _visibleJobs;
    final selectableIds = visibleJobs
        .where(_canDelete)
        .map((job) => job.id)
        .toSet();
    final selected = _selected.intersection(selectableIds);
    final allSelected =
        selectableIds.isNotEmpty && selectableIds.length == selected.length;
    return Scaffold(
      appBar: _selectMode
          ? AppBar(
              leading: IconButton(
                icon: const Icon(Icons.close),
                onPressed: _deleting ? null : _exitSelectMode,
              ),
              title: Text(
                _deleting
                    ? 'Deleting $_deletionDone of $_deletionTotal'
                    : '${selected.length} selected',
              ),
              bottom: _deleting
                  ? PreferredSize(
                      preferredSize: const Size.fromHeight(4),
                      child: LinearProgressIndicator(
                        value: _deletionDone / _deletionTotal!,
                      ),
                    )
                  : null,
              actions: [
                IconButton(
                  tooltip: allSelected ? 'Deselect all' : 'Select all',
                  icon: Icon(allSelected ? Icons.deselect : Icons.select_all),
                  onPressed: _deleting || selectableIds.isEmpty
                      ? null
                      : () => setState(() {
                          if (allSelected) {
                            _selected.clear();
                          } else {
                            _selected.clear();
                            _selected.addAll(selectableIds);
                          }
                        }),
                ),
                IconButton(
                  tooltip: 'Delete selected',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: _deleting || selected.isEmpty
                      ? null
                      : () => _deleteVideos(selected),
                ),
              ],
            )
          : null,
      body: _selectMode
          ? _buildLibraryContent(visibleJobs)
          : SafeArea(
              bottom: false,
              child: Column(
                children: [
                  _buildLibraryToolbar(selectableIds),
                  _buildJobTabs(),
                  _buildLibraryFilters(),
                  if (_showSubtitleSearch) _buildSubtitleResults(),
                  Expanded(child: _buildLibraryContent(visibleJobs)),
                ],
              ),
            ),
    );
  }

  Widget _buildLibraryToolbar(Set<int> selectableIds) {
    if (_showSubtitleSearch) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
        child: Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 42,
                child: TextField(
                  controller: _subtitleQueryController,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _searchSubtitles(),
                  decoration: const InputDecoration(
                    hintText: 'Search titles, uploaders, links, or subtitles…',
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(vertical: 8),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Search',
              onPressed: _subtitleLoading ? null : _searchSubtitles,
              icon: _subtitleLoading
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.arrow_forward),
            ),
            IconButton(
              tooltip: 'Close search',
              onPressed: () => setState(() {
                _showSubtitleSearch = false;
                _subtitleSearched = false;
                _subtitleResults = [];
                _subtitleError = null;
              }),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      );
    }
    return SizedBox(
      height: 44,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            IconButton(
              tooltip: 'Search library',
              onPressed: () => setState(() => _showSubtitleSearch = true),
              icon: const Icon(Icons.search),
            ),
            const Spacer(),
            if (selectableIds.isNotEmpty) ...[
              TextButton(
                onPressed: () => _deleteVideos(selectableIds, all: true),
                child: const Text('Delete all'),
              ),
              IconButton(
                tooltip: 'Select videos',
                onPressed: () => setState(() => _selectMode = true),
                icon: const Icon(Icons.check_box_outlined),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildJobTabs() {
    final libraryCount = _jobs.where((job) => job.status == 'completed').length;
    final queueCount = _jobs.length - libraryCount;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: ToggleButtons(
        isSelected: [!_showQueue, _showQueue],
        onPressed: (index) => setState(() => _showQueue = index == 1),
        borderRadius: BorderRadius.circular(10),
        constraints: const BoxConstraints(minHeight: 38, minWidth: 130),
        children: [
          Text('Library ($libraryCount)'),
          Text('Queue ($queueCount)'),
        ],
      ),
    );
  }

  Widget _buildLibraryFilters() {
    if (_showQueue || _jobs.where((job) => job.status == 'completed').isEmpty) {
      return const SizedBox.shrink();
    }
    final uploaders = {
      if (_uploaderFilter.isNotEmpty) _uploaderFilter,
      for (final job in _jobs)
        if (job.status == 'completed' && job.uploader.isNotEmpty) job.uploader,
    }.toList()..sort();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Row(
        children: [
          Expanded(
            child: DropdownButtonFormField<String>(
              initialValue: _librarySort,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Sort',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: const [
                DropdownMenuItem(
                  value: 'download_new',
                  child: Text('Downloaded: newest'),
                ),
                DropdownMenuItem(
                  value: 'download_old',
                  child: Text('Downloaded: oldest'),
                ),
                DropdownMenuItem(
                  value: 'published_new',
                  child: Text('Uploaded: newest'),
                ),
                DropdownMenuItem(
                  value: 'published_old',
                  child: Text('Uploaded: oldest'),
                ),
              ],
              onChanged: (value) => setState(() => _librarySort = value!),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: DropdownButtonFormField<String>(
              initialValue: _uploaderFilter,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Uploader',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: [
                const DropdownMenuItem(value: '', child: Text('All uploaders')),
                ...uploaders.map(
                  (uploader) => DropdownMenuItem(
                    value: uploader,
                    child: Text(uploader, overflow: TextOverflow.ellipsis),
                  ),
                ),
              ],
              onChanged: (value) => setState(() => _uploaderFilter = value!),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSubtitleResults() {
    if (!_subtitleSearched) return const SizedBox.shrink();
    final query = _subtitleQueryController.text.trim();
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 300),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: Theme.of(context).dividerColor),
        ),
      ),
      child: _subtitleError != null
          ? Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                _subtitleError!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            )
          : _subtitleLoading
          ? const SizedBox(height: 48)
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
                  child: Text(
                    '${_subtitleResults.length} result${_subtitleResults.length == 1 ? '' : 's'} for “$query”',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                if (_subtitleResults.isEmpty)
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: Text('No results found.'),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: _subtitleResults.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, index) {
                        final result = _subtitleResults[index];
                        return ListTile(
                          dense: true,
                          onTap: () => _openSubtitleResult(result),
                          leading: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: Theme.of(
                                context,
                              ).colorScheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              result.match == 'subtitle'
                                  ? _subtitleTimestamp(result.start)
                                  : 'Video',
                              style: const TextStyle(
                                fontSize: 12,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                          title: Text(
                            result.title.isEmpty ? 'Video' : result.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            result.text,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
    );
  }

  bool _canDelete(Job job) =>
      !job.isActive && !_downloading.containsKey(job.id);

  List<Job> get _visibleJobs =>
      (_showQueue
            ? _jobs.where((job) => job.status != 'completed').toList()
            : _jobs
                  .where(
                    (job) =>
                        job.status == 'completed' &&
                        (_uploaderFilter.isEmpty ||
                            job.uploader == _uploaderFilter),
                  )
                  .toList())
        ..sort((a, b) {
          if (_showQueue) return b.id.compareTo(a.id);
          final byDownload = _librarySort.startsWith('download');
          final aDate = byDownload ? a.createdAt : a.publishedAt;
          final bDate = byDownload ? b.createdAt : b.publishedAt;
          if (!byDownload && aDate.isEmpty != bDate.isEmpty) {
            return aDate.isEmpty ? 1 : -1;
          }
          final result = aDate.compareTo(bDate);
          return _librarySort.endsWith('_new') ? -result : result;
        });

  Widget _buildLibraryContent(List<Job> visibleJobs) {
    if (_loading && _jobs.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _jobs.isEmpty) return _buildError();
    if (visibleJobs.isEmpty) {
      if (!_showQueue &&
          _uploaderFilter.isNotEmpty &&
          _jobs.any((job) => job.status == 'completed')) {
        return const Center(child: Text('No videos from this uploader.'));
      }
      return _showQueue ? _buildQueueEmpty() : _buildEmpty();
    }
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView.builder(
        padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: visibleJobs.length,
        itemBuilder: (_, i) {
          final job = visibleJobs[i];
          final canDelete = _canDelete(job);
          return _JobCard(
            key: ValueKey(job.id),
            job: job,
            onDelete: canDelete ? () => _delete(job) : null,
            onPlay: _selectMode ? null : () => _play(job),
            selectMode: _selectMode && canDelete,
            selected: canDelete && _selected.contains(job.id),
            onLongPress: _deleting ? null : () => _enterSelectMode(job.id),
            onToggleSelect: _deleting ? null : () => _toggleSelect(job.id),
            isLocallyDownloaded: _locallyDownloaded.contains(job.id),
            downloadingProgress: _downloading[job.id],
            onDownloadToPhone: _selectMode ? null : () => _downloadToPhone(job),
            isInPlaylist: widget.playlist.contains(jobId: job.id, url: job.url),
            onAddToPlaylist: _selectMode ? null : () => _addToPlaylist(job),
            retrying: _retrying.contains(job.id),
            onRetry: _selectMode ? null : () => _retry(job),
          );
        },
      ),
    );
  }

  Widget _buildQueueEmpty() =>
      const Center(child: Text('No queued or active downloads.'));

  Widget _buildEmpty() => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.video_library_outlined,
          size: 64,
          color: Colors.grey.shade400,
        ),
        const SizedBox(height: 16),
        Text(
          'No downloads yet',
          style: TextStyle(fontSize: 18, color: Colors.grey.shade600),
        ),
        const SizedBox(height: 8),
        Text(
          'Use the Submit tab to add a YouTube URL',
          style: TextStyle(color: Colors.grey.shade500),
        ),
      ],
    ),
  );

  Widget _buildError() {
    final tokenMissing = widget.api.token.trim().isEmpty;
    final accessDenied = tokenMissing || _error!.contains('HTTP 401');
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              accessDenied ? Icons.key_off_outlined : Icons.cloud_off,
              size: 56,
              color: Colors.grey,
            ),
            const SizedBox(height: 16),
            Text(
              accessDenied
                  ? 'Server access needs setup'
                  : 'Could not reach server',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              accessDenied
                  ? 'Open Settings and scan a pairing code from the signed-in Mytube website.'
                  : _error!,
              style: const TextStyle(color: Colors.grey),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _refresh,
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Playlist page ─────────────────────────────────────────────────────────────

class PlaylistPage extends StatefulWidget {
  const PlaylistPage({
    super.key,
    required this.api,
    required this.playlist,
    this.onPlay,
  });

  final ApiService api;
  final PlaylistController playlist;
  final ValueChanged<VideoPlayerPage>? onPlay;

  @override
  State<PlaylistPage> createState() => _PlaylistPageState();
}

class _PlaylistPageState extends State<PlaylistPage>
    with WidgetsBindingObserver {
  List<Job> _jobs = [];
  bool _loading = true;
  String? _error;
  Timer? _pollTimer;
  int _refreshGeneration = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.playlist.addListener(_playlistChanged);
    _refresh();
  }

  @override
  void didUpdateWidget(covariant PlaylistPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playlist != widget.playlist) {
      oldWidget.playlist.removeListener(_playlistChanged);
      widget.playlist.addListener(_playlistChanged);
    }
    if (oldWidget.api.baseUrl != widget.api.baseUrl ||
        oldWidget.api.token != widget.api.token) {
      _refresh();
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    widget.playlist.removeListener(_playlistChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  void _playlistChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _refresh() async {
    final generation = ++_refreshGeneration;
    try {
      final jobs = await widget.api.listJobs();
      if (!mounted || generation != _refreshGeneration) return;
      setState(() {
        _jobs = jobs;
        _loading = false;
        _error = null;
      });
      _pollTimer?.cancel();
      if (jobs.any((job) => job.isActive)) {
        _pollTimer = Timer(const Duration(seconds: 3), _refresh);
      }
    } catch (error) {
      if (!mounted || generation != _refreshGeneration) return;
      setState(() {
        _loading = false;
        _error = error.toString();
      });
    }
  }

  Job? _jobFor(PlaylistItem item) {
    for (final job in _jobs) {
      if ((item.jobId != null && item.jobId == job.id) || item.url == job.url) {
        return job;
      }
    }
    return null;
  }

  bool _isPlayable(PlaylistItem item) => _jobFor(item)?.status == 'completed';

  Future<void> _playFrom(int requestedIndex) async {
    final items = widget.playlist.items;
    final startIndex = firstPlayableIndex(items, requestedIndex, _isPlayable);
    if (startIndex == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No playable videos from this point in the playlist.'),
        ),
      );
      return;
    }

    final playableOriginalIndices = <int>[];
    final jobs = <Job>[];
    for (var index = 0; index < items.length; index++) {
      final job = _jobFor(items[index]);
      if (job?.status == 'completed') {
        playableOriginalIndices.add(index);
        jobs.add(job!);
      }
    }
    final initialIndex = playableOriginalIndices.indexOf(startIndex);
    if (initialIndex < 0 || !mounted) return;

    appTelemetry.track(
      TelemetryEventName.playlistStarted,
      playbackMode: 'playlist',
    );

    await _presentPlayer(
      context,
      VideoPlayerPage.playlist(
        jobs: jobs,
        initialIndex: initialIndex,
        api: widget.api,
        sessionMinutes: widget.playlist.sessionMinutes,
      ),
      widget.onPlay,
    );
  }

  Future<void> _editItem(int index) async {
    final item = widget.playlist.items[index];
    final titleController = TextEditingController(text: item.title);
    final urlController = TextEditingController(text: item.url);
    final shouldSave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit playlist item'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: titleController,
              decoration: const InputDecoration(labelText: 'Title'),
              textCapitalization: TextCapitalization.sentences,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: urlController,
              decoration: const InputDecoration(labelText: 'Source URL'),
              keyboardType: TextInputType.url,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (shouldSave != true || !mounted) return;

    final newUrl = urlController.text.trim();
    Job? matchingJob;
    for (final job in _jobs) {
      if (job.url == newUrl) {
        matchingJob = job;
        break;
      }
    }
    final updated = widget.playlist.updateAt(
      index,
      title: titleController.text,
      url: newUrl,
      jobId: matchingJob?.id,
    );
    if (!updated) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a unique, non-empty URL.')),
      );
    }
  }

  Future<void> _clearPlaylist() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear playlist?'),
        content: const Text('This removes every item from your playlist.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed == true) widget.playlist.clear();
  }

  Widget _thumbnail(Job? job, bool playable) {
    return SizedBox(
      width: 96,
      height: 58,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (job?.thumbnailUrl.isNotEmpty == true)
              Image.network(
                job!.thumbnailUrl,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Container(
                  color: Colors.grey.shade300,
                  child: const Icon(Icons.movie_outlined),
                ),
              )
            else
              Container(
                color: Colors.grey.shade300,
                child: const Icon(Icons.movie_outlined),
              ),
            if (playable)
              Container(
                color: Colors.black26,
                child: const Icon(
                  Icons.play_circle_fill,
                  color: Colors.white,
                  size: 30,
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.playlist.items;
    final playableCount = items.where(_isPlayable).length;

    return Scaffold(
      appBar: AppBar(
        title: Text(items.isEmpty ? 'Playlist' : 'Playlist · ${items.length}'),
        actions: [
          IconButton(
            tooltip: 'Refresh availability',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: 'Clear playlist',
            onPressed: items.isEmpty ? null : _clearPlaylist,
            icon: const Icon(Icons.delete_sweep_outlined),
          ),
        ],
      ),
      body: !widget.playlist.loaded || (_loading && _jobs.isEmpty)
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      playableCount == 0
                                          ? 'Nothing ready yet'
                                          : '$playableCount ready to play',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.titleMedium,
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      'Unavailable items are skipped automatically.',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.bodySmall,
                                    ),
                                  ],
                                ),
                              ),
                              FilledButton.icon(
                                onPressed: playableCount == 0
                                    ? null
                                    : () => _playFrom(0),
                                icon: const Icon(Icons.play_arrow),
                                label: const Text('Play all'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          Row(
                            children: [
                              const Icon(Icons.timer_outlined, size: 18),
                              const SizedBox(width: 8),
                              Text(
                                'Session timer',
                                style: Theme.of(context).textTheme.labelLarge,
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                for (final minutes in playlistSessionOptions)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: ChoiceChip(
                                      label: Text('$minutes min'),
                                      selected:
                                          widget.playlist.sessionMinutes ==
                                          minutes,
                                      onSelected: (_) => widget.playlist
                                          .setSessionMinutes(minutes),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      'Could not refresh availability: $_error',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                        fontSize: 12,
                      ),
                    ),
                  ),
                Expanded(
                  child: items.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(32),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.queue_music,
                                  size: 72,
                                  color: Colors.grey.shade400,
                                ),
                                const SizedBox(height: 16),
                                const Text(
                                  'Build your listening queue',
                                  style: TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  'Add completed videos from the Library. Your order and timer are saved automatically.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: Colors.grey.shade600),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ReorderableListView.builder(
                          buildDefaultDragHandles: false,
                          padding: const EdgeInsets.fromLTRB(12, 6, 12, 24),
                          itemCount: items.length,
                          onReorder: widget.playlist.reorder,
                          proxyDecorator: (child, _, animation) => Material(
                            elevation: 8,
                            borderRadius: BorderRadius.circular(12),
                            child: child,
                          ),
                          itemBuilder: (context, index) {
                            final item = items[index];
                            final job = _jobFor(item);
                            final playable = job?.status == 'completed';
                            final status = playable
                                ? 'Ready'
                                : job?.status == 'downloading'
                                ? 'Downloading'
                                : job?.status == 'queued'
                                ? 'Queued'
                                : job?.status == 'failed'
                                ? 'Failed'
                                : 'Not downloaded';
                            return Card(
                              key: ValueKey(item.id),
                              margin: const EdgeInsets.only(bottom: 8),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: playable ? () => _playFrom(index) : null,
                                child: Padding(
                                  padding: const EdgeInsets.all(10),
                                  child: Row(
                                    children: [
                                      _thumbnail(job, playable),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              item.title,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            const SizedBox(height: 5),
                                            Row(
                                              children: [
                                                Icon(
                                                  playable
                                                      ? Icons.check_circle
                                                      : Icons.schedule,
                                                  size: 14,
                                                  color: playable
                                                      ? Colors.green
                                                      : Colors.grey,
                                                ),
                                                const SizedBox(width: 4),
                                                Expanded(
                                                  child: Text(
                                                    status,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      color: playable
                                                          ? Colors.green
                                                          : Colors
                                                                .grey
                                                                .shade600,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                      PopupMenuButton<String>(
                                        tooltip: 'Playlist item actions',
                                        onSelected: (action) {
                                          if (action == 'edit') {
                                            _editItem(index);
                                          } else if (action == 'remove') {
                                            widget.playlist.removeAt(index);
                                          } else if (action == 'source') {
                                            _openSource(context, item.url);
                                          } else if (action == 'copy') {
                                            _copySource(context, item.url);
                                          }
                                        },
                                        itemBuilder: (_) => const [
                                          PopupMenuItem(
                                            value: 'source',
                                            child: Text('Open source'),
                                          ),
                                          PopupMenuItem(
                                            value: 'copy',
                                            child: Text('Copy URL'),
                                          ),
                                          PopupMenuItem(
                                            value: 'edit',
                                            child: ListTile(
                                              leading: Icon(
                                                Icons.edit_outlined,
                                              ),
                                              title: Text('Edit'),
                                              contentPadding: EdgeInsets.zero,
                                            ),
                                          ),
                                          PopupMenuItem(
                                            value: 'remove',
                                            child: ListTile(
                                              leading: Icon(
                                                Icons.delete_outline,
                                              ),
                                              title: Text('Remove'),
                                              contentPadding: EdgeInsets.zero,
                                            ),
                                          ),
                                        ],
                                      ),
                                      ReorderableDragStartListener(
                                        index: index,
                                        child: const Padding(
                                          padding: EdgeInsets.all(8),
                                          child: Icon(Icons.drag_handle),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
    );
  }
}

// ── Job card ──────────────────────────────────────────────────────────────────

class _JobCard extends StatelessWidget {
  final Job job;
  final Future<void> Function()? onDelete;
  final VoidCallback? onPlay;
  final bool selectMode;
  final bool selected;
  final VoidCallback? onLongPress;
  final VoidCallback? onToggleSelect;
  final bool isLocallyDownloaded;
  final double? downloadingProgress;
  final VoidCallback? onDownloadToPhone;
  final bool isInPlaylist;
  final VoidCallback? onAddToPlaylist;
  final bool retrying;
  final VoidCallback? onRetry;
  const _JobCard({
    super.key,
    required this.job,
    required this.onDelete,
    required this.onPlay,
    required this.selectMode,
    required this.selected,
    required this.onLongPress,
    required this.onToggleSelect,
    required this.isLocallyDownloaded,
    required this.downloadingProgress,
    required this.onDownloadToPhone,
    required this.isInPlaylist,
    required this.onAddToPlaylist,
    required this.retrying,
    required this.onRetry,
  });

  Color _statusColor(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return switch (job.status) {
      'completed' => Colors.green,
      'failed' => cs.error,
      'downloading' => cs.primary,
      _ => Colors.orange,
    };
  }

  @override
  Widget build(BuildContext context) {
    final card = Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      color: selected
          ? Theme.of(context).colorScheme.primaryContainer.withAlpha(120)
          : null,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Top row: thumbnail/checkbox + title info
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Checkbox shown in select mode, thumbnail otherwise
                if (selectMode)
                  Padding(
                    padding: const EdgeInsets.only(right: 8, top: 8),
                    child: Checkbox(
                      value: selected,
                      onChanged: onToggleSelect == null
                          ? null
                          : (_) => onToggleSelect!(),
                    ),
                  )
                else
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: job.thumbnailUrl.isNotEmpty
                        ? Image.network(
                            job.thumbnailUrl,
                            width: 90,
                            height: 60,
                            fit: BoxFit.cover,
                            errorBuilder: (context, error, stackTrace) =>
                                _placeholder(),
                          )
                        : _placeholder(),
                  ),
                if (!selectMode) const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text(
                              job.title.isNotEmpty ? job.title : job.url,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          _StatusBadge(
                            status: job.status,
                            color: _statusColor(context),
                          ),
                        ],
                      ),
                      if (job.uploader.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          job.uploader,
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade600,
                          ),
                        ),
                      ],
                      if (job.status == 'downloading' &&
                          job.progress != null) ...[
                        const SizedBox(height: 6),
                        LinearProgressIndicator(
                          value: (job.progress!.percent / 100).clamp(0.0, 1.0),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${job.progress!.percent.toStringAsFixed(1)}%  ${job.progress!.speed}  ETA ${job.progress!.eta}',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade600,
                          ),
                        ),
                      ],
                      if (job.status == 'failed' && job.error.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          job.error,
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).colorScheme.error,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            // Bottom row: full-width action buttons (completed jobs only)
            if (job.status == 'completed' && !selectMode) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: onPlay,
                      icon: Icon(
                        isLocallyDownloaded
                            ? Icons.offline_pin
                            : Icons.play_arrow,
                      ),
                      label: const Text('Play'),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        minimumSize: const Size(0, 36),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (downloadingProgress != null)
                    SizedBox(
                      width: 36,
                      height: 36,
                      child: Padding(
                        padding: const EdgeInsets.all(7),
                        child: CircularProgressIndicator(
                          value: downloadingProgress! > 0
                              ? downloadingProgress
                              : null,
                          strokeWidth: 2.5,
                        ),
                      ),
                    )
                  else if (!isLocallyDownloaded)
                    IconButton.outlined(
                      onPressed: onDownloadToPhone,
                      icon: const Icon(
                        Icons.download_for_offline_outlined,
                        size: 20,
                      ),
                      tooltip: 'Save to phone',
                      style: IconButton.styleFrom(
                        minimumSize: const Size(36, 36),
                        padding: EdgeInsets.zero,
                      ),
                    )
                  else
                    Tooltip(
                      message: 'Saved on phone',
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: Theme.of(context).colorScheme.outline,
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.check_circle_outline,
                          size: 20,
                          color: Colors.green,
                        ),
                      ),
                    ),
                  const SizedBox(width: 8),
                  IconButton.outlined(
                    onPressed: isInPlaylist ? null : onAddToPlaylist,
                    icon: Icon(
                      isInPlaylist
                          ? Icons.playlist_add_check
                          : Icons.playlist_add,
                      size: 20,
                    ),
                    tooltip: isInPlaylist
                        ? 'Already in playlist'
                        : 'Add to playlist',
                    style: IconButton.styleFrom(
                      minimumSize: const Size(36, 36),
                      padding: EdgeInsets.zero,
                    ),
                  ),
                  const SizedBox(width: 8),
                  PopupMenuButton<String>(
                    tooltip: 'Video actions',
                    enabled: job.url.isNotEmpty,
                    onSelected: (action) {
                      if (action == 'source') {
                        _openSource(context, job.url);
                      } else {
                        _copySource(context, job.url);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: 'source',
                        child: Text('Open source'),
                      ),
                      PopupMenuItem(value: 'copy', child: Text('Copy URL')),
                    ],
                  ),
                ],
              ),
            ],
            if ((job.isActive || job.status == 'failed') && !selectMode) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: job.url.isEmpty
                        ? null
                        : () => _openSource(context, job.url),
                    icon: const Icon(Icons.open_in_new, size: 18),
                    label: const Text('Open source'),
                  ),
                  OutlinedButton.icon(
                    onPressed: job.url.isEmpty
                        ? null
                        : () => _copySource(context, job.url),
                    icon: const Icon(Icons.content_copy, size: 18),
                    label: const Text('Copy URL'),
                  ),
                  if (job.status == 'failed')
                    FilledButton.tonalIcon(
                      onPressed: retrying ? null : onRetry,
                      icon: retrying
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh, size: 18),
                      label: Text(retrying ? 'Retrying…' : 'Retry'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );

    // In select mode: tap toggles selection, no swipe-to-dismiss
    if (selectMode) {
      return GestureDetector(
        onTap: onToggleSelect,
        onLongPress: onLongPress,
        child: card,
      );
    }

    // Deleting an active database row does not cancel its yt-dlp subprocess.
    // Keep the card non-destructive until the backend has a real cancel API.
    final delete = onDelete;
    if (delete == null) return card;

    // Normal mode: swipe to delete, long-press to enter select mode
    return Dismissible(
      key: ValueKey(job.id),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        color: Theme.of(context).colorScheme.error,
        child: const Icon(Icons.delete_outline, color: Colors.white, size: 28),
      ),
      confirmDismiss: (_) async {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Delete?'),
            content: Text(
              'Remove "${job.title.isNotEmpty ? job.title : job.url}" and its downloaded file?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Delete'),
              ),
            ],
          ),
        );
        if (confirmed == true && context.mounted) await delete();
        // The list drops the row only after the server confirms deletion.
        return false;
      },
      child: GestureDetector(onLongPress: onLongPress, child: card),
    );
  }

  Widget _placeholder() => Container(
    width: 90,
    height: 60,
    color: Colors.grey.shade200,
    child: const Icon(Icons.movie_outlined, color: Colors.grey),
  );
}

class _StatusBadge extends StatelessWidget {
  final String status;
  final Color color;
  const _StatusBadge({required this.status, required this.color});
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withAlpha(38),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        status,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

Future<void> _presentPlayer(
  BuildContext context,
  VideoPlayerPage player,
  ValueChanged<VideoPlayerPage>? openInShell,
) async {
  if (openInShell != null) {
    openInShell(player);
  } else {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => player));
  }
}

class VideoPlayerPage extends StatefulWidget {
  const VideoPlayerPage._({
    super.key,
    required this.jobs,
    required this.initialIndex,
    required this.playlistMode,
    this.api,
    this.singleLocalFile,
    this.sessionMinutes,
    this.initialPosition,
    this.minimized = false,
    this.onMinimized,
    this.onClose,
  });

  factory VideoPlayerPage.single({
    Key? key,
    required Job job,
    required ApiService api,
    File? localFile,
    Duration? initialPosition,
  }) {
    return VideoPlayerPage._(
      key: key,
      jobs: [job],
      initialIndex: 0,
      playlistMode: false,
      api: api,
      singleLocalFile: localFile,
      initialPosition: initialPosition,
    );
  }

  factory VideoPlayerPage.playlist({
    Key? key,
    required List<Job> jobs,
    required int initialIndex,
    required ApiService api,
    required int sessionMinutes,
  }) {
    return VideoPlayerPage._(
      key: key,
      jobs: List.unmodifiable(jobs),
      initialIndex: initialIndex,
      playlistMode: true,
      api: api,
      sessionMinutes: sessionMinutes,
    );
  }

  final List<Job> jobs;
  final int initialIndex;
  final bool playlistMode;
  final ApiService? api;
  final File? singleLocalFile;
  final int? sessionMinutes;
  final Duration? initialPosition;
  final bool minimized;
  final ValueChanged<bool>? onMinimized;
  final VoidCallback? onClose;

  VideoPlayerPage inShell({
    required bool minimized,
    required ValueChanged<bool> onMinimized,
    required VoidCallback onClose,
  }) => VideoPlayerPage._(
    key: ObjectKey(this),
    jobs: jobs,
    initialIndex: initialIndex,
    playlistMode: playlistMode,
    api: api,
    singleLocalFile: singleLocalFile,
    sessionMinutes: sessionMinutes,
    initialPosition: initialPosition,
    minimized: minimized,
    onMinimized: onMinimized,
    onClose: onClose,
  );

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends State<VideoPlayerPage>
    with WidgetsBindingObserver {
  VideoPlayerController? _controller;
  late int _index;
  bool _ready = false;
  String? _error;
  double _speed = 1.0;
  // User playback intent is deliberately independent of AVPlayer's current
  // rate. iOS can set the rate to zero before Flutter receives an inactive
  // lifecycle event, so sampling controller.value.isPlaying there loses the
  // information needed to continue in the background.
  bool _playbackRequested = false;
  bool _wasBuffering = false;
  bool _changingTrack = false;
  bool _completionHandled = false;
  bool _queueFinished = false;
  bool _sessionEnded = false;
  int _loadGeneration = 0;
  Timer? _sessionTimer;
  Timer? _controlsTimer;
  Timer? _recoveryTimer;
  Timer? _bufferingRecoveryTimer;
  DateTime? _sessionDeadline;
  Duration _sessionRemaining = Duration.zero;
  bool _controlsVisible = true;
  bool _screenAwakeForPlayback = false;
  late final PlaybackProgressStore _progressStore;
  Duration _lastPersistedPosition = Duration.zero;
  Duration? _resumedFrom;
  bool _hasSavedProgress = false;
  bool _recovering = false;
  bool _usingNetworkVideo = false;
  int _recoveryAttempt = 0;
  Duration _recoveryPosition = Duration.zero;
  String? _recoveryReason;
  final _videoKey = GlobalKey();
  MethodChannel? _pipChannel;
  bool _systemPipActive = false;

  // Now Playing / lock-screen controls.
  static const _nowPlayingChannel = MethodChannel('com.mytube/nowPlaying');
  static _VideoPlayerPageState? _nowPlayingOwner;
  double _lastReportedRate = 0;
  Duration _lastReportedPosition = Duration.zero;

  static const List<double> _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
  static final Map<double, String> _speedLabels = {
    0.5: '0.5×',
    0.75: '0.75×',
    1.0: '1×',
    1.25: '1.25×',
    1.5: '1.5×',
    2.0: '2×',
  };

  Job get _job => widget.jobs[_index];
  bool get _hasPrevious => widget.playlistMode && _index > 0;
  bool get _hasNext => widget.playlistMode && _index < widget.jobs.length - 1;
  String get _currentVideoUrl => widget.api!.fileUrl(_job.id);
  String get _progressKey =>
      _job.url.trim().isNotEmpty ? 'url:${_job.url.trim()}' : 'job:${_job.id}';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _progressStore = PlaybackProgressStore();
    _index = widget.initialIndex.clamp(0, widget.jobs.length - 1).toInt();
    if (Platform.isIOS) {
      _nowPlayingOwner = this;
      _nowPlayingChannel.setMethodCallHandler(_handleRemoteCommand);
      unawaited(_nowPlayingChannel.invokeMethod<void>('clear'));
    }
    _startSessionTimer();
    unawaited(_loadCurrentTrack());
  }

  @override
  void didUpdateWidget(covariant VideoPlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.minimized != widget.minimized) {
      _controlsVisible = true;
      _restartControlsHideTimer();
      if (widget.minimized) {
        unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      }
    }
  }

  void _startSessionTimer() {
    final minutes = widget.sessionMinutes;
    if (!widget.playlistMode || minutes == null) return;
    _sessionRemaining = Duration(minutes: minutes);
    _sessionDeadline = DateTime.now().add(_sessionRemaining);
    _sessionTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final deadline = _sessionDeadline;
      if (!mounted || deadline == null) return;
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        _sessionTimer?.cancel();
        _controller?.pause();
        _playbackRequested = false;
        setState(() {
          _sessionRemaining = Duration.zero;
          _sessionEnded = true;
        });
        appTelemetry.track(
          TelemetryEventName.playlistCompleted,
          playbackMode: 'playlist',
          outcomeCode: 'timer',
        );
        _updateNowPlaying(force: true);
      } else {
        setState(() => _sessionRemaining = remaining);
      }
    });
  }

  Future<File?> _localFileForCurrentTrack() async {
    if (!widget.playlistMode) return widget.singleLocalFile;
    final manager = LocalDownloadManager(
      baseUrl: widget.api!.baseUrl,
      token: widget.api!.token,
      fallbackBaseUrl: widget.api!.fallbackBaseUrl,
    );
    return manager.getLocalFile(_job.id);
  }

  Future<void> _loadCurrentTrack({
    Duration? recoveryPosition,
    bool isRecovery = false,
  }) async {
    if (!isRecovery) {
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
      _recoveryAttempt = 0;
      _recoveryPosition = Duration.zero;
      _recoveryReason = null;
      _recovering = false;
      _playbackRequested = !_sessionEnded;
    }
    final generation = ++_loadGeneration;
    final previous = _controller;
    _controller = null;
    _wasBuffering = false;
    _clearPipChannel();
    _controlsTimer?.cancel();
    _bufferingRecoveryTimer?.cancel();
    _bufferingRecoveryTimer = null;
    _setScreenAwake(false);
    setState(() {
      _ready = false;
      _error = null;
      _completionHandled = false;
      _queueFinished = false;
      _controlsVisible = true;
      _recovering = isRecovery;
      if (!isRecovery) {
        _lastPersistedPosition = Duration.zero;
        _resumedFrom = null;
        _hasSavedProgress = false;
      }
    });
    if (previous != null) {
      previous.removeListener(_tick);
      await previous.dispose();
    }
    if (!mounted || generation != _loadGeneration) return;

    VideoPlayerController? candidate;
    try {
      final localFile = await _localFileForCurrentTrack();
      if (!mounted || generation != _loadGeneration) return;
      _usingNetworkVideo = localFile == null;
      final options = VideoPlayerOptions(
        allowBackgroundPlayback: true,
        mixWithOthers: false,
      );
      final viewType = Platform.isIOS
          ? VideoViewType.platformView
          : VideoViewType.textureView;
      if (localFile != null) {
        candidate = VideoPlayerController.file(
          localFile,
          videoPlayerOptions: options,
          viewType: viewType,
        );
        await candidate.initialize();
      } else {
        Object? lastNetworkError;
        for (final url in widget.api!.fileUrls(_job.id)) {
          final networkCandidate = VideoPlayerController.networkUrl(
            Uri.parse(url),
            httpHeaders: widget.api!.mediaHeaders,
            videoPlayerOptions: options,
            viewType: viewType,
          );
          candidate = networkCandidate;
          try {
            await networkCandidate.initialize();
            lastNetworkError = null;
            break;
          } on Object catch (error) {
            lastNetworkError = error;
            await networkCandidate.dispose();
            candidate = null;
          }
        }
        if (candidate == null) {
          throw lastNetworkError ?? StateError('No media endpoint available');
        }
      }
      final controller = candidate;
      if (!mounted || generation != _loadGeneration) {
        await controller.dispose();
        return;
      }
      await _progressStore.load();
      if (!mounted || generation != _loadGeneration) {
        await controller.dispose();
        return;
      }
      final resumedFrom = recoveryPosition != null
          ? boundedRecoveryPosition(recoveryPosition, controller.value.duration)
          : widget.initialPosition != null
          ? boundedRecoveryPosition(
              widget.initialPosition!,
              controller.value.duration,
            )
          : _progressStore.positionFor(_progressKey, controller.value.duration);
      if (resumedFrom != null) await controller.seekTo(resumedFrom);
      if (!mounted || generation != _loadGeneration) {
        await controller.dispose();
        return;
      }
      final recoveryAttempts = _recoveryAttempt;
      _controller = controller;
      _configurePipChannel(controller);
      controller.addListener(_tick);
      await controller.setPlaybackSpeed(_speed);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _ready = true;
        _recovering = false;
        _recoveryAttempt = 0;
        _recoveryReason = null;
        if (!isRecovery) {
          _resumedFrom = resumedFrom;
          _hasSavedProgress = resumedFrom != null;
        }
        _lastPersistedPosition = resumedFrom ?? Duration.zero;
      });
      if (_playbackRequested && !_sessionEnded) {
        await _playController(controller);
      }
      if (!mounted || generation != _loadGeneration) return;
      if (isRecovery) {
        appTelemetry.track(
          TelemetryEventName.playbackRecovered,
          playbackMode: widget.playlistMode ? 'playlist' : 'standalone',
          retryCount: recoveryAttempts,
        );
      } else {
        appTelemetry.track(
          TelemetryEventName.videoStarted,
          playbackMode: widget.playlistMode ? 'playlist' : 'standalone',
        );
      }
      _updateNowPlaying(force: true);
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      if (_controller == candidate) {
        _clearPipChannel();
        candidate?.removeListener(_tick);
        _controller = null;
      }
      if (candidate != null) await candidate.dispose();
      if (!mounted || generation != _loadGeneration) return;
      if (_usingNetworkVideo && !_sessionEnded) {
        _scheduleRecovery(
          error,
          position: recoveryPosition ?? Duration.zero,
          rewind: false,
        );
      } else {
        setState(() {
          _recovering = false;
          _error = error.toString();
        });
      }
    }
  }

  void _scheduleRecovery(
    Object error, {
    required Duration position,
    Duration duration = Duration.zero,
    bool rewind = true,
  }) {
    if (!mounted || _recoveryTimer != null) return;
    if (_recoveryAttempt >= maximumAutomaticRecoveryAttempts) {
      setState(() {
        _recovering = false;
        _ready = false;
        _error = error.toString();
      });
      return;
    }

    _recoveryAttempt++;
    appTelemetry.track(
      TelemetryEventName.playbackFailed,
      playbackMode: widget.playlistMode ? 'playlist' : 'standalone',
      retryCount: _recoveryAttempt,
      outcomeCode: 'network',
    );
    _recoveryPosition = rewind
        ? recoveryPositionFor(position, duration)
        : boundedRecoveryPosition(position, duration);
    _recoveryReason = error.toString();
    _recovering = true;
    _ready = false;
    _bufferingRecoveryTimer?.cancel();
    _bufferingRecoveryTimer = null;
    _setScreenAwake(false);
    final delay = recoveryDelayForAttempt(_recoveryAttempt);
    setState(() {});
    _recoveryTimer = Timer(delay, () {
      _recoveryTimer = null;
      if (!mounted) return;
      unawaited(
        _loadCurrentTrack(
          recoveryPosition: _recoveryPosition,
          isRecovery: true,
        ),
      );
    });
  }

  void _retryRecoveryNow() {
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _recoveryAttempt = 0;
    _error = null;
    _recovering = true;
    unawaited(
      _loadCurrentTrack(recoveryPosition: _recoveryPosition, isRecovery: true),
    );
  }

  Future<void> _changeTrack(int index) async {
    if (_changingTrack || index < 0 || index >= widget.jobs.length) return;
    _persistCurrentProgress(force: true);
    _changingTrack = true;
    setState(() {
      _index = index;
      _ready = false;
      _error = null;
    });
    await _loadCurrentTrack();
    if (mounted) setState(() => _changingTrack = false);
  }

  Future<void> _skipTo(int index, String outcomeCode) async {
    if (!widget.playlistMode) return;
    appTelemetry.track(
      TelemetryEventName.playlistItemSkipped,
      playbackMode: 'playlist',
      outcomeCode: outcomeCode,
    );
    await _changeTrack(index);
  }

  void _handleTrackCompletion() {
    if (_completionHandled) return;
    _completionHandled = true;
    _progressStore.clear(_progressKey);
    _hasSavedProgress = false;
    _resumedFrom = null;
    appTelemetry.track(
      TelemetryEventName.videoCompleted,
      playbackMode: widget.playlistMode ? 'playlist' : 'standalone',
      elapsedSeconds: _controller?.value.position.inSeconds,
    );
    if (widget.playlistMode) {
      appTelemetry.track(
        TelemetryEventName.playlistItemCompleted,
        playbackMode: 'playlist',
      );
    }
    if (_hasNext && !_sessionEnded) {
      unawaited(_changeTrack(_index + 1));
    } else if (mounted) {
      _playbackRequested = false;
      _sessionTimer?.cancel();
      setState(() => _queueFinished = widget.playlistMode);
      if (widget.playlistMode) {
        appTelemetry.track(
          TelemetryEventName.playlistCompleted,
          playbackMode: 'playlist',
          outcomeCode: 'finished',
        );
      }
      _updateNowPlaying(force: true);
    }
  }

  void _setScreenAwake(bool enabled) {
    if (_screenAwakeForPlayback == enabled) return;
    _screenAwakeForPlayback = enabled;
    unawaited(enabled ? WakelockPlus.enable() : WakelockPlus.disable());
  }

  void _restartControlsHideTimer() {
    _controlsTimer?.cancel();
    final controller = _controller;
    if (!mounted ||
        widget.minimized ||
        controller == null ||
        !controller.value.isPlaying) {
      return;
    }
    _controlsTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || !(_controller?.value.isPlaying ?? false)) return;
      setState(() => _controlsVisible = false);
    });
  }

  void _showControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _restartControlsHideTimer();
  }

  void _toggleControls() {
    final isPlaying = _controller?.value.isPlaying ?? false;
    if (_controlsVisible && isPlaying) {
      _controlsTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      _showControls();
    }
  }

  Future<void> _togglePlayback() async {
    final controller = _controller;
    if (controller == null) return;
    if (_playbackRequested) {
      _playbackRequested = false;
      await controller.pause();
    } else if (!_sessionEnded) {
      _playbackRequested = true;
      await _playController(controller);
    }
    if (mounted) _showControls();
  }

  Future<void> _seekBy(Duration offset) async {
    final controller = _controller;
    if (controller == null) return;
    final position = await controller.position ?? controller.value.position;
    if (!mounted || controller != _controller) return;
    await _seekTo(position + offset);
  }

  Future<void> _seekTo(Duration target) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    await controller.seekTo(
      boundedSeekPosition(target, controller.value.duration),
    );
    if (!mounted || controller != _controller) return;
    _showControls();
    _updateNowPlaying(force: true);
  }

  void _syncPlaybackChrome(bool isPlaying) {
    if (_screenAwakeForPlayback == isPlaying) return;
    _setScreenAwake(isPlaying);
    if (isPlaying) {
      _restartControlsHideTimer();
    } else {
      _persistCurrentProgress(force: true);
      _controlsTimer?.cancel();
      _controlsVisible = true;
    }
  }

  void _watchForStalledPlayback(
    VideoPlayerController controller,
    VideoPlayerValue value,
  ) {
    final shouldWatch =
        _usingNetworkVideo &&
        !_recovering &&
        _playbackRequested &&
        value.isBuffering;
    if (!shouldWatch) {
      _bufferingRecoveryTimer?.cancel();
      _bufferingRecoveryTimer = null;
      return;
    }
    _bufferingRecoveryTimer ??= Timer(stalledPlaybackRecoveryDelay, () {
      _bufferingRecoveryTimer = null;
      if (!mounted ||
          _controller != controller ||
          _recovering ||
          !controller.value.isBuffering ||
          !_playbackRequested) {
        return;
      }
      _persistCurrentProgress(force: true);
      _scheduleRecovery(
        'Playback stopped receiving data.',
        position: controller.value.position,
        duration: controller.value.duration,
      );
    });
  }

  void _persistCurrentProgress({bool force = false}) {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final position = controller.value.position;
    if (!force &&
        (position - _lastPersistedPosition).abs() <
            const Duration(seconds: 5)) {
      return;
    }
    _lastPersistedPosition = position;
    final saved = _progressStore.save(
      _progressKey,
      position,
      controller.value.duration,
    );
    _hasSavedProgress = saved;
    if (!saved) _resumedFrom = null;
  }

  Future<void> _startOver() async {
    final controller = _controller;
    if (controller == null) return;
    _progressStore.clear(_progressKey);
    _lastPersistedPosition = Duration.zero;
    setState(() {
      _hasSavedProgress = false;
      _resumedFrom = null;
    });
    appTelemetry.track(
      TelemetryEventName.playbackStartedOver,
      playbackMode: widget.playlistMode ? 'playlist' : 'standalone',
    );
    await controller.seekTo(Duration.zero);
    if (!_sessionEnded && !controller.value.isPlaying) {
      _playbackRequested = true;
      await _playController(controller);
    }
    _showControls();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final controller = _controller;
    if (controller == null || _systemPipActive) return;
    if (state == AppLifecycleState.paused) {
      // Reassert the user's intent while Dart is still running. Native AVPlayer
      // is configured to continue independently after Flutter is suspended.
      if (_playbackRequested) unawaited(_playController(controller));
    } else if (state == AppLifecycleState.resumed) {
      if (_playbackRequested && !controller.value.isPlaying) {
        unawaited(_playController(controller));
      }
    }
  }

  Future<void> _playController(VideoPlayerController controller) async {
    if (Platform.isIOS) {
      try {
        await _nowPlayingChannel.invokeMethod<void>('activateAudioSession');
      } on PlatformException {
        // AVPlayer can still attempt playback. A later lifecycle or
        // interruption callback will retry audio-session activation.
      }
    }
    if (!mounted ||
        _controller != controller ||
        !_playbackRequested ||
        _sessionEnded) {
      return;
    }
    await controller.play();
  }

  void _tick() {
    final controller = _controller;
    if (!mounted || controller == null) return;
    final value = controller.value;
    if (value.hasError) {
      if (!_recovering) {
        _persistCurrentProgress(force: true);
        _scheduleRecovery(
          value.errorDescription ?? 'The video connection was interrupted.',
          position: value.position,
          duration: value.duration,
        );
      }
      return;
    }
    final bufferingEnded = _wasBuffering && !value.isBuffering;
    _wasBuffering = value.isBuffering;
    if (_systemPipActive && !value.isBuffering) {
      // AVKit's play and pause buttons act directly on the shared AVPlayer.
      _playbackRequested = value.isPlaying;
    } else if (bufferingEnded &&
        _playbackRequested &&
        !value.isPlaying &&
        !value.isCompleted &&
        !_sessionEnded) {
      unawaited(_playController(controller));
    }
    _watchForStalledPlayback(controller, value);
    _syncPlaybackChrome(
      value.isPlaying || (value.isBuffering && _playbackRequested),
    );
    if (!_completionHandled &&
        value.isInitialized &&
        value.duration > Duration.zero &&
        value.position >= value.duration &&
        !value.isPlaying) {
      _handleTrackCompletion();
    } else {
      _persistCurrentProgress();
    }
    setState(() {});
    _updateNowPlaying();
  }

  void _updateNowPlaying({bool force = false}) {
    final controller = _controller;
    if (!Platform.isIOS || !_ready || controller == null) return;
    final pos = controller.value.position;
    final rate = controller.value.isPlaying && !controller.value.isBuffering
        ? _speed
        : 0.0;
    // Throttle: only push an update when position moves ≥1 s or play state changes.
    if (!force &&
        (pos - _lastReportedPosition).abs() <
            const Duration(milliseconds: 950) &&
        rate == _lastReportedRate) {
      return;
    }
    _lastReportedPosition = pos;
    _lastReportedRate = rate;
    final title = _job.title.isNotEmpty ? _job.title : 'Video #${_job.id}';
    _nowPlayingChannel.invokeMethod<void>('update', {
      'title': title,
      'position': pos.inMilliseconds / 1000.0,
      'duration': controller.value.duration.inMilliseconds / 1000.0,
      'rate': rate,
    });
  }

  Future<void> _handleRemoteCommand(MethodCall call) async {
    final controller = _controller;
    if (controller == null) return;
    switch (call.method) {
      case 'play':
        if (_sessionEnded) return;
        _playbackRequested = true;
        await _playController(controller);
      case 'pause':
        _playbackRequested = false;
        await controller.pause();
      case 'togglePlayPause':
        await _togglePlayback();
      case 'audioInterruptionEnded':
        if (_playbackRequested && !_sessionEnded) {
          await _playController(controller);
        }
      case 'seekTo':
        final secs = (call.arguments as num).toDouble();
        await _seekTo(Duration(milliseconds: (secs * 1000).round()));
      case 'skipBy':
        final secs = (call.arguments as num).toDouble();
        await _seekBy(Duration(milliseconds: (secs * 1000).round()));
    }
  }

  void _configurePipChannel(VideoPlayerController controller) {
    if (!Platform.isIOS) return;
    // Match the channel registered for this player by our iOS platform view.
    // ignore: invalid_use_of_visible_for_testing_member
    final channel = MethodChannel('com.mytube/pip/${controller.playerId}');
    _pipChannel = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted || channel != _pipChannel) return false;
      switch (call.method) {
        case 'started':
          setState(() => _systemPipActive = true);
          widget.onMinimized?.call(true);
        case 'stopped':
          setState(() => _systemPipActive = false);
        case 'restore':
          widget.onMinimized?.call(false);
          await WidgetsBinding.instance.endOfFrame;
          return mounted;
        case 'failed':
          _showPipUnavailable();
      }
      return null;
    });
  }

  void _clearPipChannel() {
    _pipChannel?.setMethodCallHandler(null);
    _pipChannel = null;
    _systemPipActive = false;
  }

  void _showPipUnavailable() {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('iOS Picture in Picture is unavailable.')),
    );
  }

  Future<void> _toggleSystemPip() async {
    try {
      final accepted = await _pipChannel?.invokeMethod<bool>(
        _systemPipActive ? 'stop' : 'start',
      );
      if (accepted == true || !mounted) return;
    } on PlatformException {
      if (!mounted) return;
    } on MissingPluginException {
      if (!mounted) return;
    }
    _showPipUnavailable();
  }

  @override
  void dispose() {
    _loadGeneration++;
    _persistCurrentProgress(force: true);
    unawaited(_progressStore.flush());
    _sessionTimer?.cancel();
    _controlsTimer?.cancel();
    _recoveryTimer?.cancel();
    _bufferingRecoveryTimer?.cancel();
    _setScreenAwake(false);
    WidgetsBinding.instance.removeObserver(this);
    _controller?.removeListener(_tick);
    _clearPipChannel();
    if (_nowPlayingOwner == this) {
      _nowPlayingOwner = null;
      unawaited(_nowPlayingChannel.invokeMethod<void>('clear'));
      _nowPlayingChannel.setMethodCallHandler(null);
    }
    final controller = _controller;
    if (controller != null) unawaited(controller.dispose());
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  void _cycleSpeed() {
    final newSpeed = _speeds[(_speeds.indexOf(_speed) + 1) % _speeds.length];
    setState(() => _speed = newSpeed);
    _controller?.setPlaybackSpeed(newSpeed);
    _showControls();
  }

  void _showInfo() {
    final title = _job.title.isNotEmpty ? _job.title : 'Video #${_job.id}';
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 16),
                _InfoRow(label: 'Video ID', value: _job.id.toString()),
                _InfoRow(label: 'Status', value: _job.status),
                if (_job.uploader.isNotEmpty)
                  _InfoRow(label: 'Uploader', value: _job.uploader),
                if (_job.createdAt.isNotEmpty)
                  _InfoRow(label: 'Created', value: _job.createdAt),
                if (_job.url.isNotEmpty)
                  _InfoRow(label: 'Source URL', value: _job.url),
                if (_job.url.isNotEmpty)
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        icon: const Icon(Icons.open_in_new),
                        label: const Text('Open source'),
                        onPressed: () => _openSource(context, _job.url),
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.content_copy),
                        label: const Text('Copy URL'),
                        onPressed: () => _copySource(context, _job.url),
                      ),
                    ],
                  ),
                _InfoRow(label: 'File URL', value: _currentVideoUrl),
                if (_job.thumbnailUrl.isNotEmpty)
                  _InfoRow(label: 'Thumbnail', value: _job.thumbnailUrl),
                if (_job.error.isNotEmpty)
                  _InfoRow(label: 'Error', value: _job.error),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildControls(
    Duration pos,
    Duration dur,
    double progress,
    bool isPlaying,
  ) {
    final controller = _controller!;
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xEE000000), Colors.transparent],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 8,
                  ),
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 22,
                  ),
                  activeTrackColor: Colors.red,
                  inactiveTrackColor: Colors.white30,
                  thumbColor: Colors.white,
                  overlayColor: Colors.white24,
                ),
                child: Slider(
                  value: progress,
                  onChangeStart: (_) => _controlsTimer?.cancel(),
                  onChanged: (v) => controller.seekTo(
                    Duration(milliseconds: (v * dur.inMilliseconds).round()),
                  ),
                  onChangeEnd: (_) => _showControls(),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _fmt(pos),
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                    Text(
                      _fmt(dur),
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  TextButton(
                    onPressed: _cycleSpeed,
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      minimumSize: const Size(56, 56),
                    ),
                    child: Text(
                      _speedLabels[_speed] ?? '$_speed×',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    iconSize: 40,
                    color: Colors.white,
                    onPressed: () => _seekBy(const Duration(seconds: -10)),
                    icon: const Icon(Icons.replay_10),
                  ),
                  IconButton(
                    iconSize: 68,
                    color: Colors.white,
                    onPressed: _togglePlayback,
                    icon: Icon(
                      isPlaying ? Icons.pause_circle : Icons.play_circle,
                    ),
                  ),
                  IconButton(
                    iconSize: 40,
                    color: Colors.white,
                    onPressed: () => _seekBy(const Duration(seconds: 10)),
                    icon: const Icon(Icons.forward_10),
                  ),
                  const SizedBox(width: 56),
                ],
              ),
              if (widget.playlistMode) ...[
                const Divider(color: Colors.white24, height: 12),
                Row(
                  children: [
                    IconButton(
                      tooltip: 'Previous video',
                      onPressed: _hasPrevious && !_changingTrack
                          ? () => _skipTo(_index - 1, 'previous')
                          : null,
                      color: Colors.white,
                      disabledColor: Colors.white24,
                      icon: const Icon(Icons.skip_previous),
                    ),
                    Expanded(
                      child: Column(
                        children: [
                          Text(
                            'Playlist · ${_index + 1} of ${widget.jobs.length}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _sessionEnded
                                ? 'Session complete · playback stopped'
                                : _queueFinished
                                ? 'Playlist complete'
                                : '${_fmt(_sessionRemaining)} remaining${_hasNext ? ' · Up next: ${widget.jobs[_index + 1].title}' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: _sessionEnded
                                  ? Colors.amberAccent
                                  : Colors.white60,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Next video',
                      onPressed: _hasNext && !_changingTrack && !_sessionEnded
                          ? () => _skipTo(_index + 1, 'next')
                          : null,
                      color: Colors.white,
                      disabledColor: Colors.white24,
                      icon: const Icon(Icons.skip_next),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCompactLandscapeControls(
    Duration pos,
    Duration dur,
    double progress,
    bool isPlaying,
  ) {
    final controller = _controller!;
    final buttonStyle = IconButton.styleFrom(
      foregroundColor: Colors.white,
      disabledForegroundColor: Colors.white24,
      minimumSize: const Size(44, 44),
      padding: const EdgeInsets.all(6),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );

    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xF0000000), Color(0xA8000000), Colors.transparent],
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.only(left: 8, right: 8, bottom: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                SizedBox(
                  width: 48,
                  child: Text(
                    _fmt(pos),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 16,
                      ),
                      activeTrackColor: Colors.red,
                      inactiveTrackColor: Colors.white30,
                      thumbColor: Colors.white,
                      overlayColor: Colors.white24,
                    ),
                    child: Slider(
                      value: progress,
                      onChangeStart: (_) => _controlsTimer?.cancel(),
                      onChanged: (value) => controller.seekTo(
                        Duration(
                          milliseconds: (value * dur.inMilliseconds).round(),
                        ),
                      ),
                      onChangeEnd: (_) => _showControls(),
                    ),
                  ),
                ),
                SizedBox(
                  width: 48,
                  child: Text(
                    _fmt(dur),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ),
              ],
            ),
            SizedBox(
              height: 46,
              child: Row(
                children: [
                  SizedBox(
                    width: 48,
                    child: TextButton(
                      onPressed: _cycleSpeed,
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(44, 44),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        _speedLabels[_speed] ?? '$_speed×',
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                  if (widget.playlistMode)
                    IconButton(
                      tooltip: 'Previous video',
                      style: buttonStyle,
                      onPressed: _hasPrevious && !_changingTrack
                          ? () => _skipTo(_index - 1, 'previous')
                          : null,
                      icon: const Icon(Icons.skip_previous, size: 25),
                    ),
                  IconButton(
                    tooltip: 'Back 10 seconds',
                    style: buttonStyle,
                    onPressed: () => _seekBy(const Duration(seconds: -10)),
                    icon: const Icon(Icons.replay_10, size: 25),
                  ),
                  IconButton(
                    tooltip: isPlaying ? 'Pause' : 'Play',
                    style: buttonStyle,
                    onPressed: _togglePlayback,
                    icon: Icon(
                      isPlaying ? Icons.pause_circle : Icons.play_circle,
                      size: 42,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Forward 10 seconds',
                    style: buttonStyle,
                    onPressed: () => _seekBy(const Duration(seconds: 10)),
                    icon: const Icon(Icons.forward_10, size: 25),
                  ),
                  if (widget.playlistMode)
                    IconButton(
                      tooltip: 'Next video',
                      style: buttonStyle,
                      onPressed: _hasNext && !_changingTrack && !_sessionEnded
                          ? () => _skipTo(_index + 1, 'next')
                          : null,
                      icon: const Icon(Icons.skip_next, size: 25),
                    ),
                  const Spacer(),
                  if (widget.playlistMode)
                    Flexible(
                      child: Text(
                        _sessionEnded
                            ? 'Session complete'
                            : '${_index + 1}/${widget.jobs.length} · ${_fmt(_sessionRemaining)} left',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          color: _sessionEnded
                              ? Colors.amberAccent
                              : Colors.white70,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  const SizedBox(width: 6),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  IconButton? _minimizeButton() {
    final onMinimized = widget.onMinimized;
    if (onMinimized == null) return null;
    return IconButton(
      tooltip: 'Minimize player',
      icon: const Icon(Icons.keyboard_arrow_down),
      color: Colors.white,
      onPressed: () => onMinimized(true),
    );
  }

  IconButton _systemPipButton() => IconButton(
    tooltip: _systemPipActive
        ? 'Stop iOS Picture in Picture'
        : 'Start iOS Picture in Picture',
    icon: Icon(
      _systemPipActive
          ? Icons.picture_in_picture_alt
          : Icons.picture_in_picture_alt_outlined,
    ),
    color: Colors.white,
    onPressed: _toggleSystemPip,
  );

  Widget _videoSurface(VideoPlayerController controller) {
    return AspectRatio(
      key: _videoKey,
      aspectRatio: controller.value.aspectRatio,
      child: Stack(
        fit: StackFit.expand,
        children: [
          VideoPlayer(controller, key: ObjectKey(controller)),
          if (_playbackRequested && controller.value.isBuffering)
            const IgnorePointer(
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }

  Widget _buildMiniPlayer(String title) {
    final controller = _controller;
    return Align(
      alignment: Alignment.bottomRight,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Material(
          color: Colors.black,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          elevation: 8,
          child: SizedBox(
            width: 192,
            height: 112,
            child: IconTheme(
              data: const IconThemeData(color: Colors.white),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (_ready && controller != null)
                    Center(child: _videoSurface(controller)),
                  Positioned.fill(
                    child: Semantics(
                      button: true,
                      label: 'Expand player: $title',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => widget.onMinimized?.call(false),
                        child: _ready
                            ? const SizedBox.expand()
                            : Center(
                                child: _error == null
                                    ? const CircularProgressIndicator()
                                    : const Icon(Icons.error_outline),
                              ),
                      ),
                    ),
                  ),
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.only(
                          topLeft: Radius.circular(8),
                        ),
                      ),
                      child: Row(
                        children: [
                          if (_ready)
                            IconButton(
                              tooltip: _playbackRequested ? 'Pause' : 'Play',
                              icon: Icon(
                                _playbackRequested
                                    ? Icons.pause
                                    : Icons.play_arrow,
                              ),
                              onPressed: _togglePlayback,
                            ),
                          IconButton(
                            tooltip: 'Expand player',
                            icon: const Icon(Icons.open_in_full),
                            onPressed: () => widget.onMinimized?.call(false),
                          ),
                          IconButton(
                            tooltip: 'Close player',
                            icon: const Icon(Icons.close),
                            onPressed: widget.onClose,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final title = _job.title.isNotEmpty ? _job.title : 'Video #${_job.id}';
    if (widget.minimized) {
      // Keep the native video view mounted while iOS owns playback in PiP.
      return Offstage(
        offstage: _systemPipActive,
        child: _buildMiniPlayer(title),
      );
    }
    if (_recovering) {
      return Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          leading: _minimizeButton(),
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          surfaceTintColor: Colors.black,
          iconTheme: const IconThemeData(color: Colors.white),
          title: Text(title, overflow: TextOverflow.ellipsis),
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 20),
                const Text(
                  'Connection interrupted. Reconnecting…',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white, fontSize: 16),
                ),
                const SizedBox(height: 8),
                Text(
                  'Attempt $_recoveryAttempt of '
                  '$maximumAutomaticRecoveryAttempts · playback will resume '
                  'from ${_fmt(_recoveryPosition)}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white60),
                ),
                const SizedBox(height: 20),
                OutlinedButton.icon(
                  onPressed: _retryRecoveryNow,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retry now'),
                ),
                if (_hasNext) ...[
                  const SizedBox(height: 12),
                  TextButton.icon(
                    onPressed: () => _skipTo(_index + 1, 'next'),
                    icon: const Icon(Icons.skip_next),
                    label: const Text('Skip to next'),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }
    if (_error != null) {
      return Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          leading: _minimizeButton(),
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          surfaceTintColor: Colors.black,
          iconTheme: const IconThemeData(color: Colors.white),
          title: Text(title, overflow: TextOverflow.ellipsis),
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Could not restore the video connection.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 16),
                ),
                const SizedBox(height: 8),
                Text(
                  _recoveryReason ?? _error!,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white60, fontSize: 12),
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: _retryRecoveryNow,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Try again'),
                ),
                if (_hasNext) ...[
                  const SizedBox(height: 12),
                  TextButton.icon(
                    onPressed: () => _skipTo(_index + 1, 'next'),
                    icon: const Icon(Icons.skip_next),
                    label: const Text('Skip to next'),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }
    if (!_ready) {
      return Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          leading: _minimizeButton(),
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          surfaceTintColor: Colors.black,
          iconTheme: const IconThemeData(color: Colors.white),
          title: Text(title, overflow: TextOverflow.ellipsis),
        ),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    final controller = _controller!;
    final pos = controller.value.position;
    final dur = controller.value.duration;
    final progress = dur.inMilliseconds > 0
        ? (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;
    final isPlaying = _playbackRequested;

    return OrientationBuilder(
      builder: (context, orientation) {
        final isLandscape = orientation == Orientation.landscape;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || widget.minimized) return;
          SystemChrome.setEnabledSystemUIMode(
            isLandscape
                ? SystemUiMode.immersiveSticky
                : SystemUiMode.edgeToEdge,
          );
        });

        if (isLandscape) {
          return Scaffold(
            backgroundColor: Colors.black,
            body: Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggleControls,
                  child: Center(child: _videoSurface(controller)),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 220),
                      child: _buildCompactLandscapeControls(
                        pos,
                        dur,
                        progress,
                        isPlaying,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1 : 0,
                      duration: const Duration(milliseconds: 220),
                      child: Container(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Color(0xB8000000), Colors.transparent],
                          ),
                        ),
                        child: SafeArea(
                          bottom: false,
                          child: SizedBox(
                            height: 48,
                            child: Row(
                              children: [
                                _minimizeButton() ??
                                    IconButton(
                                      tooltip: 'Back',
                                      icon: const Icon(
                                        Icons.arrow_back,
                                        color: Colors.white,
                                      ),
                                      onPressed: () => Navigator.pop(context),
                                    ),
                                Expanded(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (_hasSavedProgress)
                                  IconButton(
                                    tooltip: _resumedFrom == null
                                        ? 'Start over'
                                        : 'Start over · resumed at ${_fmt(_resumedFrom!)}',
                                    icon: const Icon(
                                      Icons.restart_alt,
                                      color: Colors.white,
                                    ),
                                    onPressed: _startOver,
                                  ),
                                if (Platform.isIOS) _systemPipButton(),
                                IconButton(
                                  tooltip: 'Video info',
                                  icon: const Icon(
                                    Icons.info_outline,
                                    color: Colors.white,
                                  ),
                                  onPressed: _showInfo,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        // Portrait: standard layout with AppBar.
        return Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            leading: _minimizeButton(),
            backgroundColor: Colors.black,
            title: widget.playlistMode
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'PLAYLIST · ${_index + 1} OF ${widget.jobs.length}',
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.white60,
                          letterSpacing: 0.8,
                        ),
                      ),
                      Text(title, overflow: TextOverflow.ellipsis),
                    ],
                  )
                : Text(title, overflow: TextOverflow.ellipsis),
            foregroundColor: Colors.white,
            surfaceTintColor: Colors.black,
            iconTheme: const IconThemeData(color: Colors.white),
            actionsIconTheme: const IconThemeData(color: Colors.white),
            actions: [
              if (Platform.isIOS) _systemPipButton(),
              if (_hasSavedProgress)
                IconButton(
                  tooltip: _resumedFrom == null
                      ? 'Start over'
                      : 'Start over · resumed at ${_fmt(_resumedFrom!)}',
                  onPressed: _startOver,
                  icon: const Icon(Icons.restart_alt),
                ),
              IconButton(
                tooltip: 'Video info',
                onPressed: _showInfo,
                icon: const Icon(Icons.info_outline),
              ),
            ],
          ),
          body: Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggleControls,
                child: Center(child: _videoSurface(controller)),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: AnimatedOpacity(
                    opacity: _controlsVisible ? 1 : 0,
                    duration: const Duration(milliseconds: 220),
                    child: _buildControls(pos, dur, progress, isPlaying),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;

  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Theme.of(context).textTheme.labelMedium),
          const SizedBox(height: 4),
          SelectableText(value, style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
    );
  }
}

// ── Submit page ───────────────────────────────────────────────────────────────

class SubmitPage extends StatefulWidget {
  final ApiService api;
  const SubmitPage({super.key, required this.api});
  @override
  State<SubmitPage> createState() => _SubmitPageState();
}

class _SubmitPageState extends State<SubmitPage> {
  final _urlCtrl = TextEditingController();
  bool _loading = false;
  String? _result;
  bool _success = false;

  Future<void> _submit() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    setState(() {
      _loading = true;
      _result = null;
    });
    try {
      final id = await widget.api.createJob(url);
      appTelemetry.track(
        TelemetryEventName.downloadSubmitted,
        outcomeCode: 'new',
      );
      if (!mounted) return;
      setState(() {
        _loading = false;
        _success = true;
        _result = '✓ Job #$id added to queue!';
      });
      _urlCtrl.clear();
    } catch (e) {
      appTelemetry.track(
        TelemetryEventName.downloadFailed,
        outcomeCode: 'submit_error',
      );
      if (!mounted) return;
      setState(() {
        _loading = false;
        _success = false;
        _result = '✗ $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Submit URL')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Paste a YouTube URL to add it to the download queue.',
              style: TextStyle(color: Colors.grey),
            ),
            const SizedBox(height: 20),
            TextField(
              controller: _urlCtrl,
              decoration: InputDecoration(
                labelText: 'YouTube URL',
                hintText: 'https://youtube.com/watch?v=...',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.paste),
                  onPressed: () async {
                    final data = await Clipboard.getData(Clipboard.kTextPlain);
                    if (data?.text != null) _urlCtrl.text = data!.text!;
                  },
                ),
              ),
              keyboardType: TextInputType.url,
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _loading ? null : _submit,
              icon: _loading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.download),
              label: Text(_loading ? 'Adding...' : 'Add to Queue'),
            ),
            if (_result != null) ...[
              const SizedBox(height: 20),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: _success ? Colors.green.shade50 : Colors.red.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: _success ? Colors.green : Colors.red,
                  ),
                ),
                child: Text(
                  _result!,
                  style: TextStyle(
                    color: _success
                        ? Colors.green.shade800
                        : Colors.red.shade800,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ── Settings page ─────────────────────────────────────────────────────────────

class SettingsPage extends StatefulWidget {
  final FlutterSecureStorage storage;
  final Future<void> Function() onSaved;
  final String activeApiUrl;
  const SettingsPage({
    super.key,
    required this.storage,
    required this.onSaved,
    required this.activeApiUrl,
  });
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _saved = false;
  bool _analyticsEnabled = true;
  bool _connected = false;
  bool _pairing = false;
  String? _connectionError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final token = await widget.storage.read(key: kKeyBearerToken);
    final analytics = await widget.storage.read(key: telemetryEnabledKey);
    if (!mounted) return;
    setState(() {
      _connected = token != null && token.startsWith('mt_device_');
      _analyticsEnabled = analytics != 'false';
    });
  }

  Future<void> _save() async {
    await appTelemetry.setEnabled(_analyticsEnabled);
    await widget.onSaved();
    setState(() => _saved = true);
    await Future.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _saved = false);
  }

  Future<void> _scanPairingCode() async {
    if (_pairing) return;
    setState(() {
      _pairing = true;
      _connectionError = null;
    });
    try {
      final credentials = await Navigator.of(context).push<PairingCredentials>(
        MaterialPageRoute(builder: (_) => const MobilePairingScannerPage()),
      );
      if (credentials == null) return;
      await widget.storage.write(
        key: kKeyServerUrl,
        value: credentials.apiBase,
      );
      await widget.storage.write(
        key: kKeyBearerToken,
        value: credentials.token,
      );
      final savedToken = await widget.storage.read(key: kKeyBearerToken);
      if (savedToken != credentials.token) {
        throw StateError('Keychain verification failed');
      }
      await widget.onSaved();
      if (mounted) {
        setState(() => _connected = true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Mytube connected securely.')),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _connected = false;
          _connectionError =
              'Pairing succeeded, but the secure device credential could not be saved. Please try again.';
        });
      }
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _disconnect() async {
    await widget.storage.delete(key: kKeyBearerToken);
    await widget.onSaved();
    if (mounted) setState(() => _connected = false);
  }

  @override
  Widget build(BuildContext context) {
    final usingLan = widget.activeApiUrl.startsWith('http://');
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Server connection',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _connected
                        ? 'Connected with a revocable device credential stored in iOS Keychain.'
                        : 'Pair with the signed-in Mytube website. You never need to copy an API token.',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Colors.grey),
                  ),
                  if (_connectionError != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      _connectionError!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: _connected
                          ? Colors.green.withValues(alpha: 0.12)
                          : Theme.of(
                              context,
                            ).colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          _connected
                              ? usingLan
                                    ? Icons.wifi
                                    : Icons.cloud_done
                              : Icons.link_off,
                          color: _connected ? Colors.green : null,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _connected
                                ? usingLan
                                      ? 'Direct home Wi-Fi · public fallback ready'
                                      : 'Cloudflare HTTPS'
                                : 'Not connected',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _pairing ? null : _scanPairingCode,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: Text(
                        _connected ? 'Pair again' : 'Scan pairing code',
                      ),
                    ),
                  ),
                  if (_connected) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: TextButton.icon(
                        onPressed: _disconnect,
                        icon: const Icon(Icons.link_off),
                        label: const Text('Disconnect this device'),
                      ),
                    ),
                  ],
                  const Divider(height: 32),
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    value: _analyticsEnabled,
                    onChanged: (value) =>
                        setState(() => _analyticsEnabled = value),
                    title: const Text('Share private usage analytics'),
                    subtitle: const Text(
                      'Sends playback, playlist, and download outcomes to your Mytube server. Never sends video URLs, titles, tokens, email, or device identifiers. Turning this off deletes queued events.',
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _save,
                      icon: _saved
                          ? const Icon(Icons.check)
                          : const Icon(Icons.save),
                      label: Text(_saved ? 'Saved!' : 'Save Settings'),
                      style: _saved
                          ? FilledButton.styleFrom(
                              backgroundColor: Colors.green,
                            )
                          : null,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'How to Use',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  _step(
                    context,
                    '1',
                    'Library tab shows all downloads with live progress.',
                  ),
                  _step(
                    context,
                    '2',
                    'Submit tab lets you paste any YouTube URL.',
                  ),
                  _step(
                    context,
                    '3',
                    'Share from YouTube app → Mytube to queue instantly.',
                  ),
                  _step(
                    context,
                    '4',
                    'Swipe left on any job in the Library to delete it.',
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _step(BuildContext context, String n, String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CircleAvatar(
          radius: 12,
          backgroundColor: Theme.of(context).colorScheme.primaryContainer,
          child: Text(
            n,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onPrimaryContainer,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(child: Text(text)),
      ],
    ),
  );
}
