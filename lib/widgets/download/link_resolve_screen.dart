import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Hosts that serve the human checks themselves. Everything else third-party
/// is cut, so the challenge still works while the ad payloads never load.
const challengeHosts = [
  r'^https?://([a-z0-9-]+\.)*google\.com/recaptcha',
  r'^https?://([a-z0-9-]+\.)*gstatic\.com/recaptcha',
  r'^https?://([a-z0-9-]+\.)*hcaptcha\.com/',
  r'^https?://challenges\.cloudflare\.com/',
  r'^https?://([a-z0-9-]+\.)*cloudflare\.com/cdn-cgi/',
];

/// Blocks third-party scripts, frames and images — where the ads live — then
/// puts the challenge providers back.
final adBlockers = <ContentBlocker>[
  ContentBlocker(
    trigger: ContentBlockerTrigger(
      urlFilter: '.*',
      loadType: [ContentBlockerTriggerLoadType.THIRD_PARTY],
      resourceType: [
        ContentBlockerTriggerResourceType.SCRIPT,
        ContentBlockerTriggerResourceType.DOCUMENT,
        ContentBlockerTriggerResourceType.IMAGE,
        ContentBlockerTriggerResourceType.SVG_DOCUMENT,
        ContentBlockerTriggerResourceType.RAW,
      ],
    ),
    action: ContentBlockerAction(type: ContentBlockerActionType.BLOCK),
  ),
  for (final host in challengeHosts)
    ContentBlocker(
      trigger: ContentBlockerTrigger(urlFilter: host),
      action: ContentBlockerAction(type: ContentBlockerActionType.IGNORE_PREVIOUS_RULES),
    ),
];

/// Submits the page's own form once the human check it carries already holds
/// an answer — the one the user just gave. It reads that value, never writes
/// one: with the field empty this does nothing and the user solves the check.
const _submitWhenSolved = """
  const solved = (e) => /captcha|turnstile|challenge/i.test((e.name || '') + ' ' + (e.id || ''))
      && typeof e.value === 'string' && e.value.length > 20;
  const form = [...document.forms].find((f) => [...f.elements].some(solved));
  if (!form) return 'waiting';
  form.submit();
  return 'submitted';
""";

/// What to do with a navigation the page asks for.
enum LinkNav {
  /// Same host, a subframe, or a jump the user agreed to.
  allow,

  /// The page sending itself somewhere else on its own: an ad redirect.
  block,

  /// A tap that leaves the host — on these pages, usually an ad.
  ask,
}

/// The rule behind [LinkResolveScreen]'s leash, kept apart so it can be read
/// and tested on its own.
LinkNav decideNav({
  required String currentHost,
  required String targetHost,
  required bool isMainFrame,
  required bool hasGesture,
}) {
  if (!isMainFrame) return LinkNav.allow;
  if (targetHost.isEmpty || targetHost == currentHost) return LinkNav.allow;
  return hasGesture ? LinkNav.ask : LinkNav.block;
}

/// Full-screen in-app browser for a link that is a landing page, not a file:
/// an ad wall, a human check, a file host's own page. The user gets themselves
/// to the file; the transfer the page starts is not run here — its URL is
/// handed back so the app's own downloader fetches it, with resume, progress
/// and the usual destination folder.
///
/// The page is kept on a short leash: no popups, no third-party ad payloads,
/// and a page that tries to send itself somewhere else without the user
/// touching anything does not get to. A tap that does leave the host asks
/// first, so a mis-tap on an ad is one "Voltar" away.
///
/// Pops with the file's URL, or null when the user backs out.
class LinkResolveScreen extends StatefulWidget {
  const LinkResolveScreen({super.key, required this.url, required this.fileName});

  final String url;

  /// What the user is fetching, shown so a page full of ads stays legible.
  final String fileName;

  static Future<String?> push(BuildContext context, String url, String fileName) {
    return Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => LinkResolveScreen(url: url, fileName: fileName)),
    );
  }

  @override
  State<LinkResolveScreen> createState() => _LinkResolveScreenState();
}

class _LinkResolveScreenState extends State<LinkResolveScreen> {
  InAppWebViewController? _controller;
  bool _popped = false;
  bool _asking = false;
  late String _host = Uri.parse(widget.url).host;
  String _status = 'Abrindo a página…';

  void _finish(String? url) {
    if (_popped || !mounted) return;
    _popped = true;
    Navigator.of(context).pop(url);
  }

  void _say(String status) {
    if (mounted && !_popped) setState(() => _status = status);
  }

  /// Asks before following a tap off the current host: on these pages most of
  /// them are ads wearing a download button.
  Future<bool> _confirmLeaving(String host) async {
    if (_asking) return false;
    _asking = true;
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Sair para outro site?'),
        content: Text('Esta página quer te levar para $host.\n\n'
            'Se você não clicou em "baixar", provavelmente é anúncio.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Ficar')),
          TextButton(onPressed: () => Navigator.of(context).pop(true), child: Text('Ir para $host')),
        ],
      ),
    );
    _asking = false;
    return go ?? false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.fileName, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Voltar ao link',
            icon: const Icon(Icons.restart_alt),
            onPressed: () {
              _host = Uri.parse(widget.url).host;
              _controller?.loadUrl(urlRequest: URLRequest(url: WebUri(widget.url)));
            },
          ),
          TextButton(onPressed: () => _finish(null), child: const Text('Cancelar')),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: InAppWebView(
              initialUrlRequest: URLRequest(url: WebUri(widget.url)),
              initialSettings: InAppWebViewSettings(
                // Without this the webview swallows the download it starts and
                // the final URL never reaches us.
                useOnDownloadStart: true,
                useShouldOverrideUrlLoading: true,
                // Ads open themselves in new windows; there are none here.
                supportMultipleWindows: false,
                javaScriptCanOpenWindowsAutomatically: false,
                contentBlockers: adBlockers,
              ),
              onWebViewCreated: (controller) => _controller = controller,
              shouldOverrideUrlLoading: (controller, action) async {
                final target = action.request.url;
                if (target == null) return NavigationActionPolicy.ALLOW;
                switch (decideNav(
                  currentHost: _host,
                  targetHost: target.host,
                  isMainFrame: action.isForMainFrame,
                  hasGesture: action.hasGesture ?? false,
                )) {
                  case LinkNav.allow:
                    return NavigationActionPolicy.ALLOW;
                  case LinkNav.block:
                    _say('Bloqueei um redirecionamento para ${target.host}.');
                    return NavigationActionPolicy.CANCEL;
                  case LinkNav.ask:
                    if (!await _confirmLeaving(target.host)) return NavigationActionPolicy.CANCEL;
                    _host = target.host;
                    return NavigationActionPolicy.ALLOW;
                }
              },
              onLoadStop: (controller, _) async {
                if (_popped) return;
                final result = await controller.evaluateJavascript(source: '(() => {$_submitWhenSolved})()');
                _say(result == 'submitted'
                    ? 'Verificação enviada — seguindo para o arquivo…'
                    : 'Resolva a verificação na página. O resto eu sigo daqui.');
              },
              onDownloadStartRequest: (_, request) => _finish(request.url.toString()),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              _status,
              style: Theme.of(context).textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
  }
}
