import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:retro_toolbox/models/console_model.dart';
import 'package:retro_toolbox/models/game_addon_model.dart';
import 'package:retro_toolbox/models/game_details_model.dart';
import 'package:retro_toolbox/models/game_model.dart';
import 'package:retro_toolbox/utils/network.dart';
import 'package:retro_toolbox/utils/title_match.dart';
import 'package:retro_toolbox/utils/title_metadata_parser.dart';
import 'package:retro_toolbox/services/boxart_service.dart';

const _iaMetadataBase = 'https://archive.org/metadata/';
const _iaDownloadBase = 'https://archive.org/download/';

/// What installing a catalog did to the consoles already here. A console
/// whose definition changed, or that is gone, had its saved games thrown
/// away: they were read with the old URLs and the old regex.
class CatalogChange {
  const CatalogChange({this.added = const [], this.updated = const [], this.removed = const []});

  final List<String> added;
  final List<String> updated;
  final List<String> removed;

  /// True when the new catalog describes exactly what was already here.
  bool get isEmpty => added.isEmpty && updated.isEmpty && removed.isEmpty;

  /// How many consoles had to re-read their games.
  int get cachesCleared => updated.length + removed.length;

  /// One line for the user, in the order that matters to them.
  String get summary {
    if (isEmpty) return 'Catalog loaded — nothing changed.';
    final parts = [
      if (added.isNotEmpty) '${added.length} new',
      if (updated.isNotEmpty) '${updated.length} updated',
      if (removed.isNotEmpty) '${removed.length} removed',
    ];
    final cleared = cachesCleared == 0 ? '' : ' Saved games cleared, they reload on open.';
    return 'Catalog loaded — ${parts.join(', ')}.$cleared';
  }
}

class CatalogService {
  static final Map<String, Map<String, Console>> _consolesCache = {};

  static const _pageRetries = 3;

  /// The wait before a failed catalog page's first retry; each next retry
  /// waits one more of it.
  @visibleForTesting
  static Duration pageRetryDelay = const Duration(seconds: 2);
  final BoxartService _boxartService = BoxartService();

  Future<Map<String, Console>> getConsoles([String consolesFilePath = 'consoles.json']) async {
    if (_consolesCache.containsKey(consolesFilePath) && _consolesCache[consolesFilePath]!.isNotEmpty) {
      return _consolesCache[consolesFilePath]!;
    }

    String jsonStr = '';
    try {
      // Precedence: user-provided config (imported file / URL) → optional
      // bundled catalog (assets/catalog/, git-ignored) → none.
      final supportDir = await getApplicationSupportDirectory();
      final consolesFile = File(path.join(supportDir.path, 'config', consolesFilePath));
      if (await consolesFile.exists()) {
        jsonStr = await consolesFile.readAsString();
      } else {
        jsonStr = await rootBundle.loadString('assets/catalog/$consolesFilePath');
      }
    } catch (e) {
      debugPrint('No catalog source configured yet: $e');
      return {};
    }

    final consoles = _parseConsoles(jsonStr);

    if (consoles.isNotEmpty) {
      _consolesCache[consolesFilePath] = consoles;
    }

    return consoles;
  }

  /// Synchronous lookup from the in-memory consoles cache (populated on the
  /// first getConsoles call at startup). Null before that or for unknown ids.
  static Console? consoleByIdSync(String? id) {
    if (id == null) return null;
    for (final consoles in _consolesCache.values) {
      final console = consoles[id];
      if (console != null) return console;
    }
    return null;
  }

  /// Every console of the in-memory cache, by id, as [consoleByIdSync] finds
  /// them. Empty before the first getConsoles call.
  static Map<String, Console> consolesSync() => {for (final consoles in _consolesCache.values) ...consoles};

  static String _nameToId(String name) {
    return name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_').replaceAll(RegExp(r'^_+|_+$'), '');
  }

  /// Public slug used to key a console in the catalog (derived from its name).
  static String consoleId(String name) => _nameToId(name);

  /// Extracts an archive.org item id from a bare id or a full item/details URL.
  /// Returns null if [input] isn't a plausible id or archive.org URL.
  static String? parseIaItemId(String input) {
    final s = input.trim();
    if (s.isEmpty) return null;
    if (!s.contains('/') && !s.startsWith('http')) {
      return RegExp(r'^[\w\-.]+$').hasMatch(s) ? s : null;
    }
    return RegExp(r'archive\.org/(?:download|details)/([^/]+)').firstMatch(s)?.group(1);
  }

  static Map<String, Console> _parseConsoles(String jsonStr) {
    final decoded = jsonDecode(jsonStr);
    final consoles = <String, Console>{};
    if (decoded is List) {
      // PyGame-compatible array format: each item is a system object with a "name".
      // Entries with "list_systems: true" are discovery endpoints — skip them here.
      for (final item in decoded) {
        if (item is! Map<String, dynamic>) continue;
        if (item['list_systems'] == true) continue;
        final name = item['name'] as String? ?? '';
        if (name.isEmpty) continue;
        final id = _nameToId(name);
        consoles[id] = Console.fromJson({'id': id, ...item});
      }
    } else if (decoded is Map<String, dynamic>) {
      // Legacy map format: top-level keys are console IDs.
      decoded.forEach((key, value) {
        consoles[key] = Console.fromJson({'id': key, ...Map<String, dynamic>.from(value)});
      });
    }
    return consoles;
  }

  Future<File> _userConsolesFile([String consolesFilePath = 'consoles.json']) async {
    final supportDir = await getApplicationSupportDirectory();
    return File(path.join(supportDir.path, 'config', consolesFilePath));
  }

  /// Validates [jsonStr] parses into at least one console and saves it as the
  /// active catalog source. Throws on invalid content.
  ///
  /// A saved catalog belongs to the console definition it was read with, so
  /// every console whose definition changed — and every console that is gone
  /// — loses its saved games here. Without that, a new source lands and the
  /// app goes on showing the old games as if nothing had happened.
  Future<CatalogChange> setCatalogFromJson(String jsonStr) async {
    final next = _parseConsoles(jsonStr);
    if (next.isEmpty) {
      throw const FormatException('No consoles found in the provided catalog.');
    }
    final previous = await getConsoles();
    final change = _diff(previous, next);

    final file = await _userConsolesFile();
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonStr);
    _consolesCache.clear();

    for (final id in [...change.updated, ...change.removed]) {
      await _dropCacheFor(previous[id]!);
    }
    return change;
  }

  /// Consoles added, consoles whose definition is no longer the same, and
  /// consoles that are gone. Compared on the whole definition, so a changed
  /// URL, regex or format counts, and a reordered catalog does not.
  static CatalogChange _diff(Map<String, Console> previous, Map<String, Console> next) {
    String shape(Console c) => jsonEncode(c.toJson());
    return CatalogChange(
      added: [for (final id in next.keys) if (!previous.containsKey(id)) id],
      removed: [for (final id in previous.keys) if (!next.containsKey(id)) id],
      updated: [
        for (final id in next.keys)
          if (previous.containsKey(id) && shape(previous[id]!) != shape(next[id]!)) id,
      ],
    );
  }

  /// Throws away what was saved for [console]: its games, and the box art
  /// listing they were matched against.
  Future<void> _dropCacheFor(Console console) async {
    try {
      final cacheFile = await _getCacheFile(console.cacheFile);
      if (await cacheFile.exists()) await cacheFile.delete();
      if (console.boxarts != null) await BoxartService.clearListingCache(console.boxarts!);
    } catch (e) {
      debugPrint('Could not clear the saved catalog for ${console.id}: $e');
    }
  }

  /// Fetches a catalog from [url] and installs it. Throws on network/format error.
  Future<CatalogChange> setCatalogFromUrl(String url) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 30);
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode} fetching catalog');
      }
      final body = await response.transform(utf8.decoder).join();
      return await setCatalogFromJson(body);
    } finally {
      client.close();
    }
  }

  /// Appends [consoleObj] to a raw catalog JSON string, preserving its shape
  /// (PyGame array or legacy id-keyed map) and any existing entries such as
  /// list_systems discovery endpoints. Null/blank input yields a fresh array.
  /// Throws [StateError] if a console with [id] already exists.
  static String appendConsoleToRaw(String? rawJson, String id, Map<String, dynamic> consoleObj) {
    final trimmed = rawJson?.trim() ?? '';
    final obj = Map<String, dynamic>.from(consoleObj)..remove('id');

    if (trimmed.isEmpty) return jsonEncode([obj]);

    final decoded = jsonDecode(trimmed);
    if (decoded is List) {
      for (final item in decoded) {
        if (item is Map && _nameToId(item['name'] as String? ?? '') == id) {
          throw StateError('A console with id "$id" already exists.');
        }
      }
      return jsonEncode([...decoded, obj]);
    }
    if (decoded is Map<String, dynamic>) {
      if (decoded.containsKey(id)) {
        throw StateError('A console with id "$id" already exists.');
      }
      return jsonEncode({...decoded, id: obj});
    }
    throw const FormatException('Unrecognized catalog JSON shape.');
  }

  /// Appends a single [console] to the user catalog (creating it from the
  /// bundled asset if needed), marks it as added, and clears caches.
  Future<void> addConsole(Console console) async {
    final file = await _userConsolesFile();
    String? raw;
    if (await file.exists()) {
      raw = await file.readAsString();
    } else {
      try {
        raw = await rootBundle.loadString('assets/catalog/consoles.json');
      } catch (_) {
        raw = null;
      }
    }
    final id = _nameToId(console.name);
    final merged = appendConsoleToRaw(raw, id, {...console.toJson(), 'added': true});
    await file.parent.create(recursive: true);
    await file.writeAsString(merged);
    _consolesCache.clear();
  }

  /// Removes the user catalog, reverting to the bundled example (if any).
  /// The saved games go with it: they were read with the catalog being removed.
  Future<void> resetCatalog() async {
    for (final console in (await getConsoles()).values) {
      await _dropCacheFor(console);
    }
    final file = await _userConsolesFile();
    if (await file.exists()) await file.delete();
    _consolesCache.clear();
  }

  Future<bool> hasUserCatalog() async => (await _userConsolesFile()).exists();

  Future<List<Game>> loadCatalog(String consoleId,
      {String? iaAccessKey, String? iaSecretKey, String? authToken, void Function(int done, int total)? onProgress, void Function(String status)? onStatus}) async {
    final consoles = await getConsoles();

    if (!consoles.containsKey(consoleId)) {
      debugPrint("Console with id '$consoleId' not found");
      return [];
    }

    Console console = consoles[consoleId]!;

    final cacheFile = await _getCacheFile(console.cacheFile);
    if (await cacheFile.exists()) {
      try {
        onStatus?.call('Loading saved catalog');
        final jsonStr = await cacheFile.readAsString();
        final List<Map<String, dynamic>> jsonList = await compute(_decodeGamesIsolate, jsonStr);
        final cachedResult = jsonList.map((json) => Game.fromJson(json)).toList();
        if (cachedResult.isNotEmpty && cachedResult.first.metadata != null) {
          final hasBoxarts = cachedResult.any((game) => game.details?.boxart != null);
          if (!hasBoxarts && console.boxarts != null) {
            await _status(onStatus, 'Matching box art');
            final enrichedResult = await _boxartService.mutateGamesWithBoxarts(cachedResult, console);
            // The same list back means no art was added (matching failed or no
            // listing): the saved catalog is already that, keep it as is.
            if (!identical(enrichedResult, cachedResult)) {
              await _status(onStatus, 'Saving catalog');
              await cacheFile.writeAsString(await compute(_encodeGamesIsolate, enrichedResult));
            }
            return enrichedResult;
          }
          return cachedResult;
        }
      } catch (e) {
        debugPrint('Error reading cache: $e');
        await cacheFile.delete();
      }
    }

    return _fetchCatalog(console, iaAccessKey: iaAccessKey, iaSecretKey: iaSecretKey, authToken: authToken, onProgress: onProgress, onStatus: onStatus);
  }

  Future<List<Game>> _fetchCatalog(Console console,
      {String? iaAccessKey, String? iaSecretKey, String? authToken, void Function(int done, int total)? onProgress, void Function(String status)? onStatus}) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 30);

    List<Game> catalog = [];
    final sw = Stopwatch()..start();

    try {
      final total = console.urls.length;
      var done = 0;
      Object? firstError;
      var pagesFailed = false;
      onProgress?.call(0, total);
      // Pages load in parallel; one that fails is retried on its own
      // ([_pageRetries] times, waiting longer each time) before it is given up.
      Future<List<Game>> page(String url) async {
        for (var attempt = 0;; attempt++) {
          try {
            return await _fetchFromUrl(client, url, console, iaAccessKey: iaAccessKey, iaSecretKey: iaSecretKey, authToken: authToken);
          } catch (e) {
            debugPrint('Catalog ${console.id}: page $url failed (attempt ${attempt + 1}): $e');
            if (attempt == _pageRetries) rethrow;
            await Future<void>.delayed(pageRetryDelay * (attempt + 1));
          }
        }
      }

      final results = await Future.wait(
        console.urls.map((url) => page(url).then((games) {
              onProgress?.call(++done, total);
              return games;
            }).catchError((Object e) {
              // Keep partial results when only some pages fail; surface the
              // error only when every page failed (e.g. auth required).
              firstError ??= e;
              pagesFailed = true;
              onProgress?.call(++done, total);
              return <Game>[];
            })),
      );
      if (firstError != null && results.every((r) => r.isEmpty)) {
        throw firstError!;
      }

      debugPrint('Catalog ${console.id}: ${console.urls.length} pages in ${sw.elapsedMilliseconds} ms');
      // Merge all results, sort alphabetically by title.
      catalog = results.expand((games) => games).toList();
      await _status(onStatus, 'Sorting ${catalog.length} games');
      catalog.sort((a, b) => a.title.compareTo(b.title));

      if (console.releaseDates.isNotEmpty) {
        await _status(onStatus, 'Matching release dates');
        catalog = await _withReleaseDates(client, catalog, console.releaseDates);
      }

      await _status(onStatus, 'Matching box art');
      final boxartStart = sw.elapsedMilliseconds;
      catalog = await _boxartService.mutateGamesWithBoxarts(catalog, console);
      debugPrint('Catalog ${console.id}: box art in ${sw.elapsedMilliseconds - boxartStart} ms');
      // An empty list, or one missing a page that failed, would be cached as
      // the catalog and hide the failure until the user clears the cache.
      if (catalog.isNotEmpty && !pagesFailed) {
        await _status(onStatus, 'Saving catalog');
        final cacheFile = await _getCacheFile(console.cacheFile);
        await cacheFile.writeAsString(await compute(_encodeGamesIsolate, catalog));
      }
      debugPrint('Catalog ${console.id}: ${catalog.length} games, ${sw.elapsedMilliseconds} ms total');
    } catch (e) {
      debugPrint('Error fetching catalog: $e');
      rethrow;
    } finally {
      client.close();
    }

    return catalog;
  }

  /// Dates [games] from the release_dates DAT files. A DAT that fails to load
  /// is skipped; a date the listing itself gave is kept.
  Future<List<Game>> _withReleaseDates(HttpClient client, List<Game> games, List<String> urls) async {
    final bodies = await Future.wait(urls.map((url) async {
      try {
        final response = await (await client.getUrl(Uri.parse(url))).close();
        if (response.statusCode != 200) {
          debugPrint('Failed to fetch release dates: ${response.statusCode}');
          return '';
        }
        return await response.transform(utf8.decoder).join();
      } catch (e) {
        debugPrint('Failed to fetch release dates: $e');
        return '';
      }
    }));
    final dates = await compute(parseDatReleaseDates, bodies);
    return matchReleaseDates(games, dates);
  }

  /// Reports a status, then yields a frame so it is painted before the next
  /// synchronous chunk of work blocks the UI isolate (slow handheld CPUs).
  Future<void> _status(void Function(String status)? onStatus, String status) async {
    if (onStatus == null) return;
    onStatus(status);
    await Future<void>.delayed(const Duration(milliseconds: 16));
  }

  Future<List<Game>> _fetchFromUrl(HttpClient client, String url, Console console, {String? iaAccessKey, String? iaSecretKey, String? authToken}) async {
    if (_isArchiveOrgUrl(url)) {
      return _fetchFromUrlIA(client, url, console, iaAccessKey: iaAccessKey, iaSecretKey: iaSecretKey);
    }

    final request = await client.getUrl(Uri.parse(url));
    final headers = buildDownloadHeaders(url, buildConsoleAuthHeaders(console.auth, tokenOverride: authToken));
    headers.forEach(request.headers.set);

    final response = await request.close();
    if (response.statusCode != 200) {
      throw Exception('HTTP ${response.statusCode}: Failed to fetch catalog from $url');
    }

    final body = await response.transform(utf8.decoder).join();
    // Auto-detect a JSON listing (e.g. from Retro Tools Server) vs HTML. A
    // console's own regex always wins: some sources are JSON read by regex.
    final trimmed = body.trimLeft();
    final parsed = console.regex == null && (trimmed.startsWith('[') || trimmed.startsWith('{'))
        ? _parseJsonListing(body, console, url)
        : await compute(_parseHtmlIsolate, [body, console.toJson(), url]);
    return parsed.map((entry) => Game.fromJson(entry)).toList();
  }

  Future<List<Game>> _fetchFromUrlIA(HttpClient client, String url, Console console, {String? iaAccessKey, String? iaSecretKey}) async {
    final itemId = _extractIAItemId(url);
    if (itemId == null) return [];

    final request = await client.getUrl(Uri.parse('$_iaMetadataBase$itemId'));

    // User-saved credentials take precedence over per-system auth config.
    final resolvedKey = iaAccessKey ?? (console.auth?['type'] == 'ia_s3' ? console.auth!['access_key'] as String? : null);
    final resolvedSecret = iaSecretKey ?? (console.auth?['type'] == 'ia_s3' ? console.auth!['secret_key'] as String? : null);
    if (resolvedKey != null && resolvedKey.isNotEmpty && resolvedSecret != null && resolvedSecret.isNotEmpty) {
      request.headers.set('Authorization', 'LOW $resolvedKey:$resolvedSecret');
    }

    final response = await request.close();
    if (response.statusCode != 200) {
      throw Exception('HTTP ${response.statusCode}: IA metadata fetch failed for $itemId');
    }

    final body = await response.transform(utf8.decoder).join();
    final parsed = await compute(_parseIAMetadataIsolate, [body, console.toJson(), itemId]);
    debugPrint('IA $itemId: body=${body.length}b parsed=${parsed.length} decompress=${console.decompress.name} fmts=${console.originalFormat}');
    return parsed.map((entry) => Game.fromJson(entry)).toList();
  }

  static bool _isArchiveOrgUrl(String url) => url.contains('archive.org/download/');

  static String? _extractIAItemId(String url) {
    final match = RegExp(r'archive\.org/download/([^/]+)').firstMatch(url);
    return match?.group(1);
  }

  Future<File> _getCacheFile(String cacheFile) async {
    final dir = await getApplicationCacheDirectory();
    final cachedFilePath = '${dir.path}/$cacheFile';
    return File(cachedFilePath);
  }

  Future<void> clearCatalogCache([String? consoleId]) async {
    try {
      final consoles = await getConsoles();
      if (consoleId != null) {
        if (consoles.containsKey(consoleId)) {
          // Users clear the cache when art or games are missing: the box art
          // listing is re-read along with the games.
          await _dropCacheFor(consoles[consoleId]!);
        }
      } else {
        final consoles = await getConsoles();
        for (final consoleId in consoles.keys) {
          await clearCatalogCache(consoleId);
        }
        await BoxartService.clearAllListingCaches();
      }
    } catch (e) {
      debugPrint('Error clearing catalog cache: $e');
    }
  }
}

// Top-level isolate functions — cannot be instance methods.

/// The console map's original_format (it arrives as Console.toJson()), lower-cased.
List<String> _originalFormats(Map<String, dynamic> console) =>
    [for (final f in (console['original_format'] as List?) ?? const []) (f as String).toLowerCase()];

List<Map<String, dynamic>> _parseIAMetadataIsolate(List<dynamic> args) {
  final body = args[0] as String;
  final console = args[1] as Map<String, dynamic>;
  final itemId = args[2] as String;

  final data = jsonDecode(body) as Map<String, dynamic>;
  final rawFiles = data['files'] as List<dynamic>? ?? [];

  final fileFormats = _originalFormats(console);

  final out = <Map<String, dynamic>>[];

  for (final f in rawFiles) {
    final file = f as Map<String, dynamic>;
    final name = file['name'] as String? ?? '';
    if (name.isEmpty) continue;

    // Skip derivative files (thumbnails, metadata, etc.)
    if (file['source'] == 'derivative') continue;

    // List only what the server delivers (original_format).
    final ext = name.contains('.') ? '.${name.split('.').last.toLowerCase()}' : '';
    if (fileFormats.isNotEmpty && !fileFormats.contains(ext)) continue;

    final sizeRaw = file['size'];
    final size = int.tryParse(sizeRaw?.toString() ?? '') ?? 0;
    final downloadUrl = '$_iaDownloadBase$itemId/${Uri.encodeComponent(name)}';
    // Items may nest files in subdirectories — the title is the basename.
    final title = name.split('/').last;
    final metadata = TitleMetadataParser.parseRomTitle(title).toJson();

    out.add({
      'title': title,
      'url': downloadUrl,
      'size': size,
      'consoleId': console['id'],
      'metadata': metadata,
    });
  }

  return out;
}

/// Parses a JSON listing (e.g. from Retro Tools Server): a top-level array, or
/// an object whose [list_json_file_location] key holds the array. Each item is
/// an object with a name ([list_item_id]) and optional size. Download URLs are
/// [baseUrl] + the encoded name, matching the HTML path.
List<Map<String, dynamic>> _parseJsonListing(String body, Console console, String baseUrl) {
  final decoded = jsonDecode(body);
  final List list;
  if (decoded is List) {
    list = decoded;
  } else if (decoded is Map<String, dynamic>) {
    final key = console.listJsonFileLocation;
    list = (decoded[key] is List) ? decoded[key] as List : const [];
  } else {
    return [];
  }

  final nameKey = console.listItemId;
  final fileFormats = console.originalFormat?.map((e) => e.toLowerCase()).toList() ?? const [];
  final ignoreExtFilter = console.ignoreExtensionFiltering;

  final out = <Map<String, dynamic>>[];
  for (final item in list) {
    if (item is! Map) continue;
    final name = (item[nameKey] ?? item['name'])?.toString() ?? '';
    if (name.isEmpty) continue;
    final lower = name.toLowerCase();
    if (!ignoreExtFilter && fileFormats.isNotEmpty && !fileFormats.any((ext) => lower.endsWith(ext))) continue;
    final title = name.split('/').last;
    out.add({
      'title': title,
      'url': '$baseUrl${Uri.encodeComponent(name)}',
      'size': int.tryParse(item['size']?.toString() ?? '') ?? 0,
      'consoleId': console.id,
      'metadata': TitleMetadataParser.parseRomTitle(title).toJson(),
    });
  }
  return out;
}

/// [_parseHtmlIsolate] for tests: [console] is a Console.toJson map.
@visibleForTesting
List<Map<String, dynamic>> parseRegexListing(String body, Map<String, dynamic> console, String baseUrl) =>
    _parseHtmlIsolate([body, console, baseUrl]);

List<Map<String, dynamic>> _parseHtmlIsolate(List<dynamic> args) {
  final html = args[0] as String;
  final console = args[1] as Map<String, dynamic>;
  // args[2] is the specific URL being fetched, used as the base for relative hrefs.
  final String baseUrl;
  if (args.length > 2 && args[2] is String) {
    baseUrl = args[2] as String;
  } else {
    final rawUrl = console['url'];
    baseUrl = rawUrl is List ? rawUrl.first as String : rawUrl as String;
  }

  final downloadUrlTemplate = console['download_url'] as String?;
  final ignoreExtFilter = console['ignore_extension_filtering'] as bool? ?? false;
  final fileFormats = _originalFormats(console);

  final regExp = RegExp(
    // Configs use Python-flavor named groups ((?P<name>...)); Dart wants (?<name>...).
    ((console['regex'] as String?) ?? Console.fromJson(console).defaultRegex).replaceAll('(?P<', '(?<'),
    multiLine: true,
    dotAll: true,
  );
  final matches = regExp.allMatches(html).toList();
  RegExp? addonExp(String key) {
    final source = console[key] as String?;
    return source == null ? null : RegExp(source.replaceAll('(?P<', '(?<'), multiLine: true, dotAll: true);
  }

  final firstFormat = fileFormats.isEmpty ? '' : fileFormats.first;
  final addonKeys = [
    (AddonKind.update, 'updates', addonExp('update_regex'), console['update_download_url'] as String?, console['update_format'] as String? ?? firstFormat),
    (AddonKind.dlc, 'dlcs', addonExp('dlc_regex'), console['dlc_download_url'] as String?, firstFormat),
    (AddonKind.mod, 'mods', addonExp('mod_regex'), console['mod_download_url'] as String?, firstFormat),
  ];
  final out = <Map<String, dynamic>>[];

  for (final (i, match) in matches.indexed) {
    // Resolve the download URL — prefer id+template, fall back to href.
    String? fullUrl;
    final idGroup = _tryNamedGroup(match, 'id');
    final hrefGroup = _tryNamedGroup(match, 'href');

    if (idGroup != null && downloadUrlTemplate != null) {
      fullUrl = downloadUrlTemplate.replaceAll('<id>', idGroup);
    } else if (hrefGroup != null) {
      fullUrl = hrefGroup.startsWith('http') ? hrefGroup : '$baseUrl$hrefGroup';
    }

    if (fullUrl == null) continue;

    // Resolve the display title.
    final text = _tryNamedGroup(match, 'text');
    final titleRaw = _tryNamedGroup(match, 'title');
    String title = text ?? titleRaw ?? hrefGroup ?? idGroup ?? fullUrl;
    if (title == '.' || title == '..') continue;

    // Template-based downloads (id + download_url) have no filename in the URL;
    // give the title the console's extension so filenames/ids derive cleanly.
    if (idGroup != null && downloadUrlTemplate != null && fileFormats.isNotEmpty) {
      final lower = title.toLowerCase();
      if (!fileFormats.any((ext) => lower.endsWith(ext))) {
        title = '$title${fileFormats.first}';
      }
    }

    // List only what the server delivers (skip when ignore_extension_filtering is set).
    final lowerTitle = title.toLowerCase();
    if (!ignoreExtFilter && fileFormats.isNotEmpty && !fileFormats.any((ext) => lowerTitle.endsWith(ext))) continue;

    final sizeStr = _tryNamedGroup(match, 'size') ?? _tryNamedGroup(match, 'basesize');
    final size = sizeStr != null ? _parseSizeBytesIsolate(sizeStr) : 0;

    final metadata = TitleMetadataParser.parseRomTitle(title).toJson();
    // Some configs capture a banner_url group — use it as the
    // boxart, resolving relative paths against the catalog host.
    final banner = _tryNamedGroup(match, 'banner_url');
    final details = {
      if (banner != null && banner.isNotEmpty) 'boxart': Uri.parse(baseUrl).resolve(banner).toString(),
      'releaseDate': _parseReleaseDate(_tryNamedGroup(match, 'date')),
      'popularity': int.tryParse(_tryNamedGroup(match, 'popularity') ?? ''),
    }..removeWhere((_, v) => v == null);
    // A game's addons are in its part of the feed: from its match to the
    // next game's.
    final block = html.substring(match.start, i + 1 < matches.length ? matches[i + 1].start : html.length);
    final addons = {
      for (final (kind, key, exp, urlTemplate, format) in addonKeys)
        if (exp != null)
          key: _addonsIn(block, exp,
              kind: kind, gameId: idGroup, urlTemplate: urlTemplate, stem: _stem(title, fileFormats), format: format, baseUrl: baseUrl),
    }..removeWhere((_, v) => v.isEmpty);
    out.add({
      'title': title,
      'url': fullUrl,
      'size': size,
      'consoleId': console['id'],
      'metadata': metadata,
      if (details.isNotEmpty) 'details': details,
      ...addons,
    });
  }

  return out;
}

/// Named group lookup that returns null instead of throwing when the group
/// doesn't exist in the pattern.
String? _tryNamedGroup(RegExpMatch match, String name) {
  try {
    return match.namedGroup(name);
  } catch (_) {
    return null;
  }
}

/// [title] without the format the listing appended to it.
String _stem(String title, List<String> formats) {
  final lower = title.toLowerCase();
  for (final f in formats) {
    if (f.isNotEmpty && lower.endsWith(f.toLowerCase())) return title.substring(0, title.length - f.length);
  }
  return title;
}

/// Every match of [exp] in [block] as a [kind] addon map (GameAddon.toJson).
List<Map<String, dynamic>> _addonsIn(
  String block,
  RegExp exp, {
  required AddonKind kind,
  required String? gameId,
  required String? urlTemplate,
  required String stem,
  required String format,
  required String baseUrl,
}) {
  final out = <Map<String, dynamic>>[];
  for (final m in exp.allMatches(block)) {
    final rawName = _tryNamedGroup(m, 'name');
    final name = rawName == null || rawName.isEmpty ? null : _jsonUnescape(rawName);
    final label = _tryNamedGroup(m, 'label') ?? name?.replaceFirst(RegExp(r'\.[A-Za-z0-9]{1,5}$'), '') ?? '';
    final href = _tryNamedGroup(m, 'url');
    final id = _tryNamedGroup(m, 'id') ?? gameId;
    final url = href != null && href.isNotEmpty
        ? (href.startsWith('http') ? href : Uri.parse(baseUrl).resolve(href).toString())
        // A template that wants the game's id has no link for a game without one.
        : (urlTemplate != null && id != null && (gameId != null || !urlTemplate.contains('<game_id>'))
            ? urlTemplate.replaceAll('<id>', id).replaceAll('<game_id>', gameId ?? '')
            : null);
    if (url == null) continue;
    final size = _tryNamedGroup(m, 'size');
    out.add(GameAddon(
      kind: kind,
      label: label,
      size: size == null ? 0 : _parseSizeBytesIsolate(size),
      url: url,
      fileName: name != null ? name.replaceAll(_unsafeInFileName, '_') : '$stem [${label.isEmpty ? kind.name : label}]$format',
    ).toJson());
  }
  return out;
}

final _unsafeInFileName = RegExp(r'[/\\:*?"<>|\x00-\x1f]');

/// [raw] as captured from a JSON feed: `\"`, `\\` and `\uXXXX` decoded.
String _jsonUnescape(String raw) {
  try {
    return jsonDecode('"$raw"') as String;
  } catch (_) {
    return raw;
  }
}

/// A date group's digits as yyyymmdd: 8 digits as is, yyyymm and yyyy padded
/// with 00 for the unknown parts; anything else is no date.
int? _parseReleaseDate(String? raw) {
  final digits = raw?.replaceAll(RegExp(r'\D'), '') ?? '';
  final n = int.tryParse(digits);
  if (n == null) return null;
  return switch (digits.length) { 8 => n, 6 => n * 100, 4 => n * 10000, _ => null };
}

final _datGame = RegExp(r'^\s*game\s*\((.*?)^\s*\)', multiLine: true, dotAll: true);
final _datName = RegExp(r'^\s*(?:name|comment)\s+"([^"]+)"', multiLine: true);
final _extension = RegExp(r'\.[^.\s()\[\]]+$');

int? _datField(String block, String key) =>
    int.tryParse(RegExp('^\\s*$key\\s+"?(\\d+)(?=["\\s]|\$)', multiLine: true).firstMatch(block)?.group(1) ?? '');

/// Release dates (yyyymmdd) by game name from clrmamepro-format DAT [bodies].
/// Each `game ( ... )` block's name and comment both key it; releaseyear,
/// releasemonth and releaseday may each come from a different file, merged
/// per name. A name with no year gets no date.
Map<String, int> parseDatReleaseDates(List<String> bodies) {
  final parts = <String, List<int?>>{}; // name -> [year, month, day]
  for (final body in bodies) {
    for (final game in _datGame.allMatches(body)) {
      final block = game.group(1)!;
      final fields = [_datField(block, 'releaseyear'), _datField(block, 'releasemonth'), _datField(block, 'releaseday')];
      if (fields.every((f) => f == null)) continue;
      for (final name in _datName.allMatches(block)) {
        final merged = parts.putIfAbsent(name.group(1)!, () => [null, null, null]);
        for (var i = 0; i < 3; i++) {
          merged[i] ??= fields[i];
        }
      }
    }
  }
  return {
    for (final MapEntry(key: name, value: [year, month, day]) in parts.entries)
      if (year != null) name: year * 10000 + (month ?? 0) * 100 + (day ?? 0),
  };
}

/// Sets each game's release date from [dates] (by DAT name): the title without
/// its extension must equal a name, else their normalized forms must. Games
/// already dated keep their date.
List<Game> matchReleaseDates(List<Game> games, Map<String, int> dates) {
  if (dates.isEmpty) return games;
  final normalized = <String, int>{};
  dates.forEach((name, date) => normalized.putIfAbsent(normalizeTitle(name), () => date));
  return [
    for (final g in games)
      if (g.details?.releaseDate != null)
        g
      else
        switch (dates[g.title.replaceFirst(_extension, '')] ?? normalized[normalizeTitle(g.title.replaceFirst(_extension, ''))]) {
          null => g,
          final date => g.copyWith(details: (g.details ?? const GameDetails()).copyWith(releaseDate: date)),
        },
  ];
}

int _parseSizeBytesIsolate(String sizeStr) {
  try {
    final trimmed = sizeStr.trim();
    if (trimmed.isEmpty) return 0;
    final match = RegExp(r'^(\d+(?:\.\d+)?)\s*([a-zA-Z]*)$').firstMatch(trimmed);
    if (match == null) return 0;
    final numVal = double.tryParse(match.group(1)!) ?? 0.0;
    final unit = match.group(2)!;
    switch (unit.toLowerCase()) {
      case 'k':
      case 'kb':
      case 'kib':
        return (numVal * 1024).round();
      case 'm':
      case 'mb':
      case 'mib':
        return (numVal * 1024 * 1024).round();
      case 'g':
      case 'gb':
      case 'gib':
        return (numVal * 1024 * 1024 * 1024).round();
      default:
        return numVal.round();
    }
  } catch (_) {
    return 0;
  }
}

List<Map<String, dynamic>> _decodeGamesIsolate(String jsonStr) {
  final list = jsonDecode(jsonStr) as List<dynamic>;
  return list.whereType<Map<String, dynamic>>().toList();
}

String _encodeGamesIsolate(List<Game> games) => jsonEncode(games.map((g) => g.toJson()).toList());
