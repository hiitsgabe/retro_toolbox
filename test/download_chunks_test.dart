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

  test('only connection-capped hosts are split', () {
    expect(DownloadService.capsEachConnection('https://dn721901.ca.archive.org/0/items/x/y.pkg'), isTrue);
    expect(DownloadService.capsEachConnection('https://archive.org/download/x/y.pkg'), isTrue);
    expect(DownloadService.capsEachConnection('https://ts.buzzheavier.com/d/abc?v=1'), isFalse);
    expect(DownloadService.capsEachConnection('https://notarchive.org/x'), isFalse);
  });
}
