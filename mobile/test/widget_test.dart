import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mytube_mobile/main.dart';
import 'package:mytube_mobile/playlist.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class UnavailableDocumentsDirectory extends PathProviderPlatform {
  @override
  Future<String?> getApplicationDocumentsPath() async => null;
}

class FakeApiService extends ApiService {
  FakeApiService({required super.token, this.error, this.jobs = const []})
    : super(baseUrl: 'https://example.test');

  final Object? error;
  final List<Job> jobs;
  final List<String> createdUrls = [];
  final List<int> retriedJobIds = [];
  final List<int> deletedJobIds = [];
  final Set<int> failingDeletes = {};
  int calls = 0;

  @override
  Future<List<Job>> listJobs({String? status, int? beforeId}) async {
    calls++;
    if (error != null) throw error!;
    if (status == 'active') {
      return jobs.where((job) => job.status != 'completed').toList();
    }
    if (status == 'completed') {
      return jobs.where((job) => job.status == 'completed').toList();
    }
    return jobs;
  }

  @override
  Future<List<Job>> listAllJobs({required String status}) async {
    calls++;
    if (error != null) throw error!;
    return status == 'completed'
        ? jobs.where((job) => job.status == 'completed').toList()
        : jobs;
  }

  @override
  Future<int> createJob(String url) async {
    createdUrls.add(url);
    return 574;
  }

  @override
  Future<int> retryJob(int id) async {
    retriedJobIds.add(id);
    return id;
  }

  @override
  Future<void> deleteJob(int id) async {
    deletedJobIds.add(id);
    if (failingDeletes.contains(id)) throw Exception('HTTP 503');
    jobs.removeWhere((job) => job.id == id);
  }
}

Job _job(int id, String uploader, {String status = 'completed'}) => Job(
  id: id,
  url: 'https://youtu.be/video$id',
  status: status,
  title: 'Video $id',
  uploader: uploader,
  thumbnailUrl: '',
  error: '',
  createdAt: '2026-08-26T05:13:03Z',
);

void main() {
  setUp(() {
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = UnavailableDocumentsDirectory();
    addTearDown(() => PathProviderPlatform.instance = previous);
  });

  test('subtitle search result parses frontend-compatible fields', () {
    final result = SubtitleSearchResult.fromJson({
      'job_id': 42,
      'title': 'Transformer walkthrough',
      'uploader': 'Example',
      'start': 75.5,
      'duration': 4.2,
      'text': 'attention is all you need',
    });

    expect(result.jobId, 42);
    expect(result.start, 75.5);
    expect(result.text, 'attention is all you need');
  });

  test('media URLs never contain bearer credentials', () {
    final api = ApiService(
      baseUrl: 'https://example.test',
      token: 'mt_device_secret',
    );

    expect(api.fileUrl(42), 'https://example.test/files/42');
    expect(api.fileUrl(42), isNot(contains('mt_device_secret')));
    expect(api.fileUrls(42), ['https://example.test/files/42']);
    expect(api.mediaHeaders['Authorization'], 'Bearer mt_device_secret');
  });

  test('media URLs prefer LAN and retain the public fallback', () {
    final api = ApiService(
      baseUrl: 'http://mytube.local:8083',
      fallbackBaseUrl: 'https://example.test',
      token: 'mt_device_secret',
    );

    expect(api.fileUrls(42), [
      'http://mytube.local:8083/files/42',
      'https://example.test/files/42',
    ]);
  });

  testWidgets('library retries when loaded credentials replace bootstrap API', (
    tester,
  ) async {
    final bootstrap = FakeApiService(token: '', error: Exception('HTTP 401'));
    final authenticated = FakeApiService(token: 'mt_device_valid');
    final playlist = PlaylistController();

    await tester.pumpWidget(
      MaterialApp(
        home: JobsPage(api: bootstrap, playlist: playlist),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Server access needs setup'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: JobsPage(api: authenticated, playlist: playlist),
      ),
    );
    await tester.pumpAndSettle();

    expect(authenticated.calls, 2);
    expect(find.text('No downloads yet'), findsOneWidget);
    expect(find.text('Server access needs setup'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    playlist.dispose();
  });

  testWidgets('library replaces the Mytube banner with subtitle search', (
    tester,
  ) async {
    final api = FakeApiService(token: 'mt_device_valid');
    final playlist = PlaylistController();

    await tester.pumpWidget(
      MaterialApp(
        home: JobsPage(api: api, playlist: playlist),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Mytube'), findsNothing);
    expect(find.byTooltip('Search library'), findsOneWidget);

    await tester.tap(find.byTooltip('Search library'));
    await tester.pump();
    expect(
      find.widgetWithText(
        TextField,
        'Search titles, uploaders, links, or subtitles…',
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    playlist.dispose();
  });

  testWidgets('Delete all respects the filter and keeps failures for retry', (
    tester,
  ) async {
    final api = FakeApiService(
      token: 'mt_device_valid',
      jobs: [
        _job(1, 'Alice'),
        _job(2, 'Alice'),
        _job(3, 'Bob'),
        _job(4, 'Alice', status: 'failed'),
        _job(5, 'Alice', status: 'queued'),
      ],
    )..failingDeletes.add(2);
    final playlist = PlaylistController();
    await tester.pumpWidget(
      MaterialApp(
        home: JobsPage(api: api, playlist: playlist),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('All uploaders'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alice').last);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Delete all'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(api.deletedJobIds, isEmpty);

    await tester.tap(find.text('Delete all'));
    await tester.pumpAndSettle();
    expect(find.text('Delete 2 videos and their files?'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(api.deletedJobIds, unorderedEquals([1, 2]));
    expect(find.text('Video 1'), findsNothing);
    expect(find.text('Video 2'), findsOneWidget);
    expect(find.text('1 selected'), findsOneWidget);
    expect(find.text('Could not delete 1 video. Try again.'), findsOneWidget);

    api.failingDeletes.clear();
    await tester.tap(find.byTooltip('Delete selected'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(api.deletedJobIds.last, 2);
    expect(api.jobs.map((job) => job.id), [3, 4, 5]);
    expect(find.text('No videos from this uploader.'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    playlist.dispose();
  });

  testWidgets('completed videos offer their original source and copy actions', (
    tester,
  ) async {
    final api = FakeApiService(
      token: 'mt_device_valid',
      jobs: [_job(1, 'Alice')],
    );
    final playlist = PlaylistController();
    await tester.pumpWidget(
      MaterialApp(
        home: JobsPage(api: api, playlist: playlist),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Video actions'));
    await tester.pumpAndSettle();
    expect(find.text('Open source'), findsOneWidget);
    await tester.tap(find.text('Copy URL'));
    await tester.pumpAndSettle();
    expect(find.text('Source URL copied'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    playlist.dispose();
  });

  testWidgets('failed jobs keep source actions available', (tester) async {
    final api = FakeApiService(
      token: 'mt_device_valid',
      jobs: [
        Job(
          id: 573,
          url: 'https://youtube.com/watch?v=VMp5gOjN-w8',
          status: 'failed',
          title: 'Failed video',
          uploader: '',
          thumbnailUrl: '',
          error: 'HTTP Error 403: Forbidden',
          createdAt: '2026-08-26T05:13:03Z',
        ),
      ],
    );
    final playlist = PlaylistController();

    await tester.pumpWidget(
      MaterialApp(
        home: JobsPage(api: api, playlist: playlist),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Open source'), findsOneWidget);
    expect(find.text('Copy URL'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('HTTP Error 403: Forbidden'), findsOneWidget);

    await tester.tap(find.text('Copy URL'));
    await tester.pump();
    expect(find.text('Source URL copied'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(api.createdUrls, isEmpty);
    expect(api.retriedJobIds, [573]);
    expect(find.text('Job #573 queued again'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    playlist.dispose();
  });

  testWidgets('active jobs keep source actions without offering retry', (
    tester,
  ) async {
    final api = FakeApiService(
      token: 'mt_device_valid',
      jobs: [
        Job(
          id: 575,
          url: 'https://youtube.com/watch?v=active',
          status: 'downloading',
          title: 'Downloading video',
          uploader: '',
          thumbnailUrl: '',
          error: '',
          progress: JobProgress(percent: 42, speed: '1 MiB/s', eta: '00:30'),
          createdAt: '2026-08-28T00:00:00Z',
        ),
      ],
    );
    final playlist = PlaylistController();

    await tester.pumpWidget(
      MaterialApp(
        home: JobsPage(api: api, playlist: playlist),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Open source'), findsOneWidget);
    expect(find.text('Copy URL'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.textContaining('42.0%'), findsOneWidget);
    expect(find.byType(Dismissible), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    playlist.dispose();
  });
}
