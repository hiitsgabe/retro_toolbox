import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:retro_toolbox/services/shortlink_detector.dart';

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
  Timer? _poll;
  bool _done = false;
  String _status = 'Resolvendo o shortlink…';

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

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  bool _acceptable(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.host.isEmpty || (uri.scheme != 'http' && uri.scheme != 'https')) return false;
    final host = uri.host.toLowerCase();
    return !isShortlinkHost(host) && !looksLikeAdHost(host) && !_isChallenge(host);
  }

  void _finish(String raw) {
    if (_done) return;
    final url = raw.trim();
    if (!_acceptable(url)) return;
    _done = true;
    _poll?.cancel();
    if (mounted) Navigator.of(context).pop(url);
  }

  void _check(WebUri? uri) {
    final raw = uri?.toString();
    if (raw != null && _acceptable(raw)) _finish(raw);
  }

  Future<void> _reload() async {
    setState(() => _status = 'Recarregando…');
    await _controller?.reload();
  }

  Future<void> _useCurrent() async {
    final raw = (await _controller?.getUrl())?.toString();
    if (raw == null || !_acceptable(raw)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Ainda é um shortlink, captcha ou anúncio.')));
      }
      return;
    }
    _finish(raw);
  }

  void _startPolling() {
    _poll ??= Timer.periodic(const Duration(milliseconds: 700), (_) async {
      final controller = _controller;
      if (controller == null || _done) return;
      try {
        _check(await controller.getUrl());
      } catch (_) {
        // The webview may be mid-navigation; the next tick tries again.
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.detected?.label ?? 'Shortlink';
    return Scaffold(
      appBar: AppBar(
        title: Text('Bypass — $label'),
        actions: [
          IconButton(tooltip: 'Recarregar', onPressed: _controller == null ? null : _reload, icon: const Icon(Icons.refresh)),
          IconButton(tooltip: 'Usar link atual', onPressed: _controller == null ? null : _useCurrent, icon: const Icon(Icons.link)),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancelar'),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: InAppWebView(
              initialUrlRequest: URLRequest(url: WebUri(widget.url)),
              initialUserScripts: UnmodifiableListView([UserScript(injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START, source: _bypassJs)]),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
                domStorageEnabled: true,
                mediaPlaybackRequiresUserGesture: false,
                supportMultipleWindows: false,
                javaScriptCanOpenWindowsAutomatically: false,
                useShouldOverrideUrlLoading: true,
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
                        setState(() => _status = 'Resolva o captcha na página. Toque em Recarregar se a página travar.');
                      }
                      return null;
                    });
                setState(() => _status = 'Página carregada — aguardando a verificação…');
                _startPolling();
              },
              onLoadStop: (controller, url) async {
                _check(url);
                if (mounted && !_done) setState(() => _status = 'Página carregada — aguardando a verificação…');
                // Belt and suspenders for platforms without document-start
                // scripts: re-running is a no-op when the guard is already set.
                try {
                  await controller.evaluateJavascript(source: _bypassJs);
                } catch (e) {
                  debugPrint('Shortlink bypass injection failed: $e');
                }
                _startPolling();
              },
              onUpdateVisitedHistory: (controller, url, isReload) => _check(url),
              shouldOverrideUrlLoading: (controller, action) async {
                if (!action.isForMainFrame) return NavigationActionPolicy.ALLOW;
                final uri = action.request.url;
                if (uri == null) return NavigationActionPolicy.ALLOW;
                if (uri.scheme != 'http' && uri.scheme != 'https') return NavigationActionPolicy.CANCEL;
                final host = uri.host.toLowerCase();
                if (_isChallenge(host)) return NavigationActionPolicy.ALLOW;
                if (!isShortlinkHost(host) && !looksLikeAdHost(host)) {
                  _finish(uri.toString());
                  return NavigationActionPolicy.CANCEL;
                }
                if (looksLikeAdHost(host)) return NavigationActionPolicy.CANCEL;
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
  function interesting(url) {
    return /\/links\/go|\/go\b|\/redirect|\/getlink|\/api\/|\/verify|\/link\b|\/download/i.test(url || '');
  }
  function scan(obj, depth) {
    if (!obj || depth > 6) return;
    if (Array.isArray(obj)) {
      for (var i = 0; i < obj.length && i < 20; i++) scan(obj[i], depth + 1);
      return;
    }
    if (typeof obj !== 'object') return;
    var keys = ['url', 'destination', 'dest', 'redirect', 'target', 'href', 'goto', 'final', 'link'];
    for (var k = 0; k < keys.length; k++) {
      var v = obj[keys[k]];
      if (typeof v === 'string' && /^https?:\/\//i.test(v)) { send(v); return; }
    }
    for (var key in obj) {
      if (Object.prototype.hasOwnProperty.call(obj, key)) scan(obj[key], depth + 1);
    }
  }

  // Popunders: never let the page spawn an ad window, and never trust a
  // window.open URL as the destination (shrinkme-click fires one at its
  // "Continue" button). Real destinations are read from the DOM/JSON instead.
  try {
    window.open = function () { return null; };
  } catch (e) {}

  var nativeFetch = window.fetch;
  if (nativeFetch) {
    window.fetch = function () {
      var url = '';
      try { url = typeof arguments[0] === 'string' ? arguments[0] : (arguments[0] && arguments[0].url) || ''; } catch (e) {}
      var promise = nativeFetch.apply(this, arguments);
      try {
        if (interesting(url)) {
          promise.then(function (res) {
            try { res.clone().text().then(function (text) { try { scan(JSON.parse(text), 0); } catch (e) {} }); } catch (e) {}
          });
        }
      } catch (e) {}
      return promise;
    };
  }

  var xhrOpen = XMLHttpRequest.prototype.open;
  var xhrSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (method, url) {
    this.__rtUrl = url;
    return xhrOpen.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function () {
    var xhr = this;
    try {
      if (interesting(xhr.__rtUrl)) {
        xhr.addEventListener('load', function () {
          try { scan(JSON.parse(xhr.responseText), 0); } catch (e) {}
        });
      }
    } catch (e) {}
    return xhrSend.apply(this, arguments);
  };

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
    unblock(el);
    try { el.click(); } catch (e) {}
    try { el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true })); } catch (e) {}
    return true;
  }
  function submitForm(selector) {
    var form = document.querySelector(selector);
    if (!form || form.__rtSubmitted) return false;
    form.__rtSubmitted = true;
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
    if (captchaPresent()) return true;
    var text = (document.body && document.body.innerText || '').toLowerCase();
    return text.indexOf('captcha') !== -1 && /(fail|incorrect|try again|not passed|verification)/.test(text);
  }
  function clickByText() {
    var words = ['get link', 'continue', 'proceed', 'click here', 'visit link', 'open link',
                 'access link', 'generate link', 'get download', 'download now', 'free download',
                 'skip ad', 'go to link'];
    var els = document.querySelectorAll('a,button,input[type=submit],[role=button]');
    for (var i = 0; i < els.length; i++) {
      var el = els[i];
      if (el.__rtClicked) continue;
      if (el.closest && el.closest('#captchaShortlink, .cf-turnstile, .g-recaptcha, .h-captcha') && captchaPending()) continue;
      var text = (el.innerText || el.value || el.textContent || '').toLowerCase();
      if (!text) continue;
      for (var w = 0; w < words.length; w++) {
        if (text.indexOf(words[w]) !== -1) {
          el.__rtClicked = true;
          unblock(el);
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
    if (token && token.value && !window.__rtThemezon) {
      window.__rtThemezon = true;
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
    } else if (next && next.href && !window.__rtNextPage) {
      window.__rtNextPage = true;
      location.href = next.href;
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
      if (captchaBlocked()) {
        if (!window.__rtSaidCaptcha) {
          window.__rtSaidCaptcha = true;
          try { window.flutter_inappwebview.callHandler('rtShortlinkStatus', 'captcha'); } catch (e) {}
        }
        return;
      }
      var direct = extract();
      if (direct) { send(direct); return; }
      if (!submitForm('form[name="tp"], form#go-link')) {
        if (!click('#btn6, a.get-link, button#go-submit, #btn-get-link, #get-link-btn, #wpsafe-generate a, .download-button')) {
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
