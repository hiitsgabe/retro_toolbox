import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/services/tinfoil_server_service.dart';

void main() {
  test('pickFastNode skips a slow IA node and caches the fast one', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var apiHits = 0;
    server.listen((req) async {
      if (req.uri.path == '/api') {
        apiHits++;
        req.response.statusCode = HttpStatus.found;
        req.response.headers.set(HttpHeaders.locationHeader, apiHits == 1 ? '/slow' : '/fast');
        await req.response.close();
        return;
      }
      final res = req.response;
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-65535/65536');
      if (req.uri.path == '/slow') {
        for (var i = 0; i < 16; i++) {
          res.add(List.filled(4096, 1));
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      } else {
        res.add(List.filled(65536, 1));
      }
      await res.close();
    });
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await server.close(force: true);
    });

    final api = Uri.parse('http://127.0.0.1:${server.port}/api');
    final picked = await TinfoilServerService.pickFastNode(
      api,
      const {},
      client,
      probeBytes: 65536,
      budget: const Duration(milliseconds: 100),
      attempts: 3,
    );
    expect(picked.path, '/fast');
    expect(apiHits, 2, reason: 'first node was slow, second was fast');

    final again = await TinfoilServerService.pickFastNode(
      api,
      const {},
      client,
      probeBytes: 65536,
      budget: const Duration(milliseconds: 100),
      attempts: 3,
    );
    expect(again.path, '/fast');
    expect(apiHits, 2, reason: 'cached node is reused without probing');
  });
}
