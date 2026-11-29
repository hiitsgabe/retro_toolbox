import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/services/shortlink_detector.dart';

void main() {
  group('detectShortlink', () {
    // Paths here are placeholders on purpose: a real one is a live download
    // link for a real file, and those never belong in the repository.
    test('recognizes the ShrinkMe family, whatever the TLD', () {
      expect(detectShortlink('https://shrinkme.click/abc')?.kind, ShortlinkKind.shrinkme);
      expect(detectShortlink('https://shrinkme.io/abc')?.kind, ShortlinkKind.shrinkme);
      expect(detectShortlink('https://www.shrinkearn.com/abc')?.kind, ShortlinkKind.shrinkme);
    });

    test('recognizes safelink and AdLinkFly pages', () {
      expect(detectShortlink('https://themezon.net/abc')?.kind, ShortlinkKind.wpsafelink);
      expect(detectShortlink('https://wpsafelink.net/go/1')?.kind, ShortlinkKind.wpsafelink);
      expect(detectShortlink('https://mrproblogger.com/abc')?.kind, ShortlinkKind.adlinkfly);
      expect(detectShortlink('https://gplinks.com/abc')?.kind, ShortlinkKind.adlinkfly);
    });

    test('normalizes case, subdomains and a trailing dot', () {
      final detected = detectShortlink('https://API.GPLINKS.com/?url=x');
      expect(detected?.kind, ShortlinkKind.adlinkfly);
      expect(detected?.host, 'api.gplinks.com');
      expect(detectShortlink('https://shrinkme.io./abc')?.kind, ShortlinkKind.shrinkme);
    });

    test('never matches a lookalike host', () {
      expect(detectShortlink('https://shrinkme.io.evil.com/x'), isNull);
      expect(detectShortlink('https://notshrinkme.io/x'), isNull);
      expect(detectShortlink('https://themezon.net.evil.com/x'), isNull);
    });

    test('leaves direct download links alone', () {
      expect(detectShortlink('https://archive.org/download/item/file.zip'), isNull);
      expect(detectShortlink('https://buzzheavier.com/x'), isNull);
      expect(detectShortlink('https://example.com/file.zip'), isNull);
    });

    test('rejects empty, invalid and non-http urls', () {
      expect(detectShortlink(''), isNull);
      expect(detectShortlink('   '), isNull);
      expect(detectShortlink('not a url'), isNull);
      expect(detectShortlink('ftp://shrinkme.io/x'), isNull);
      expect(detectShortlink('javascript:alert(1)'), isNull);
    });
  });

  group('isShortlinkHost', () {
    test('checks bare hosts, including subdomains', () {
      expect(isShortlinkHost('shrinkme.io'), isTrue);
      expect(isShortlinkHost('www.shrinkearn.com'), isTrue);
      expect(isShortlinkHost('example.com'), isFalse);
      expect(isShortlinkHost(''), isFalse);
    });
  });

  group('isAdHost', () {
    test('flags ad origins and their subdomains', () {
      expect(isAdHost('doubleclick.net'), isTrue);
      expect(isAdHost('ads.doubleclick.net'), isTrue);
      expect(isAdHost('example.com'), isFalse);
      expect(isAdHost('notdoubleclick.net'), isFalse);
    });
  });

  group('looksLikeAdHost', () {
    test('flags known networks and campaign subdomains', () {
      expect(looksLikeAdHost('ads.adsterra.com'), isTrue);
      expect(looksLikeAdHost('googlesyndication.com'), isTrue);
      expect(looksLikeAdHost('eu.adsrv.example'), isTrue);
      expect(looksLikeAdHost('popcash.net'), isTrue);
      expect(looksLikeAdHost('hai8g.com'), isTrue);
      expect(looksLikeAdHost('tg.emperydefogs.com'), isTrue);
    });

    test('leaves file hosts and normal domains alone', () {
      expect(looksLikeAdHost('downloads.example.com'), isFalse);
      expect(looksLikeAdHost('cdn.example.com'), isFalse);
      expect(looksLikeAdHost('archive.org'), isFalse);
      expect(looksLikeAdHost(''), isFalse);
    });
  });

  group('looksLikeAdUrl', () {
    test('flags popunder URL shapes on rotating domains', () {
      expect(looksLikeAdUrl(Uri.parse('https://ay267.com/afu.php?zoneid=7737531')), isTrue);
      expect(looksLikeAdUrl(Uri.parse('https://sowve.com/4/10afaec35404ffd5edbad0131bb38ee6?ibid=x')), isTrue);
      expect(looksLikeAdUrl(Uri.parse('https://omg10.com/4/10628127/?var=1')), isTrue);
    });

    test('leaves file and article URLs alone', () {
      expect(looksLikeAdUrl(Uri.parse('https://archive.org/download/x/4/123.zip')), isFalse);
      expect(looksLikeAdUrl(Uri.parse('https://themepluginblog.com/astra-vs-kadence/')), isFalse);
      expect(looksLikeAdUrl(Uri.parse('https://example.com/4/about')), isFalse);
    });
  });
}
