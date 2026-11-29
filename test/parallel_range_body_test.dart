import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/services/tinfoil_server_service.dart';

void main() {
  test('parallel ranged blocks arrive complete and in order, retrying a failed block', () async {
    final data = Uint8List.fromList(List.generate(1000003, (i) => (i * 31 + 7) & 0xff));
    var failedOnce = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '')!;
      final from = int.parse(m.group(1)!), to = int.parse(m.group(2)!);
      if (from == 300000 && !failedOnce) {
        failedOnce = true;
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.partialContent;
      req.response.add(data.sublist(from, to + 1));
      await req.response.close();
    });
    final client = HttpClient();
    try {
      final out = BytesBuilder();
      await for (final b in TinfoilServerService.parallelRangeBody(
          client, Uri.parse('http://127.0.0.1:${server.port}/f'), const {}, 100000, 999999,
          connections: 4, blockSize: 100000)) {
        out.add(b);
      }
      expect(failedOnce, isTrue);
      expect(out.takeBytes(), data.sublist(100000, 1000000));
    } finally {
      client.close(force: true);
      await server.close(force: true);
    }
  });
}
