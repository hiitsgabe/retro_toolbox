import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/models/console_model.dart';
import 'package:retro_toolbox/utils/network.dart';

/// Answers each path the way the hosts behind a catalog link do: a file, a
/// landing page, a page that only redirects to the file, a refusal.
Future<HttpServer> _host() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((r) async {
    switch (r.uri.path) {
      case '/file.apk':
        r.response.headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.android.package-archive');
        r.response.headers.set('content-disposition', 'attachment; filename="game.apk"');
        r.response.write('x');
      case '/octet':
        r.response.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
        r.response.write('x');
      case '/gate':
        r.response.headers.set(HttpHeaders.contentTypeHeader, 'text/html; charset=utf-8');
        r.response.write('<html><body>solve this first</body></html>');
      case '/redirect':
        await r.response.redirect(Uri.parse('/file.apk'));
        return;
      case '/gone':
        r.response.statusCode = 404;
      default:
        r.response.statusCode = 500;
    }
    await r.response.close();
  });
  return server;
}

void main() {
  late HttpServer server;
  String url(String path) => 'http://127.0.0.1:${server.port}$path';

  setUp(() async {
    HttpOverrides.global = null;
    server = await _host();
  });
  tearDown(() => server.close(force: true));

  test('a file answers as a file', () async {
    expect(await servesAFile(url('/file.apk')), isTrue);
    expect(await servesAFile(url('/octet')), isTrue);
  });

  test('a landing page answers as a page, so the browser gets a turn', () async {
    expect(await servesAFile(url('/gate')), isFalse);
  });

  test('a redirect is followed to what it lands on', () async {
    expect(await servesAFile(url('/redirect')), isTrue);
  });

  test('an error or an unreachable host counts as a page, never as a file', () async {
    expect(await servesAFile(url('/gone')), isFalse);
    expect(await servesAFile('http://127.0.0.1:1/nothing'), isFalse);
  });

  test('resolve_in_browser rides along with the console config, off by default', () {
    expect(Console.fromJson({'id': 'a', 'name': 'A', 'url': 'http://h/'}).resolveInBrowser, isFalse);
    final on = Console.fromJson({'id': 'b', 'name': 'B', 'url': 'http://h/', 'resolve_in_browser': true});
    expect(on.resolveInBrowser, isTrue);
    expect(Console.fromJson(on.toJson()).resolveInBrowser, isTrue);
  });
}
