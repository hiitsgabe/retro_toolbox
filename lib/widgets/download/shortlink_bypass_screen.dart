import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:retro_toolbox/services/shortlink_detector.dart';
import 'package:url_launcher/url_launcher.dart';

/// Full-screen browser that resolves an ad-gated shortlink to its final URL.
///
/// The page's own scripts must run for the token/cookie dance (and the
/// occasional captcha) to complete, so the bypass works in page context: a
/// document-start script skips countdowns, submits the AdLinkFly/safelink
/// forms, sniffs the `/links/go`-style JSON responses, and reports a captured
/// destination back through the JavaScript bridge. Navigation away from a
/// shortener host is also treated as the answer. Pops with the direct URL, or
/// null when the user backs out.
class ShortlinkBypassScreen extends StatefulWidget {
  const ShortlinkBypassScreen({super.key, required this.url, this.detected});

  final String url;
  final DetectedShortlink? detected;

  static Future<String?> push(BuildContext context, String url) {
    return Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => ShortlinkBypassScreen(url: url, detected: detectShortlink(url))),
    );
  }

  @override
  State<ShortlinkBypassScreen> createState() => _ShortlinkBypassScreenState();
}

class _ShortlinkBypassScreenState extends State<ShortlinkBypassScreen> {
  InAppWebViewController? _controller;
  bool _done = false;
  Timer? _tokenWatch;
  String _status = 'Resolving shortlink…';

  static const _challengeHosts = {
    'challenges.cloudflare.com',
    'hcaptcha.com',
    'www.hcaptcha.com',
    'newassets.hcaptcha.com',
    'www.google.com',
    'www.gstatic.com',
    'recaptcha.google.com',
  };

  bool _isChallenge(String host) => _challengeHosts.contains(host) || host.endsWith('.hcaptcha.com');

  bool get _isShrinkme => widget.detected?.kind == ShortlinkKind.shrinkme;

  @override
  void dispose() {
    _tokenWatch?.cancel();
    super.dispose();
  }

  bool _acceptable(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.host.isEmpty || (uri.scheme != 'http' && uri.scheme != 'https')) return false;
    final host = uri.host.toLowerCase();
    return !isShortlinkHost(host) && !looksLikeAdUrl(uri) && !_isChallenge(host);
  }

  void _finish(String raw) {
    if (_done) return;
    final url = raw.trim();
    if (!_acceptable(url)) return;
    _done = true;
    _tokenWatch?.cancel();
    if (mounted) Navigator.of(context).pop(url);
  }

  Future<void> _reload() async {
    setState(() => _status = 'Reloading…');
    await _controller?.reload();
  }

  /// Cloudflare Turnstile rejects old WebViews (this device ships 109 while
  /// Chrome is 158). Chrome is the reliable place to solve it; the user comes
  /// back with the final link.
  Future<void> _openChrome() async {
    final raw = (await _controller?.getUrl())?.toString() ?? widget.url;
    final uri = Uri.tryParse(raw);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (mounted) {
        setState(() => _status = 'Solve it in Chrome. Copy the download link, then back here: ⋮ → Paste final link.');
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not open Chrome: $e')));
    }
  }

  Future<void> _pasteFinal() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
    if (text == null || text.isEmpty) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copy the download link in Chrome first.')));
      return;
    }
    if (!_acceptable(text)) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Still a shortlink, captcha or ad.')));
      return;
    }
    _finish(text);
  }

  Future<void> _useCurrent() async {
    final raw = (await _controller?.getUrl())?.toString();
    if (raw == null || !_acceptable(raw)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Still a shortlink, captcha or ad.')));
      }
      return;
    }
    _finish(raw);
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.detected?.label ?? 'Shortlink';
    return Scaffold(
      appBar: AppBar(
        title: Text('Bypass — $label'),
        actions: [
          IconButton(tooltip: 'Reload', onPressed: _controller == null ? null : _reload, icon: const Icon(Icons.refresh)),
          IconButton(tooltip: 'Usar link atual', onPressed: _controller == null ? null : _useCurrent, icon: const Icon(Icons.link)),
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (value) {
              if (value == 'chrome') _openChrome();
              if (value == 'paste') _pasteFinal();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'chrome', child: Text('Open in Chrome')),
              PopupMenuItem(value: 'paste', child: Text('Paste final link')),
            ],
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: InAppWebView(
              initialUrlRequest: URLRequest(url: WebUri(widget.url)),
              // ShrinkMe hosts its own Turnstile, which fails once any script is
              // injected into the page; later hops still get the bypass on load.
              initialUserScripts: _isShrinkme
                  ? null
                  : UnmodifiableListView([UserScript(injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START, source: _bypassJs)]),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
                domStorageEnabled: true,
                databaseEnabled: true,
                thirdPartyCookiesEnabled: true,
                useWideViewPort: true,
                loadWithOverviewMode: true,
                allowFileAccess: true,
                allowContentAccess: true,
                mediaPlaybackRequiresUserGesture: false,
                // Popups must be caught, not refused: a refused window.open loads
                // the ad over the page itself and the chain is lost.
                supportMultipleWindows: true,
                javaScriptCanOpenWindowsAutomatically: false,
                useShouldOverrideUrlLoading: true,
                useOnDownloadStart: true,
              ),
              onWebViewCreated: (controller) {
                _controller = controller;
                controller.addJavaScriptHandler(
                    handlerName: 'rtShortlinkResolved',
                    callback: (args) {
                      if (args.isNotEmpty && args.first is String) _finish(args.first as String);
                      return null;
                    });
                controller.addJavaScriptHandler(
                    handlerName: 'rtShortlinkStatus',
                    callback: (args) {
                      if (args.isNotEmpty && args.first == 'captcha' && mounted && !_done) {
                        setState(
                            () => _status = 'Cloudflare rejected this WebView. Use ⋮ → Open in Chrome; copy the download link, then ⋮ → Paste final link.');
                      }
                      return null;
                    });
                setState(() =>
                    _status = _isShrinkme ? 'Solve the Cloudflare check on the page; the app continues on its own.' : 'Page loaded — waiting for the check…');
              },
              onLoadStop: (controller, url) async {
                debugPrint('[rt] load $url');
                if (_done) return;
                if (mounted) {
                  setState(() =>
                      _status = _isShrinkme ? 'Solve the Cloudflare check on the page; the app continues on its own.' : 'Page loaded — waiting for the check…');
                }
                _tokenWatch?.cancel();
                if (url != null && detectShortlink(url.toString())?.kind == ShortlinkKind.shrinkme) {
                  // Read-only until the user passes Turnstile; clicking on before
                  // the token exists is what made the check fail.
                  _tokenWatch = Timer.periodic(const Duration(seconds: 1), (_) async {
                    try {
                      final passed = await controller.evaluateJavascript(source: _turnstilePassedJs);
                      if (passed == true) {
                        _tokenWatch?.cancel();
                        await controller.evaluateJavascript(source: _bypassJs);
                      }
                    } catch (_) {}
                  });
                  return;
                }
                try {
                  await controller.evaluateJavascript(source: _bypassJs);
                } catch (e) {
                  debugPrint('Shortlink bypass injection failed: $e');
                }
              },
              onCreateWindow: (controller, action) async {
                debugPrint('[rt] popup dropped ${action.request.url}');
                return true;
              },
              onDownloadStartRequest: (controller, request) {
                final raw = request.url.toString();
                if (mounted && _acceptable(raw)) _finish(raw);
              },
              shouldOverrideUrlLoading: (controller, action) async {
                if (!action.isForMainFrame) return NavigationActionPolicy.ALLOW;
                final uri = action.request.url;
                if (uri == null) return NavigationActionPolicy.ALLOW;
                if (uri.scheme != 'http' && uri.scheme != 'https') return NavigationActionPolicy.CANCEL;
                // Follow the chain; an intermediate landing page is not the
                // file. Only known ad origins are cut.
                if (looksLikeAdUrl(uri)) {
                  debugPrint('[rt] blocked ad nav $uri');
                  return NavigationActionPolicy.CANCEL;
                }
                return NavigationActionPolicy.ALLOW;
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _status,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

const _turnstilePassedJs = r'''
!!Array.prototype.some.call(document.querySelectorAll('[name="cf-turnstile-response"]'), function (el) { return !!el.value; })
''';

const _bypassJs = r'''
(function () {
  if (window.__rtBypassInstalled) return;
  window.__rtBypassInstalled = true;

  var HANDLER = 'rtShortlinkResolved';
  function send(url) {
    try {
      if (typeof url === 'string' && /^https?:\/\//i.test(url)) {
        window.flutter_inappwebview.callHandler(HANDLER, url);
      }
    } catch (e) {}
  }
  function unblock(el) {
    if (!el) return;
    try {
      el.removeAttribute('disabled');
      el.removeAttribute('aria-disabled');
      if (el.classList) { el.classList.remove('disabled'); el.classList.add('enabled'); }
      el.style.pointerEvents = 'auto';
      el.style.opacity = '1';
    } catch (e) {}
  }
  function click(selector) {
    var el = document.querySelector(selector);
    if (!el || el.__rtClicked) return false;
    el.__rtClicked = true;
    console.log('[rt] click ' + selector + ' ' + location.href);
    unblock(el);
    try { el.click(); } catch (e) {}
    try { el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true })); } catch (e) {}
    return true;
  }
  function submitForm(selector) {
    var form = document.querySelector(selector);
    if (!form || form.__rtSubmitted) return false;
    form.__rtSubmitted = true;
    console.log('[rt] submit ' + selector + ' ' + location.href);
    try { form.submit(); } catch (e) {}
    try { if (form.requestSubmit) form.requestSubmit(); } catch (e) {}
    return true;
  }
  function captchaPending() {
    var token = document.querySelector('input[name="cf-turnstile-response"], textarea[name="g-recaptcha-response"], [name="h-captcha-response"], [name="adcopy_response"]');
    if (token && token.value) return false;
    return !!document.querySelector('#captchaShortlink, .cf-turnstile, .g-recaptcha, .h-captcha');
  }
  function captchaPresent() {
    return !!document.querySelector('#captchaShortlink, .cf-turnstile, .g-recaptcha, .h-captcha,'
      + ' iframe[src*="challenges.cloudflare.com"], iframe[src*="recaptcha"], iframe[src*="hcaptcha"]');
  }
  function captchaBlocked() {
    if (captchaPresent()) return captchaPending();
    var text = (document.body && document.body.innerText || '').toLowerCase();
    return text.indexOf('captcha') !== -1 && /(fail|incorrect|try again|not passed|verification)/.test(text);
  }
  function cloudflarePassed() {
    var text = (document.body && document.body.innerText || '').toLowerCase();
    return text.indexOf('success') !== -1 && text.indexOf('cloudflare') !== -1;
  }
  function clickByText() {
    var solved = cloudflarePassed();
    var words = ['get link', 'continue', 'proceed', 'click here', 'visit link', 'open link',
                 'access link', 'generate link', 'get download', 'download now', 'free download',
                 'skip ad', 'go to link'];
    var els = document.querySelectorAll('a,button,input[type=submit],[role=button]');
    for (var i = 0; i < els.length; i++) {
      var el = els[i];
      if (el.__rtClicked) continue;
      // A disabled or hidden button is still counting down; forcing it early
      // reposts the same page, which looped the SMG article chain.
      if (el.disabled || el.getAttribute('aria-disabled') === 'true' || el.hidden || !el.offsetParent) continue;
      if (el.getAttribute && (el.getAttribute('href') || '').charAt(0) === '#') continue;
      if (!solved && el.closest && el.closest('#captchaShortlink, .cf-turnstile, .g-recaptcha, .h-captcha') && captchaPending()) continue;
      var text = (el.innerText || el.value || el.textContent || '').toLowerCase();
      if (!text) continue;
      for (var w = 0; w < words.length; w++) {
        if (text.indexOf(words[w]) !== -1) {
          el.__rtClicked = true;
          console.log('[rt] clickText ' + words[w] + ' ' + (el.outerHTML || '').slice(0, 160) + ' ' + location.href);
          try { el.click(); } catch (e) {}
          return true;
        }
      }
    }
    return false;
  }
  function destinationOf(el) {
    if (!el) return null;
    var anchor = el.closest ? el.closest('a[href]') : null;
    if (anchor && anchor.href && /^https?:\/\//i.test(anchor.href)) return anchor.href;
    var onclick = (el.getAttribute && el.getAttribute('onclick')) || '';
    var open = onclick.match(/window\.open\(\s*['"](https?:\/\/[^'"]+)['"]/);
    return open ? open[1] : null;
  }
  function extract() {
    // WP Safelink: the landing anchor carries base64 JSON in safelink_redirect.
    var safe = document.querySelector('#wpsafe-link a, a[href*="safelink_redirect="], a[onclick*="safelink_redirect="]');
    if (safe) {
      var raw = (safe.getAttribute('href') || '') + ' ' + (safe.getAttribute('onclick') || '');
      var match = raw.match(/safelink_redirect=([^'"?&]+)/);
      if (match) {
        try {
          var decoded = atob(decodeURIComponent(match[1]));
          var found = decoded.match(/"safelink"\s*:\s*"([^"]+)"/) || decoded.match(/"linkr"\s*:\s*"([^"]+)"/);
          if (found) return found[1].replace(/\\\//g, '/');
        } catch (e) {}
      }
    }

    // Themezon-style safelink: post the hidden token, then follow #nextPage.
    var token = document.querySelector('input[name="newwpsafelink"]');
    var next = document.querySelector('#nextPage a');
    // Article 2 carries the token too; following #nextPage first stops the
    // re-POST that bounced between the two articles forever.
    if (next && next.href && next.href.indexOf('#') === -1) {
      if (!window.__rtNextPage) {
        window.__rtNextPage = true;
        console.log('[rt] nextPage ' + next.href);
        location.href = next.href;
      }
    } else if (token && token.value && !window.__rtThemezon) {
      window.__rtThemezon = true;
      console.log('[rt] themezon ' + location.href);
      var form = document.createElement('form');
      form.method = 'POST';
      form.action = '/?redirect_to=random';
      var field = document.createElement('input');
      field.type = 'hidden';
      field.name = 'newwpsafelink';
      field.value = token.value;
      form.appendChild(field);
      document.body.appendChild(form);
      try { form.submit(); } catch (e) {}
    }

    var selectors = ['#tp-snp2', 'a.get-link', '#btn6', '#btn-get-link', '#get-link-btn',
                     '#go-submit', '#wpsafe-generate a', '.download-button', '#download-button',
                     'a[href^="/links/go"]'];
    for (var i = 0; i < selectors.length; i++) {
      var target = destinationOf(document.querySelector(selectors[i]));
      if (target) return target;
    }

    try {
      if (window.wpsafehuman) window.wpsafehuman();
      if (window.wpsafegenerate) window.wpsafegenerate();
    } catch (e) {}
    return null;
  }
  function tick() {
    try {
      if (captchaBlocked() && !cloudflarePassed()) {
        if (!window.__rtSaidCaptcha) {
          window.__rtSaidCaptcha = true;
          try { window.flutter_inappwebview.callHandler('rtShortlinkStatus', 'captcha'); } catch (e) {}
        }
        return;
      }
      var direct = extract();
      if (direct) { console.log('[rt] direct ' + direct); send(direct); return; }
      if (!submitForm('form[name="tp"], form#go-link')) {
        if (!click('#div-human-verification a, #btn6, a.get-link, button#go-submit, #btn-get-link, #get-link-btn, #wpsafe-generate a, .download-button')) {
          clickByText();
        }
      }
    } catch (e) {}
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', tick);
  } else {
    tick();
  }
  window.setTimeout(function run() { tick(); window.setTimeout(run, 800); }, 500);
})();
''';
