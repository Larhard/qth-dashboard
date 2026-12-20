// S12b: POI packs through the offline-map download pipeline (verified,
// resumable) and into the installer (ReferenceService.installPack on the
// phone) — no network, in-memory HTTP.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_storage/get_storage.dart';
import 'package:qth_dashboard/models/map_catalog.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/poi_pack.dart';
import 'package:qth_dashboard/services/download_http.dart';
import 'package:qth_dashboard/services/map_download_service.dart';

class _Http implements DownloadHttp {
  final files = <String, Uint8List>{};
  final requests = <(String, int)>[];
  int? failAfterOnce;

  @override
  Future<DownloadResponse> get(Uri url, {int rangeStart = 0}) async {
    final u = url.toString();
    requests.add((u, rangeStart));
    final data = files[u];
    if (data == null) return DownloadResponse(statusCode: 404, body: const Stream.empty());
    final from = rangeStart > 0 ? rangeStart : 0;
    final slice = data.sublist(from);
    final cut = failAfterOnce;
    failAfterOnce = null;
    Stream<List<int>> body() async* {
      for (var i = 0; i < slice.length; i += 5) {
        if (cut != null && i >= cut) throw const SocketException('reset');
        yield slice.sublist(i, i + 5 > slice.length ? slice.length : i + 5);
      }
    }

    return DownloadResponse(
      statusCode: from > 0 ? 206 : 200,
      contentLength: slice.length,
      contentRange: from > 0 ? 'bytes $from-${data.length - 1}/${data.length}' : null,
      body: body(),
    );
  }

  @override
  void close() {}
}

String _sha(List<int> b) => crypto.sha256.convert(b).toString();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('qth_poi_pack_dl');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    await GetStorage.init();
  });

  late _Http http;
  late Directory work;
  late List<(PoiCategory, String, String, String)> installs;
  Object? installError;

  MapDownloadService svc() => MapDownloadService(
        httpFactory: () => http,
        workDir: () async => work,
        freeBytes: (_) async => null,
        poiInstaller: (c, id, path, {sha256 = ''}) async {
          if (installError != null) throw installError!;
          installs.add((c, id, File(path).readAsStringSync(), sha256));
          return InstalledPoiPack(
              id: id, categoryId: c.id, date: DateTime.utc(2026, 12, 19), count: 1, bytes: 9, sha256: sha256);
        },
        installer: (path, {required displayName, fallbackAttribution}) => throw StateError('maps not expected'),
      );

  MapCatalogPoiPack pack(List<int> data, {String category = 'playground', String url = 'v/p.tsv.gz'}) =>
      MapCatalogPoiPack(
        id: 'playground-singapore',
        category: category,
        name: 'Playgrounds — Singapore',
        bounds: const MapBounds(99, 1, 118, 7),
        format: 'tsv.gz',
        count: 1,
        version: 2026121921,
        attribution: '© OpenStreetMap contributors',
        updated: '2026-12-19',
        bytes: data.length,
        sha256: _sha(data),
        parts: [MapCatalogPart(url: url, bytes: data.length, sha256: _sha(data))],
      );

  setUp(() async {
    http = _Http();
    work = Directory('${tmp.path}/w${DateTime.now().microsecondsSinceEpoch}')..createSync(recursive: true);
    installs = [];
    installError = null;
    await GetStorage().erase();
  });

  test('downloads (relative URL), verifies and installs under the catalogue id with its sha', () async {
    final s = svc();
    await s.setCustomCatalogUrl('https://maps.example.org/maps/catalog.json');
    final data = utf8.encode('#qthrefs\t1\tplayground\t2026-12-19\t1\nn1\t\t1.3\t103.8\n');
    http.files['https://maps.example.org/maps/v/p.tsv.gz'] = Uint8List.fromList(data);
    final r = await s.startPoiPack(pack(data));
    expect(r?.id, 'playground-singapore');
    expect(installs.single.$1, PoiCategory.playground);
    expect(installs.single.$2, 'playground-singapore');
    expect(installs.single.$3, utf8.decode(data));
    expect(installs.single.$4, _sha(data));
    expect(s.status.value.phase, DownloadPhase.done);
    expect(s.status.value.job?.kind, JobKind.poi);
    expect(GetStorage().read(MapDownloadService.jobKey), isNull);
    expect(work.listSync(), isEmpty, reason: 'work files removed after install');
  });

  test('a damaged file never reaches the installer (the installed version stays in use)', () async {
    final s = svc();
    final data = utf8.encode('GOOD-PACK-DATA');
    http.files['https://x/p'] = Uint8List.fromList(utf8.encode('EVIL-PACK-DATA'));
    await expectLater(s.startPoiPack(pack(data, url: 'https://x/p')), throwsA(isA<MapDownloadException>()));
    expect(installs, isEmpty);
    expect(s.status.value.phase, DownloadPhase.failed);
    expect(s.status.value.resumable, isTrue, reason: 'checksum mismatch → Resume downloads it again');
  });

  test('interrupted → resumes with Range; resume returns the installed pack; job keeps its category', () async {
    final s = svc();
    final data = utf8.encode('0123456789ABCDEFGHIJ0123456789');
    http.files['https://x/p'] = Uint8List.fromList(data);
    http.failAfterOnce = 10;
    await expectLater(s.startPoiPack(pack(data, url: 'https://x/p')), throwsA(isA<MapDownloadException>()));
    final saved = GetStorage().read<Map>(MapDownloadService.jobKey)!;
    expect(saved['kind'], 'poi');
    expect(saved['category'], 'playground');
    expect(saved['regionId'], 'playground-singapore');

    // After an app restart.
    final again = svc();
    again.restore();
    expect(again.status.value.resumable, isTrue);
    final r = await again.resume();
    expect(r, isA<InstalledPoiPack>());
    expect(http.requests.last.$2, greaterThan(0), reason: 'HTTP Range resume');
    expect(installs.single.$3, utf8.decode(data));
  });

  test('a file that is not a pack of the category fails for good (nothing to resume)', () async {
    final s = svc();
    installError = const FormatException('pack is for "sota", expected "playground"');
    final data = utf8.encode('#qthrefs\t1\tsota\t2026-12-19\t1\n');
    http.files['https://x/p'] = Uint8List.fromList(data);
    await expectLater(s.startPoiPack(pack(data, url: 'https://x/p')),
        throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('Not a usable POI pack'))));
    expect(s.status.value.resumable, isFalse);
    expect(GetStorage().read(MapDownloadService.jobKey), isNull);
  });

  test('a category this app version cannot use is refused after download', () async {
    final s = svc();
    final data = utf8.encode('x');
    http.files['https://x/p'] = Uint8List.fromList(data);
    await expectLater(s.startPoiPack(pack(data, category: 'benches', url: 'https://x/p')),
        throwsA(isA<MapDownloadException>().having((e) => e.message, 'm', contains('update the app'))));
    expect(installs, isEmpty);
  });

  test('DownloadJob JSON round-trips the POI fields', () {
    final j = DownloadJob(
        kind: JobKind.poi,
        key: 'poi_x',
        name: 'n',
        parts: const [],
        sha256: '',
        bytes: 1,
        attribution: '',
        regionId: 'playground-x',
        category: 'playground');
    final back = DownloadJob.fromJson(jsonDecode(jsonEncode(j.toJson())) as Map<String, dynamic>);
    expect(back.kind, JobKind.poi);
    expect(back.category, 'playground');
    expect(back.regionId, 'playground-x');
  });
}
