import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/services/download_service.dart';

void main() {
  const gb = 1 << 30;

  test('small, unsized or unranged files keep one connection', () {
    expect(DownloadService.chunksFor(null, 1), 1);
    expect(DownloadService.chunksFor(100 << 20, 1), 1);
  });

  test('big files split, capped at 8', () {
    expect(DownloadService.chunksFor(20 * gb, 1), 8);
    expect(DownloadService.chunksFor(20 * gb, 2), 8);
    expect(DownloadService.chunksFor(20 * gb, 3), 5);
    expect(DownloadService.chunksFor(20 * gb, 5), 3);
  });

  test('parents plus their chunks never exceed 20 tasks', () {
    for (var parallel = 1; parallel <= 20; parallel++) {
      final chunks = DownloadService.chunksFor(20 * gb, parallel);
      expect(chunks, greaterThanOrEqualTo(1));
      if (chunks > 1) expect(parallel * (1 + chunks), lessThanOrEqualTo(20), reason: 'parallel=$parallel');
    }
  });

  group('chunksPayOff, with rates measured on the Odin', () {
    const size = 23 * 1000 * 1000 * 1000;
    const mb = 1e6;

    test('archive.org: 1.4 MB/s per connection, chunks win even with a slow stitch', () {
      expect(DownloadService.chunksPayOff(fileSize: size, single: 1.4 * mb, parallel: 4.1 * mb, chunks: 3, stitchRate: 4.8 * mb, renamesFirstChunk: true), isTrue);
      expect(DownloadService.chunksPayOff(fileSize: size, single: 1.4 * mb, parallel: 4.1 * mb, chunks: 3, stitchRate: 10 * mb, renamesFirstChunk: true), isTrue);
    });

    test('buzzheavier: one connection is already fast, the stitch makes chunks lose', () {
      expect(DownloadService.chunksPayOff(fileSize: size, single: 13 * mb, parallel: 13.2 * mb, chunks: 3, stitchRate: 10 * mb, renamesFirstChunk: true), isFalse);
    });

    test('renaming the first chunk only shortens the stitch', () {
      bool pays(bool rename) => DownloadService.chunksPayOff(fileSize: size, single: 8 * mb, parallel: 20 * mb, chunks: 3, stitchRate: 15 * mb, renamesFirstChunk: rename);
      expect(pays(true), isTrue);
      expect(pays(false), isFalse);
    });
  });
}
