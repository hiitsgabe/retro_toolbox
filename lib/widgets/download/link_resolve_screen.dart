import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Full-screen in-app browser for a link that is a landing page, not a file:
/// an ad wall, a human check, a file host's own page. The user reaches the
/// file themselves; the transfer the page starts is not run here — its URL is
/// handed back so the app's own downloader fetches it, with resume, progress
/// and the usual destination folder.
///
/// Pops with that URL, or null when the user backs out.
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
  bool _popped = false;
  String _status = 'Abrindo a página…';

  void _finish(String? url) {
    if (_popped || !mounted) return;
    _popped = true;
    Navigator.of(context).pop(url);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.fileName, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
            onPressed: () => _finish(null),
            child: const Text('Cancelar'),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: InAppWebView(
              initialUrlRequest: URLRequest(url: WebUri(widget.url)),
              // Without this the webview swallows the download it starts and
              // the final URL never reaches us.
              initialSettings: InAppWebViewSettings(useOnDownloadStart: true),
              onLoadStop: (_, __) {
                if (mounted && !_popped) {
                  setState(() => _status = 'Siga até o download. O app baixa o arquivo assim que a página o iniciar.');
                }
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
