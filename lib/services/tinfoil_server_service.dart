import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:retro_toolbox/widgets/menu_grid/console_slug.dart';
import 'package:retro_toolbox/models/console_model.dart';
import 'package:retro_toolbox/models/game_addon_model.dart';
import 'package:retro_toolbox/models/game_model.dart';
import 'package:retro_toolbox/services/link_download.dart';

/// Serves a Tinfoil "shop": an index of the catalog's Switch games, their
/// updates and DLC, plus a streaming proxy that injects source auth (IA S3 /
/// bearer / cookie). Files already on the device are served from disk instead.
class TinfoilEntry {
  /// The game, or the addon as a Game (GameAddon.toGame).
  final Game game;
  final Console console;
  final String fileName;

  /// The file on the device (download or updates folder), when it is there.
  final String? localPath;
  const TinfoilEntry({required this.game, required this.console, required this.fileName, this.localPath});
}

class TinfoilServerService {
  static const _switchFormats = {'.nsp', '.nsz', '.xci', '.xcz'};

  static bool isSwitchConsole(Console c) => c.resolvedPlatform == 'switch';

  // Switch title IDs are 16 hex digits starting with 01 (retail); catalog
  // titles omit them, but the download URL path usually carries one.
  static final _titleIdPattern = RegExp(r'01[0-9A-Fa-f]{14}');

  static String? titleIdFor(Game game) {
    final m = _titleIdPattern.firstMatch(game.title) ?? _titleIdPattern.firstMatch(game.url);
    return m?.group(0)?.toUpperCase();
  }

  /// Tinfoil lists a file under "New Games" with cover art only when it can
  /// read the title ID from the filename as `[0100..]`. Titles here lack it, so
  /// we inject the ID pulled from the URL before the extension.
  static String _fileName(Game game) {
    final safe = _safe(game.title.split('/').last);
    final tid = titleIdFor(game);
    if (tid == null || safe.contains(tid)) return safe;
    final dot = safe.lastIndexOf('.');
    final base = dot > 0 ? safe.substring(0, dot) : safe;
    final ext = dot > 0 ? safe.substring(dot) : '';
    return '$base [$tid]$ext';
  }

  /// [name] with anything but letters, digits and plain punctuation as `_`.
  static String _safe(String name) => name.split('').map((ch) => RegExp(r"[a-zA-Z0-9 .\-_()\[\]']").hasMatch(ch) ? ch : '_').join();

  /// [update] of [game] as Tinfoil names it: the update's title id is the
  /// base id with its last 3 digits set to 800. Null without a base id.
  static String? _updateFileName(Game game, GameAddon update) {
    final tid = titleIdFor(game);
    if (tid == null) return null;
    final safe = _safe(game.title.split('/').last);
    final dot = safe.lastIndexOf('.');
    final base = dot > 0 ? safe.substring(0, dot) : safe;
    return _safe('$base [${tid.substring(0, 13)}800][${update.label}]${p.extension(update.fileName)}');
  }

  /// Switch files in [dir] by name without extension (a download stays
  /// `.nsz`, or becomes `.nsp` once decompressed).
  static Map<String, String> localSwitchFiles(String? dir) {
    if (dir == null || dir.isEmpty) return const {};
    try {
      return {
        for (final f in Directory(dir).listSync().whereType<File>())
          if (_switchFormats.contains(p.extension(f.path).toLowerCase())) p.basenameWithoutExtension(f.path): f.path,
      };
    } catch (_) {
      return const {};
    }
  }

  /// Extra shop paths: games already on the device, and every game. Tinfoil
  /// merges an index's `directories` into one shop instead of showing them as
  /// folders; the root index's `locations` adds Fast install to the console's
  /// File Browser as its own entry instead.
  static const fastInstallFolder = 'Fast install';
  static const allGamesFolder = 'All games';

  /// Builds the Tinfoil index JSON and the route map keyed `<consoleId>/<idx>`,
  /// with a game's updates and DLC after it as `<consoleId>/<idx>u<n>` and
  /// `<consoleId>/<idx>d<n>`. [hostPort] is the address the Switch reached us
  /// on (its Host header). [localFiles] gives a console's [localSwitchFiles]
  /// for games, [addonFiles] the same for addons: those are listed with the
  /// local file's extension and size. [folder] picks a sub-shop
  /// ([fastInstallFolder] lists just the local files); null is the full shop.
  static (Map<String, dynamic>, Map<String, TinfoilEntry>) buildIndex(Map<Console, List<Game>> gamesByConsole, String hostPort,
      {Map<String, String> Function(Console)? localFiles, Map<String, String> Function(Console)? addonFiles, String? folder}) {
    final files = <Map<String, dynamic>>[];
    final localOnly = <Map<String, dynamic>>[];
    final routes = <String, TinfoilEntry>{};
    var games = 0, updates = 0, dlcs = 0;
    gamesByConsole.forEach((console, consoleGames) {
      final local = localFiles?.call(console) ?? const {};
      final localAddons = addonFiles?.call(console) ?? const {};
      void add(String key, Game game, String fileName, Map<String, String> onDisk) {
        final localPath = onDisk[p.basenameWithoutExtension(game.filename)];
        var size = game.size;
        if (localPath != null) {
          fileName = p.setExtension(fileName, p.extension(localPath).toLowerCase());
          size = File(localPath).lengthSync();
        }
        routes[key] = TinfoilEntry(game: game, console: console, fileName: fileName, localPath: localPath);
        final file = {
          'url': 'http://$hostPort/dl/$key/${Uri.encodeComponent(fileName)}',
          'size': size,
        };
        files.add(file);
        if (localPath != null) localOnly.add(file);
      }

      for (var i = 0; i < consoleGames.length; i++) {
        final game = consoleGames[i];
        add('${console.id}/$i', game, _fileName(game), local);
        games++;
        for (final (j, update) in game.updates.indexed) {
          final name = _updateFileName(game, update);
          if (name == null) continue;
          add('${console.id}/${i}u$j', update.toGame(game), name, localAddons);
          updates++;
        }
        for (final (j, dlc) in game.dlcs.indexed) {
          add('${console.id}/${i}d$j', dlc.toGame(game), _safe(dlc.fileName), localAddons);
          dlcs++;
        }
      }
    });
    return (
      switch (folder) {
        fastInstallFolder => {'files': localOnly, 'success': 'Retro Toolbox: ${localOnly.length} ready for fast install'},
        allGamesFolder => {'files': files, 'success': 'Retro Toolbox: $games games, $updates updates, $dlcs DLC'},
        _ => {
            'files': files,
            'locations': [
              {'url': 'http://$hostPort/${Uri.encodeComponent(fastInstallFolder)}/', 'title': fastInstallFolder, 'action': 'add'},
            ],
            'success': 'Retro Toolbox: $games games, $updates updates, $dlcs DLC, ${localOnly.length} ready for fast install',
          },
      },
      routes,
    );
  }

  HttpServer? _server;
  Map<String, TinfoilEntry> _routes = {};
  Future<Map<Console, List<Game>>> Function()? _loadGames;
  Map<String, String> Function(Console)? _authHeaders;
  String? Function(Console)? _downloadDir;
  String? Function(Console)? _updatesDir;
  // Per server: FPKGi and RTS share the helpers below but count their own.
  final activeTransfers = ValueNotifier<int>(0);

  bool get running => _server != null;
  int get port => _server?.port ?? 0;

  Future<void> start({
    required int port,
    required Future<Map<Console, List<Game>>> Function() loadGames,
    required Map<String, String> Function(Console) authHeaders,
    String? Function(Console)? downloadDir,
    String? Function(Console)? updatesDir,
  }) async {
    await stop();
    _loadGames = loadGames;
    _authHeaders = authHeaders;
    _downloadDir = downloadDir;
    _updatesDir = updatesDir;
    _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _server!.listen(_handle, onError: (e) => debugPrint('tinfoil server error: $e'));
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _routes = {};
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      // Folder URLs end in '/': drop the empty last segment.
      final segments = req.uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (segments.isEmpty) {
        await _serveIndex(req);
      } else if (segments.length == 1 && (segments.first == fastInstallFolder || segments.first == allGamesFolder)) {
        await _serveIndex(req, folder: segments.first);
      } else if (segments.first == 'dl' && segments.length >= 3) {
        await _serveProxy(req, '${segments[1]}/${segments[2]}');
      } else {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      }
    } catch (e) {
      debugPrint('tinfoil request failed: $e');
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    }
  }

  Map<String, String> _localFiles(Console c) => localSwitchFiles(_downloadDir?.call(c));
  Map<String, String> _addonFiles(Console c) => localSwitchFiles(_updatesDir?.call(c));

  /// Streams [file], honouring a single `bytes=a-b` / `bytes=a-` Range,
  /// counted in [transfers] while it runs.
  static Future<void> serveFile(HttpRequest req, File file, {required ValueNotifier<int> transfers}) async {
    final length = await file.length();
    var start = 0, end = length - 1;
    final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '');
    final res = req.response;
    res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    res.headers.contentType = ContentType.binary;
    if (m != null) {
      final a = m.group(1)!, b = m.group(2)!;
      if (a.isEmpty) {
        start = length - (int.tryParse(b) ?? 0); // suffix range: the last N bytes
      } else {
        start = int.parse(a);
        if (b.isNotEmpty) end = int.parse(b);
      }
      if (start < 0) start = 0;
      if (end >= length) end = length - 1;
      if (start > end) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await res.close();
        return;
      }
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
    }
    res.bufferOutput = false;
    res.contentLength = end - start + 1;
    final active = ++transfers.value;
    final started = DateTime.now();
    final status = res.statusCode;
    var sent = 0;
    try {
      if (req.method == 'HEAD') {
        await res.close();
      } else {
        await res.addStream(file.openRead(start, end + 1).map((chunk) {
          sent += chunk.length;
          return chunk;
        }));
        await res.close();
      }
    } finally {
      transfers.value--;
      if (req.method != 'HEAD' && length >= _logThreshold) {
        _logTransfer('disk', p.basename(file.path), req.headers.value(HttpHeaders.rangeHeader), status, sent, started, active);
      }
    }
  }

  /// The address the Switch reached us on — index URLs must use it back.
  String _hostPort(HttpRequest req) => req.headers.value(HttpHeaders.hostHeader) ?? 'localhost:$port';

  Future<void> _serveIndex(HttpRequest req, {String? folder}) async {
    final games = await _loadGames!();
    final (index, routes) = buildIndex(games, _hostPort(req), localFiles: _localFiles, addonFiles: _addonFiles, folder: folder);
    _routes = routes;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(index));
    await req.response.close();
  }

  Future<void> _serveProxy(HttpRequest req, String key) async {
    if (_routes.isEmpty) {
      // Route map lives in memory; rebuild if the app restarted between the
      // Switch fetching the index and starting the download.
      final (_, routes) = buildIndex(await _loadGames!(), _hostPort(req), localFiles: _localFiles, addonFiles: _addonFiles);
      _routes = routes;
    }
    final entry = _routes[key];
    if (entry == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final local = entry.localPath;
    if (local != null && File(local).existsSync()) {
      await serveFile(req, File(local), transfers: activeTransfers);
      return;
    }

    final headers = _authHeaders!(entry.console);
    await proxyUpstream(req, url: entry.game.url, headers: headers, transfers: activeTransfers, preferFastNode: entry.game.url.contains('archive.org'));
  }

  /// Streams [url] to [req] through the storage host's redirects, injecting
  /// [headers] (auth) on every hop and forwarding Range. Never hands a
  /// client an auth/error page as if it were the game file.
  ///
  /// With [saveTo], a full (status 200) download is also written to
  /// `<saveTo>.part` and renamed into place only if the whole body arrived;
  /// any failure deletes the part. A compressed body or an HTML page is never
  /// copied, and while one transfer writes a part, others just proxy.
  /// Counted in [transfers] while it runs.
  static Future<void> proxyUpstream(HttpRequest req,
      {required String url, required Map<String, String> headers, required ValueNotifier<int> transfers, File? saveTo, bool preferFastNode = false}) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 30);
    // A proxy must forward bytes verbatim: auto-decompressing while forwarding
    // the upstream (compressed) Content-Length corrupts the file so Tinfoil
    // reports "failed to open nsp".
    client.autoUncompress = false;
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final active = ++transfers.value;
    final started = DateTime.now();
    var sent = 0;
    String? claimed;
    debugPrint('proxy start ${Uri.parse(url).host} range=${range ?? '-'} active=$active');
    try {
      // Follow redirects with the data request itself (auth on every hop),
      // never a separate probe: some storage hosts hand out links that break
      // after one use, or close a probe's connection before its body.
      var target = Uri.parse(url);
      if (preferFastNode) {
        try {
          target = await pickFastNode(target, headers, client);
          debugPrint('proxy node ${target.host} for ${Uri.parse(url).host}');
        } catch (e) {
          debugPrint('node pick failed: $e');
        }
      }
      HttpClientResponse upstreamRes;
      for (var hop = 0;; hop++) {
        final upstreamReq = await client.getUrl(target);
        upstreamReq.followRedirects = false;
        headers.forEach(upstreamReq.headers.set);
        if (range != null) upstreamReq.headers.set(HttpHeaders.rangeHeader, range);
        upstreamRes = await upstreamReq.close();
        final location = upstreamRes.headers.value(HttpHeaders.locationHeader);
        if (!upstreamRes.isRedirect || location == null || hop >= 5) break;
        await upstreamRes.drain<void>().catchError((_) {});
        target = target.resolve(location);
      }
      // Never hand Tinfoil an auth/error page as if it were the game file.
      if (upstreamRes.statusCode >= 400) {
        debugPrint('proxy upstream $target -> ${upstreamRes.statusCode}');
        await upstreamRes.drain<void>();
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
        return;
      }
      req.response.statusCode = upstreamRes.statusCode;
      req.response.bufferOutput = false;
      for (final h in [
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentEncodingHeader,
      ]) {
        final v = upstreamRes.headers.value(h);
        if (v != null) req.response.headers.set(h, v);
      }
      // IA caps each connection at ~1-2 MB/s; its node links are reusable, so a
      // big span is fetched over several ranged connections and sent in order.
      Stream<List<int>> body = upstreamRes;
      final span = preferFastNode ? rangedSpan(upstreamRes) : null;
      if (span != null && span.$2 - span.$1 + 1 >= _parallelMinBytes) {
        upstreamRes.listen(null).cancel();
        debugPrint('proxy parallel ${target.host} bytes=${span.$1}-${span.$2}');
        body = parallelRangeBody(client, target, headers, span.$1, span.$2);
      }
      final part = saveTo == null ? null : File('${saveTo.path}.part');
      final encoding = upstreamRes.headers.value(HttpHeaders.contentEncodingHeader);
      final type = upstreamRes.headers.value(HttpHeaders.contentTypeHeader) ?? '';
      if (part != null &&
          upstreamRes.statusCode == HttpStatus.ok &&
          // The client decodes a compressed body; the copy would stay encoded.
          (encoding == null || encoding == 'identity') &&
          // A sign-in or interstitial page, not the game.
          !type.toLowerCase().startsWith('text/html') &&
          // A link download resuming this very part.
          !downloadPathReserved(saveTo!.path) &&
          // Claim in-process (no await between check and add): two simultaneous
          // downloads must not share one .part. A part left by a killed run
          // is not in the set, so it is truncated and reused.
          _partsInFlight.add(part.absolute.path)) {
        try {
          part.createSync(); // no folder -> plain proxying
          claimed = part.absolute.path;
        } on FileSystemException {
          _partsInFlight.remove(part.absolute.path);
        }
      }
      if (claimed == null) {
        await req.response.addStream(body.map((chunk) {
          sent += chunk.length;
          return chunk;
        }));
        await req.response.close();
        _logTransfer('proxy', '${target.host}/${p.basename(target.path)}', range, upstreamRes.statusCode, sent, started, active);
        return;
      }
      final sink = part!.openWrite(); // FileMode.write: truncates a stale part
      sink.done.catchError((_) {}); // disk errors surface from close() below
      var written = 0;
      var upstreamDone = false;
      try {
        await req.response.addStream(body.transform(StreamTransformer<List<int>, List<int>>.fromHandlers(
          handleData: (c, out) {
            sink.add(c);
            written += c.length;
            out.add(c);
          },
          handleDone: (out) {
            upstreamDone = true;
            out.close();
          },
        )));
        // Serve the client first: a local disk failure must not hang it.
        await req.response.close();
        _logTransfer('proxy', '${target.host}/${p.basename(target.path)}', range, upstreamRes.statusCode, written, started, active);
      } catch (_) {
        await sink.close().catchError((_) {});
        await part.delete().catchError((_) => part);
        rethrow;
      }
      try {
        await sink.close();
        final expected = upstreamRes.contentLength;
        // addStream returns quietly (dropping the upstream) when the client
        // has gone, so an unfinished upstream means an incomplete copy.
        if (!upstreamDone || (expected >= 0 && written != expected)) {
          await part.delete();
        } else {
          await part.rename(saveTo!.path);
        }
      } catch (_) {
        // The client already has its bytes; just drop the copy.
        await part.delete().catchError((_) => part);
      }
    } finally {
      if (claimed != null) _partsInFlight.remove(claimed);
      transfers.value--;
      client.close();
    }
  }

  static const _parallelMinBytes = 32 << 20;

  /// The byte span [res] carries when its server takes ranges: from its
  /// Content-Range on a 206, the whole length on a 200. Null otherwise.
  static (int, int)? rangedSpan(HttpClientResponse res) {
    if (res.headers.value(HttpHeaders.acceptRangesHeader) != 'bytes' && res.statusCode != HttpStatus.partialContent) return null;
    final encoding = res.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null && encoding != 'identity') return null;
    if (res.statusCode == HttpStatus.ok) return res.contentLength > 0 ? (0, res.contentLength - 1) : null;
    if (res.statusCode != HttpStatus.partialContent) return null;
    final m = RegExp(r'bytes (\d+)-(\d+)/').firstMatch(res.headers.value(HttpHeaders.contentRangeHeader) ?? '');
    return m == null ? null : (int.parse(m.group(1)!), int.parse(m.group(2)!));
  }

  /// Bytes [start]..[end] of [target], fetched in [blockSize] blocks over up to
  /// [connections] ranged requests at once and emitted in order. Holds at most
  /// [connections] blocks in memory; each block retries before failing.
  static Stream<List<int>> parallelRangeBody(HttpClient client, Uri target, Map<String, String> headers, int start, int end,
      {int connections = 8, int blockSize = 8 << 20}) async* {
    Future<Uint8List> fetch(int from, int to) async {
      for (var attempt = 1;; attempt++) {
        try {
          final r = await client.getUrl(target);
          headers.forEach(r.headers.set);
          r.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-$to');
          final res = await r.close();
          if (res.statusCode != HttpStatus.partialContent) {
            await res.drain<void>().catchError((_) {});
            throw HttpException('HTTP ${res.statusCode} for bytes=$from-$to');
          }
          final b = BytesBuilder(copy: false);
          await for (final c in res) {
            b.add(c);
          }
          if (b.length != to - from + 1) throw HttpException('short block ${b.length} for bytes=$from-$to');
          return b.takeBytes();
        } catch (e) {
          if (attempt >= 3) rethrow;
          await Future<void>.delayed(Duration(seconds: attempt * 2));
        }
      }
    }

    final queue = <Future<Uint8List>>[];
    var next = start;
    void fill() {
      while (queue.length < connections && next <= end) {
        final to = next + blockSize - 1 < end ? next + blockSize - 1 : end;
        queue.add(fetch(next, to)..ignore());
        next = to + 1;
      }
    }

    fill();
    while (queue.isNotEmpty) {
      final block = await queue.removeAt(0);
      fill();
      yield block;
    }
  }

  /// Big transfers get one line each: bytes, seconds and the active count show
  /// whether the PS4 is using one connection or several.
  static const _logThreshold = 8 * 1024 * 1024;

  static void _logTransfer(String kind, String name, String? range, int status, int bytes, DateTime started, int active) {
    final seconds = DateTime.now().difference(started).inMilliseconds / 1000;
    final mbps = seconds > 0 ? bytes * 8 / 1e6 / seconds : 0;
    debugPrint('$kind $name range=${range ?? '-'} status=$status '
        '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB in ${seconds.toStringAsFixed(1)}s '
        '(${mbps.toStringAsFixed(1)}Mbps) active=$active');
  }

  /// The IA spreads an item over several data nodes and some are far slower
  /// than others: one slow node turns a 20GB download into hours. A redirect
  /// to `dn710604.ca` measured ~100-150Mbps here while `dn801201.us` gave
  /// ~7Mbps. IA's node links are reusable (unlike the one-shot storage links
  /// [proxyUpstream] must not probe), so pick a fast node before streaming
  /// and cache it for the session.
  static const _probeBytes = 4 * 1024 * 1024;
  static final _fastNodes = <String, ({String url, DateTime at})>{};

  /// Resolves [original], probes each node a redirect hands out and returns
  /// the fastest. Falls back to [original] when none answers.
  static Future<Uri> pickFastNode(Uri original, Map<String, String> headers, HttpClient client,
      {int probeBytes = _probeBytes, Duration budget = const Duration(milliseconds: 1200), int attempts = 3}) async {
    final key = original.toString();
    final cached = _fastNodes[key];
    if (cached != null && DateTime.now().difference(cached.at) < const Duration(hours: 1)) {
      return Uri.parse(cached.url);
    }
    Uri? best;
    var bestMs = 1 << 62;
    for (var attempt = 0; attempt < attempts; attempt++) {
      final probed = await _probeNode(original, headers, client, probeBytes);
      if (probed != null && probed.ms < bestMs) {
        best = probed.node;
        bestMs = probed.ms;
        // Fast enough: don't burn more probe bytes.
        if (probed.ms <= budget.inMilliseconds) break;
      }
    }
    if (best == null) return original;
    _fastNodes[key] = (url: best.toString(), at: DateTime.now());
    debugPrint('node pick ${best.host} ${bestMs}ms for ${(probeBytes / 1048576).toStringAsFixed(1)}MB');
    return best;
  }

  static Future<({Uri node, int ms})?> _probeNode(Uri original, Map<String, String> headers, HttpClient client, int probeBytes) async {
    try {
      var target = original;
      HttpClientResponse res;
      for (var hop = 0;; hop++) {
        final request = await client.getUrl(target);
        request.followRedirects = false;
        headers.forEach(request.headers.set);
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${probeBytes - 1}');
        res = await request.close();
        final location = res.headers.value(HttpHeaders.locationHeader);
        if (!res.isRedirect || location == null || hop >= 5) break;
        await res.drain<void>().catchError((_) {});
        target = target.resolve(location);
      }
      if (res.statusCode >= 400) {
        await res.drain<void>();
        return null;
      }
      final started = DateTime.now();
      var got = 0;
      await for (final chunk in res) {
        got += chunk.length;
        if (got >= probeBytes) break;
      }
      // A node that answered almost nothing is no candidate.
      if (got < probeBytes ~/ 2) return null;
      return (node: target, ms: DateTime.now().difference(started).inMilliseconds);
    } catch (e) {
      debugPrint('node probe failed: $e');
      return null;
    }
  }

  /// `.part` files a [proxyUpstream] in this isolate is writing, across all servers.
  // ponytail: in-process claim; another process writing the same folder isn't
  // seen. A lock file would cover that if two app instances ever share one.
  static final _partsInFlight = <String>{};

  /// Local IPv4 addresses, home-LAN ones first (192.168.x is where a Switch
  /// usually sits; Tailscale/CGNAT 100.64-127.x and docker nets are demoted).
  static Future<List<String>> localAddresses() async {
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: false);
    final ips = [
      for (final i in interfaces)
        for (final a in i.addresses) a.address
    ];
    int rank(String ip) {
      if (ip.startsWith('192.168.')) return 0;
      if (ip.startsWith('172.')) return 1;
      if (ip.startsWith('10.') && !ip.startsWith('10.88.')) return 2;
      return 3; // Tailscale CGNAT, docker bridges, etc.
    }

    ips.sort((a, b) => rank(a).compareTo(rank(b)));
    return ips;
  }
}
