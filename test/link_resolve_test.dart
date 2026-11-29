import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/widgets/download/link_resolve_screen.dart';

void main() {
  // The blocker action types resolve per platform; without a binding they throw.
  LinkNav nav({String from = 'gate.example', required String to, bool main = true, bool tap = false}) =>
      decideNav(currentHost: from, targetHost: to, isMainFrame: main, hasGesture: tap);

  group('what the gate page is allowed to do', () {
    test('it may move around its own host', () {
      expect(nav(to: 'gate.example'), LinkNav.allow);
      expect(nav(to: 'gate.example', tap: true), LinkNav.allow);
    });

    test('a redirect it fires by itself never leaves the host', () {
      expect(nav(to: 'ads.example'), LinkNav.block);
    });

    test('a tap that leaves the host is put to the user', () {
      expect(nav(to: 'files.example', tap: true), LinkNav.ask);
    });

    test('subframes are left alone: the ad payloads are cut by the blockers, not here', () {
      expect(nav(to: 'challenges.cloudflare.com', main: false), LinkNav.allow);
      expect(nav(to: 'ads.example', main: false), LinkNav.allow);
    });

    test('a scheme with no host (about:blank, data:) is not a jump', () {
      expect(nav(to: ''), LinkNav.allow);
    });

    test('once the user agreed to a host, that host is the new home', () {
      expect(nav(from: 'files.example', to: 'files.example'), LinkNav.allow);
      expect(nav(from: 'files.example', to: 'gate.example'), LinkNav.block);
    });
  });

  group('the ad blockers', () {
    test('the exemptions match the hosts that serve human checks, nothing else', () {
      final filters = challengeHosts.map(RegExp.new).toList();
      bool exempt(String url) => filters.any((f) => f.hasMatch(url));
      expect(exempt('https://challenges.cloudflare.com/turnstile/v0/api.js'), isTrue);
      expect(exempt('https://www.google.com/recaptcha/api.js'), isTrue);
      expect(exempt('https://gstatic.com/recaptcha/releases/x.js'), isTrue);
      expect(exempt('https://hcaptcha.com/1/api.js'), isTrue);
      expect(exempt('https://ads.example/track.js'), isFalse);
      expect(exempt('https://notgoogle.com/recaptcha/api.js'), isFalse);
    });
  });
}
