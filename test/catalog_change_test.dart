import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/services/catalog_service.dart';

/// Serves one game per path, so a console's saved catalog is non-empty.
Future<HttpServer> _feed() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((r) async {
    r.response.write('<g id="${r.uri.path.substring(1).toUpperCase()}">Game ${r.uri.path.substring(1)}</g>');
    await r.response.close();
  });
  return server;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late HttpServer server;

  String catalog(Map<String, String> consolesByPath) => jsonEncode([
        for (final e in consolesByPath.entries)
          {
            'name': e.key,
            'url': 'http://127.0.0.1:${server.port}/${e.value}',
            'original_format': ['.nsz'],
            'ignore_extension_filtering': true,
            'regex': r'<g id="(?P<id>\w+)">(?P<text>[^<]+)</g>',
            'download_url': 'https://h.example.com/<id>',
          },
      ]);

  File cacheOf(String id) => File('${tmp.path}/catalog_v4_$id.json');

  setUp(() async {
    HttpOverrides.global = null;
    tmp = Directory.systemTemp.createTempSync('catalog_change');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    server = await _feed();
  });
  tearDown(() async {
    await server.close(force: true);
    tmp.deleteSync(recursive: true);
  });

  test('a console whose definition changed loses its saved games', () async {
    final service = CatalogService();
    await service.setCatalogFromJson(catalog({'Alpha': 'a', 'Beta': 'b'}));
    expect(await service.loadCatalog('alpha'), isNotEmpty);
    expect(await service.loadCatalog('beta'), isNotEmpty);
    expect(cacheOf('alpha').existsSync(), isTrue);
    expect(cacheOf('beta').existsSync(), isTrue);

    // Alpha now reads a different URL; Beta is untouched.
    final change = await service.setCatalogFromJson(catalog({'Alpha': 'a2', 'Beta': 'b'}));

    expect(change.updated, ['alpha']);
    expect(change.added, isEmpty);
    expect(change.removed, isEmpty);
    expect(change.cachesCleared, 1);
    expect(cacheOf('alpha').existsSync(), isFalse, reason: 'read with the old URL');
    expect(cacheOf('beta').existsSync(), isTrue, reason: 'nothing about Beta changed');
  });

  test('the same catalog twice changes nothing and keeps the saved games', () async {
    final service = CatalogService();
    final same = catalog({'Alpha': 'a'});
    await service.setCatalogFromJson(same);
    await service.loadCatalog('alpha');

    final change = await service.setCatalogFromJson(same);

    expect(change.isEmpty, isTrue);
    expect(change.summary, 'Catalog loaded — nothing changed.');
    expect(cacheOf('alpha').existsSync(), isTrue);
  });

  test('a console that is gone takes its saved games with it', () async {
    final service = CatalogService();
    await service.setCatalogFromJson(catalog({'Alpha': 'a', 'Beta': 'b'}));
    await service.loadCatalog('beta');
    expect(cacheOf('beta').existsSync(), isTrue);

    final change = await service.setCatalogFromJson(catalog({'Alpha': 'a', 'Gamma': 'c'}));

    expect(change.added, ['gamma']);
    expect(change.removed, ['beta']);
    expect(change.updated, isEmpty);
    expect(cacheOf('beta').existsSync(), isFalse);
  });

  test('the summary says what happened, and that the games will reload', () async {
    const change = CatalogChange(added: ['a'], updated: ['b', 'c'], removed: ['d']);
    expect(change.summary, contains('1 new'));
    expect(change.summary, contains('2 updated'));
    expect(change.summary, contains('1 removed'));
    expect(change.summary, contains('reload'));
    expect(change.cachesCleared, 3);
  });

  test('resetting the catalog clears every saved catalog', () async {
    final service = CatalogService();
    await service.setCatalogFromJson(catalog({'Alpha': 'a', 'Beta': 'b'}));
    await service.loadCatalog('alpha');
    await service.loadCatalog('beta');

    await service.resetCatalog();

    expect(cacheOf('alpha').existsSync(), isFalse);
    expect(cacheOf('beta').existsSync(), isFalse);
    expect(await service.hasUserCatalog(), isFalse);
  });
}
