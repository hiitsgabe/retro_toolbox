import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:retro_toolbox/services/save_sync/gen.dart';
import 'package:retro_toolbox/services/save_sync/hub_backend.dart';
import 'package:retro_toolbox/services/save_sync/hub_config.dart';
import 'package:retro_toolbox/services/save_sync/path_guard.dart';

/// The place a hub was supposed to be holds nothing. A removed card, a folder
/// the owner moved, a document tree the system no longer honours: all of them
/// read as an empty listing, which is indistinguishable from a fresh hub.
/// Making one anyway would mint a second identity and orphan every base this
/// device has stored against the first, so the caller is told instead.
class HubMissing implements Exception {
  const HubMissing(this.place);

  /// The backend's id, so the message names the place that is not there.
  final String place;

  @override
  String toString() => 'No hub at $place any more. Point Save Sync at it again, or pick another place.';
}

class HubTooNew implements Exception {
  HubTooNew(this.format);

  final int format;

  @override
  String toString() => 'This hub was made by a newer Retro Toolbox (format $format); update the app.';
}

class PayloadCorrupt implements Exception {
  PayloadCorrupt(this.gen);

  final String gen;

  @override
  String toString() => 'The hub copy of $gen is damaged (hash mismatch).';
}

/// A recipe some device published to the hub.
class HubRecipe {
  const HubRecipe({required this.source, required this.device, required this.publishedAt, required this.recipe});

  final String source;
  final String device;
  final DateTime publishedAt;
  final Map<String, dynamic> recipe;
}

/// The append-only store: every file is written once by one device, except
/// `devices/<id>.json` (one writer) and `README.txt` (derived, last writer wins).
class Hub {
  Hub(this.backend);

  final HubBackend backend;

  static const format = 1;
  static final _genFile = RegExp(r'^(\d{8}T\d{6}Z-[a-z0-9-]{1,24}-[0-9a-f]{8})\.(json|zip)$');
  static final _recipeId = RegExp(r'^[a-z0-9][a-z0-9-]{1,63}$');
  static final _deviceFile = RegExp(r'^([a-z0-9-]{1,24})\.json$');

  /// Gen files are written once and never change, so their metadata is kept
  /// for the process, per place: the next refresh lists the folders again but
  /// downloads only gens it has not seen.
  static final _metaCaches = <String, Map<String, GenMeta>>{};

  Map<String, GenMeta> get _metaCache => _metaCaches[backend.id] ??= {};

  /// `<hub key>/<recipe id>/<sha>` of every recipe body this process has seen in a hub.
  static final _published = <String>{};

  String _instanceId = '';

  /// The random id in hub.json; '' for a hub written before ids existed.
  String get instanceId => _instanceId;

  /// Where bases are kept: a hub recreated at the same path is another hub.
  String get key => '${backend.id}#$instanceId';

  /// A unit key that is safe as one folder name.
  static bool isUnitKey(String key) => PathGuard.isSafeRelative(key) && !key.contains('/') && !key.startsWith('.');

  /// Reads the hub's identity, and with [create] makes one when the place is
  /// empty. Only the step where the owner picks the place passes true: every
  /// refresh after that must fail loudly on an empty listing rather than write
  /// a new hub over the absence of the old one.
  Future<void> open({required String deviceId, bool create = false, DateTime? now}) async {
    final top = await backend.list('');
    if (top.any((e) => e.name == 'hub.json' && !e.isDir)) {
      final j = jsonDecode(utf8.decode(await backend.read('hub.json')));
      final f = j is Map<String, dynamic> ? j['format'] : null;
      if (f is! int) throw const FormatException('hub.json has no format');
      if (f > format) throw HubTooNew(f);
      final id = (j as Map<String, dynamic>)['id'];
      _instanceId = id is String ? id : '';
      return;
    }
    // An empty listing alone is not proof: ask the place itself. A backend
    // that cannot be reached raises its own error here, so a dead sign-in
    // still reads as a dead sign-in and not as a hub that vanished.
    if (!create && !await backend.placeExists()) throw HubMissing(backend.id);
    final r = Random.secure();
    final id = [for (var i = 0; i < 2; i++) r.nextInt(1 << 32).toRadixString(16).padLeft(8, '0')].join();
    await backend.write(
      'hub.json',
      utf8.encode(jsonEncode({'format': format, 'id': id, 'createdBy': deviceId, 'createdAt': (now ?? DateTime.now()).toUtc().toIso8601String()})),
    );
    _instanceId = id;
  }

  Future<List<String>> units(String recipe) async => [
        for (final e in await backend.list('units/$recipe'))
          if (e.isDir && isUnitKey(e.name)) e.name,
      ];

  Future<List<GenMeta>> gens(String recipe, String unit) async => _gensIn(recipe, unit, await backend.list('units/$recipe/$unit'));

  Future<List<GenMeta>> _gensIn(String recipe, String unit, List<HubEntry> entries) async {
    final dir = 'units/$recipe/$unit';
    final out = <GenMeta>[];
    for (final e in entries) {
      final m = _genFile.firstMatch(e.name);
      if (e.isDir || m == null || m[2] != 'json') continue;
      final path = '$dir/${e.name}';
      var meta = _metaCache[path];
      if (meta == null) {
        final bytes = await backend.read(path);
        try {
          meta = GenMeta.fromJson(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
        } catch (_) {
          continue; // unreadable or from a newer format: not ours to use
        }
        if (meta.gen != m[1] || meta.recipe != recipe || meta.unit != unit) continue;
        _metaCache[path] = meta;
      }
      out.add(meta);
    }
    return out;
  }

  /// Zip first, then metadata: a gen exists only once both are there.
  Future<void> put(GenMeta meta, List<int> zip) async {
    final dir = 'units/${meta.recipe}/${meta.unit}';
    await backend.write('$dir/${meta.gen}.zip', zip);
    await backend.write('$dir/${meta.gen}.json', utf8.encode(jsonEncode(meta.toJson())));
    _metaCache['$dir/${meta.gen}.json'] = meta;
  }

  /// One file per device per unit: the save this device had just before it
  /// took somebody else's. Replaced every time, so there is exactly one, and
  /// kept deliberately OUTSIDE units/ — a backup is not a generation, and a
  /// generation is a head. Filed under the writing device, which is the same
  /// single-writer rule `devices/<id>.json` already follows, so no two devices
  /// ever write the same file.
  String _backupDir(String deviceId, String recipe, String unit) => 'backups/$deviceId/$recipe/$unit';

  Future<void> putBackup(GenMeta meta, List<int> zip, {required String deviceId}) async {
    final dir = _backupDir(deviceId, meta.recipe, meta.unit);
    await backend.write('$dir/save.zip', zip);
    await backend.write('$dir/save.json', utf8.encode(jsonEncode(meta.toJson())));
  }

  /// The one backup a device left, or null when it has none.
  Future<GenMeta?> backup(String deviceId, String recipe, String unit) async {
    try {
      final j = jsonDecode(utf8.decode(await backend.read('${_backupDir(deviceId, recipe, unit)}/save.json')));
      return j is Map<String, dynamic> ? GenMeta.fromJson(j) : null;
    } catch (_) {
      return null;
    }
  }

  Future<List<int>> backupPayload(String deviceId, String recipe, String unit) =>
      backend.read('${_backupDir(deviceId, recipe, unit)}/save.zip');

  /// Every device that left a backup of this unit, so a restore can be
  /// offered from another handheld's copy too.
  Future<List<String>> backupDevices(String recipe, String unit) async {
    final out = <String>[];
    for (final d in await backend.list('backups')) {
      if (!d.isDir) continue;
      if ((await backend.list(_backupDir(d.name, recipe, unit))).any((e) => e.name == 'save.json')) out.add(d.name);
    }
    return out;
  }

  Future<List<int>> payload(GenMeta g) async {
    final bytes = await backend.read('units/${g.recipe}/${g.unit}/${g.gen}.zip');
    if (sha256.convert(bytes).toString() != g.payloadSha256) throw PayloadCorrupt(g.gen);
    return bytes;
  }

  /// Deletes gens beyond the heads and the newest [keep] (metadata, then
  /// zip), and zips [deviceId] wrote that were left without metadata for
  /// over a day. Another device's zip may only be waiting for its metadata
  /// to sync. Returns how many gens and orphan zips were removed.
  Future<int> prune(String recipe, String unit, {required String deviceId, int keep = pruneKeep, DateTime? now}) async {
    final dir = 'units/$recipe/$unit';
    var removed = 0;
    final entries = await backend.list(dir);
    final pruned = <String>{};
    for (final g in pruneCandidates(await _gensIn(recipe, unit, entries), keep: keep)) {
      await backend.delete('$dir/${g.gen}.json');
      _metaCache.remove('$dir/${g.gen}.json');
      await backend.delete('$dir/${g.gen}.zip');
      pruned.add(g.gen);
      removed++;
    }
    final committed = {
      for (final e in entries)
        if (_genFile.firstMatch(e.name) case final m? when m[2] == 'json' && !pruned.contains(m[1])) m[1],
    };
    final cutoff = (now ?? DateTime.now()).toUtc().subtract(const Duration(hours: 24));
    for (final e in entries) {
      final m = _genFile.firstMatch(e.name);
      if (m == null || m[2] != 'zip' || committed.contains(m[1]) || pruned.contains(m[1])) continue;
      if (m[1]!.substring(17, m[1]!.length - 9) != deviceId) continue; // <stamp>-<device>-<sha8>
      final t = genTime(m[1]!);
      if (t != null && t.isBefore(cutoff)) {
        await backend.delete('$dir/${e.name}');
        removed++;
      }
    }
    return removed;
  }

  /// Publishes [recipe] unless a copy with the same content is already there. True when written.
  Future<bool> publishRecipe(Map<String, dynamic> recipe, {required String source, required String deviceId, DateTime? now}) async {
    final id = recipe['id'];
    if (id is! String || !_recipeId.hasMatch(id)) throw ArgumentError.value(id, 'recipe id');
    final sha = sha256.convert(utf8.encode(jsonEncode(recipe))).toString();
    final dir = 'recipes/$id';
    final seen = '$key/$id/$sha';
    if (_published.contains(seen)) return false;
    if ((await backend.list(dir)).any((e) => e.name.endsWith('-${sha.substring(0, 8)}.json'))) {
      _published.add(seen);
      return false;
    }
    final t = (now ?? DateTime.now()).toUtc();
    await backend.write(
      '$dir/${makeGenId(t, deviceId, sha)}.json',
      utf8.encode(jsonEncode({'source': source, 'device': deviceId, 'publishedAt': t.toIso8601String(), 'recipe': recipe})),
    );
    _published.add(seen);
    return true;
  }

  /// Every app the owner chose, folded from the files each device wrote.
  /// Unreadable files are skipped, the way [recipes] already skips them.
  Future<HubConfig> config() async {
    final files = <List<int>>[];
    for (final f in await backend.list('config')) {
      if (f.isDir || !_genFile.hasMatch(f.name)) continue;
      try {
        files.add(await backend.read('config/${f.name}'));
      } catch (_) {
        continue;
      }
    }
    return mergeConfigFiles(files);
  }

  /// Writes one new file holding only what this device changed. Nothing
  /// already in the hub is rewritten, so two devices changing different apps
  /// never collide. A change identical to one already written is skipped, the
  /// same guard [publishRecipe] uses.
  Future<bool> putConfig(Map<String, ConfigEntry> changed, {required String deviceId, DateTime? now}) async {
    if (changed.isEmpty) return false;
    final t = (now ?? DateTime.now()).toUtc();
    final bytes = encodeConfigFile(changed, deviceId: deviceId, writtenAt: t);
    final sha = sha256.convert(bytes).toString();
    if ((await backend.list('config')).any((e) => e.name.endsWith('-${sha.substring(0, 8)}.json'))) return false;
    await backend.write('config/${makeGenId(t, deviceId, sha)}.json', bytes);
    return true;
  }

  /// The newest readable published copy of each recipe id.
  Future<Map<String, HubRecipe>> recipes() async {
    final out = <String, HubRecipe>{};
    for (final d in await backend.list('recipes')) {
      if (!d.isDir || !_recipeId.hasMatch(d.name)) continue;
      final files = (await backend.list('recipes/${d.name}')).where((e) => !e.isDir && _genFile.hasMatch(e.name)).toList()
        ..sort((a, b) => b.name.compareTo(a.name));
      for (final f in files) {
        try {
          final j = jsonDecode(utf8.decode(await backend.read('recipes/${d.name}/${f.name}'))) as Map<String, dynamic>;
          final recipe = j['recipe'] as Map<String, dynamic>;
          if (recipe['id'] != d.name) continue;
          out[d.name] = HubRecipe(
            source: j['source'] as String,
            device: j['device'] as String,
            publishedAt: DateTime.parse(j['publishedAt'] as String),
            recipe: recipe,
          );
          break;
        } catch (_) {
          continue;
        }
      }
    }
    return out;
  }

  Future<void> writeDevice(String deviceId, Map<String, dynamic> report) => backend.write('devices/$deviceId.json', utf8.encode(jsonEncode(report)));

  /// Every readable device file, sorted by id.
  Future<List<Map<String, dynamic>>> devices() async {
    final out = <Map<String, dynamic>>[];
    for (final e in await backend.list('devices')) {
      if (e.isDir || !_deviceFile.hasMatch(e.name)) continue;
      try {
        final j = jsonDecode(utf8.decode(await backend.read('devices/${e.name}')));
        if (j is Map<String, dynamic>) out.add(j);
      } catch (_) {
        continue;
      }
    }
    return out..sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
  }

  Future<void> writeReadme(String text) => backend.write('README.txt', utf8.encode(text));
}
