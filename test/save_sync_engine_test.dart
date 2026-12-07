import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:retro_toolbox/providers/save_sync_provider.dart';
import 'package:retro_toolbox/services/save_sync/binding.dart';
import 'package:retro_toolbox/services/save_sync/engine.dart';
import 'package:retro_toolbox/services/save_sync/game_fs.dart';
import 'package:retro_toolbox/services/save_sync/hub.dart';
import 'package:retro_toolbox/services/save_sync/hub_backend.dart';
import 'package:retro_toolbox/services/save_sync/privileged_shell.dart';
import 'package:retro_toolbox/services/save_sync/recipe.dart';
import 'package:retro_toolbox/services/save_sync/sync_planner.dart';
import 'package:retro_toolbox/services/save_sync/sync_state.dart';

import 'save_sync_support.dart';

const seaOfStarsPkg = 'com.playdigious.seaofstars';

/// Counts the folders listed, to show what a push costs in round trips.
class ListCountingBackend implements HubBackend {
  ListCountingBackend(this.inner);

  final HubBackend inner;
  final lists = <String>[];

  @override
  String get id => inner.id;

  @override
  Future<bool> placeExists() => inner.placeExists();

  @override
  Future<List<HubEntry>> list(String dir) {
    lists.add(dir);
    return inner.list(dir);
  }

  @override
  Future<List<int>> read(String path) => inner.read(path);

  @override
  Future<void> write(String path, List<int> bytes) => inner.write(path, bytes);

  @override
  Future<void> delete(String path) => inner.delete(path);
}

/// Passes every command to [inner] except a `test` probe of a path under
/// [dead], which gets no answer, the way a dropped Shizuku bridge fails.
class DeadProbeShell implements PrivilegedShell {
  DeadProbeShell(this.inner, this.dead);

  final PrivilegedShell inner;
  final String dead;

  @override
  Privilege get privilege => inner.privilege;

  @override
  Future<ShellResult> run(List<String> argv) async {
    if (argv.first == 'test' && p.isWithin(dead, argv.last)) return const ShellResult(ShellResult.unreachable, '', 'bridge gone');
    return inner.run(argv);
  }
}

void main() {
  late Directory tmp;
  late String hubDir;
  final stardew = bundledRecipe('stardew-valley');

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('engine');
    hubDir = p.join(tmp.path, 'hub');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<(TestDevice, SaveSyncEngine)> device(String id, String name, int minute, {PrivilegedShell Function(TestDevice d)? shell}) async {
    final d = TestDevice(p.join(tmp.path, id), name);
    d.makeSavesFolder();
    final hub = Hub(FolderBackend(Directory(hubDir)));
    await hub.open(deviceId: id, create: true);
    return (
      d,
      SaveSyncEngine(
        shell: shell == null ? d.shell : shell(d),
        hub: hub,
        state: SyncState(MemoryStore()),
        paths: d.paths,
        deviceId: id,
        deviceName: name,
        model: name,
        appVersion: '0.6.0',
        clock: () => DateTime.utc(2026, 11, 10, 22, minute),
      ),
    );
  }

  test('push on one device, pull on the other, edit and come back', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');

    var s = await a.status(stardew);
    expect(s.bind, isA<Bound>());
    expect(s.units['Farm_1']!.plan, isA<PushPlan>());
    expect(await a.push(stardew), ['Farm_1: pushed']);
    expect((await a.status(stardew)).units['Farm_1']!.plan, isA<UpToDate>());

    s = await b.status(stardew);
    expect((s.units['Farm_1']!.plan as PullPlan).missingLocally, isTrue);
    expect(s.canPull, isTrue);
    expect(await b.pull(stardew), ['Farm_1: pulled']);
    expect(odin.farm('Farm_1'), contains('day 1'));
    expect((await b.status(stardew)).units['Farm_1']!.plan, isA<UpToDate>());

    odin.writeFarm('Farm_1', 'day 2');
    expect(await b.push(stardew), ['Farm_1: pushed']);
    expect((await a.status(stardew)).units['Farm_1']!.plan, isA<PullPlan>());
    await a.pull(stardew);
    expect(thor.farm('Farm_1'), contains('day 2'));
  });

  test('a push lists each unit folder twice (status and prune) and the recipe folder once per process', () async {
    final d = TestDevice(p.join(tmp.path, 'thor'), 'AYN Thor');
    d.makeSavesFolder();
    final counting = ListCountingBackend(FolderBackend(Directory(hubDir)));
    final hub = Hub(counting);
    await hub.open(deviceId: 'thor-7f3a', create: true);
    final e = SaveSyncEngine(shell: d.shell, hub: hub, state: SyncState(MemoryStore()), paths: d.paths, deviceId: 'thor-7f3a', deviceName: 'AYN Thor', clock: () => DateTime.utc(2026, 11, 10, 22, 1));
    d.writeFarm('Farm_1', 'day 1');
    counting.lists.clear();
    expect(await e.push(stardew), ['Farm_1: pushed']);
    expect(counting.lists.where((x) => x == 'units/stardew-valley/Farm_1'), hasLength(2));
    final recipeLists = counting.lists.where((x) => x.startsWith('recipes')).length;
    d.writeFarm('Farm_1', 'day 2');
    counting.lists.clear();
    expect(await e.push(stardew), ['Farm_1: pushed']);
    expect(counting.lists.where((x) => x == 'units/stardew-valley/Farm_1'), hasLength(2));
    expect(counting.lists.where((x) => x.startsWith('recipes')), isEmpty, reason: 'the same recipe body was published moments ago; $recipeLists listings the first time');
  });

  test('after a push or pull, a status from memory needs no hub listing and shows the unit up to date', () async {
    final thor = TestDevice(p.join(tmp.path, 'thor'), 'AYN Thor');
    thor.makeSavesFolder();
    final counting = ListCountingBackend(FolderBackend(Directory(hubDir)));
    final hub = Hub(counting);
    await hub.open(deviceId: 'thor-7f3a', create: true);
    var minute = 0;
    final a = SaveSyncEngine(shell: thor.shell, hub: hub, state: SyncState(MemoryStore()), paths: thor.paths, deviceId: 'thor-7f3a', deviceName: 'AYN Thor', clock: () => DateTime.utc(2026, 11, 10, 22, minute++));
    thor.writeFarm('Farm_1', 'day 1');
    expect(await a.push(stardew), ['Farm_1: pushed']);
    counting.lists.clear();
    final after = await a.status(stardew, hubFromMemory: true);
    expect(counting.lists, isEmpty);
    expect(after.units['Farm_1']!.plan, isA<UpToDate>());
    expect(after.units['Farm_1']!.newest!.gen, startsWith('20261110T2200'));

    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 30);
    expect((await b.status(stardew)).units['Farm_1']!.plan, isA<PullPlan>());
    expect(await b.pull(stardew), ['Farm_1: pulled']);
    expect((await b.status(stardew, hubFromMemory: true)).units['Farm_1']!.plan, isA<UpToDate>());
    expect(odin.farm('Farm_1'), contains('day 1'));
  });

  test('both edit offline: divergence, nothing overwritten', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    await b.pull(stardew);
    thor.writeFarm('Farm_1', 'thor day 2');
    odin.writeFarm('Farm_1', 'odin day 2');
    await a.push(stardew);
    final s = await b.status(stardew);
    expect(s.units['Farm_1']!.plan, isA<Diverged>());
    expect(await b.pull(stardew), ['Nothing to pull']);
    expect(odin.farm('Farm_1'), contains('odin day 2'));
  });

  Set<String> hubJsons() => {
        for (final f in Directory(p.join(hubDir, 'units', 'stardew-valley', 'Farm_1')).listSync().whereType<File>())
          if (f.path.endsWith('.json')) p.basename(f.path),
      };

  test('metadata that arrives late: both devices see the divergence and no farm is overwritten', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    await b.pull(stardew);
    final known = hubJsons();
    thor.writeFarm('Farm_1', 'thor day 2');
    expect(await a.push(stardew), ['Farm_1: pushed']);
    final late = hubJsons().difference(known).single;
    final hidden = p.join(tmp.path, late);
    File(p.join(hubDir, 'units', 'stardew-valley', 'Farm_1', late)).renameSync(hidden); // B has the zip but not the metadata yet
    odin.writeFarm('Farm_1', 'odin day 2');
    expect(await b.push(stardew), ['Farm_1: pushed']);
    File(hidden).renameSync(p.join(hubDir, 'units', 'stardew-valley', 'Farm_1', late));

    for (final e in [a, b]) {
      final s = await e.status(stardew);
      expect(s.units['Farm_1']!.plan, isA<Diverged>());
      expect((s.units['Farm_1']!.plan as Diverged).localDiffers, isFalse);
      expect(await e.pull(stardew), ['Nothing to pull']);
    }
    expect(thor.farm('Farm_1'), contains('thor day 2'));
    expect(odin.farm('Farm_1'), contains('odin day 2'));
  });

  test('a hub folder put back from an older copy diverges instead of pulling the older save', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    thor.writeFarm('Farm_1', 'day 1');
    expect(await a.push(stardew), ['Farm_1: pushed']);
    final copy = p.join(tmp.path, 'hub-copy');
    for (final f in Directory(hubDir).listSync(recursive: true).whereType<File>()) {
      final dst = File(p.join(copy, p.relative(f.path, from: hubDir)));
      dst.parent.createSync(recursive: true);
      f.copySync(dst.path);
    }
    thor.writeFarm('Farm_1', 'day 2');
    expect(await a.push(stardew), ['Farm_1: pushed']);
    Directory(hubDir).deleteSync(recursive: true);
    Directory(copy).renameSync(hubDir); // day 2, this device's base, is gone from the hub

    final s = await a.status(stardew);
    expect((s.units['Farm_1']!.plan as Diverged).localDiffers, isTrue);
    expect(s.canPull, isFalse);
    expect(await a.pull(stardew), ['Nothing to pull']);
    expect(thor.farm('Farm_1'), contains('day 2'));
  });

  test('a hub.json replaced by another device keeps the bases whose gens the hub still lists', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    thor.writeFarm('Farm_1', 'day 1');
    expect(await a.push(stardew), ['Farm_1: pushed']);
    final pushed = a.state.base(a.hub.key, 'stardew-valley', 'Farm_1')!.gen;
    // Odin opened its copy of the folder before Syncthing brought Thor's hub.json, and Syncthing kept Odin's newer one.
    final odinCopy = Directory(p.join(tmp.path, 'odin-copy'));
    await Hub(FolderBackend(odinCopy)).open(deviceId: 'odin-02c4', create: true);
    File(p.join(odinCopy.path, 'hub.json')).copySync(p.join(hubDir, 'hub.json'));
    final oldKey = a.hub.key;
    await a.hub.open(deviceId: 'thor-7f3a', create: true);
    expect(a.hub.key, isNot(oldKey));
    expect(a.state.base(a.hub.key, 'stardew-valley', 'Farm_1'), isNull);

    thor.writeFarm('Farm_1', 'day 2');
    final s = await a.status(stardew);
    expect(s.units['Farm_1']!.plan, isA<PushPlan>().having((x) => x.parents, 'parents', [pushed]));
    expect(a.state.base(a.hub.key, 'stardew-valley', 'Farm_1')?.gen, pushed);
  });

  test('a borrowed base may be an older gen: the other device pulled it and pushed on top', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    thor.writeFarm('Farm_1', 'day 1');
    expect(await a.push(stardew), ['Farm_1: pushed']);
    final odinCopy = Directory(p.join(tmp.path, 'odin-copy'));
    await Hub(FolderBackend(odinCopy)).open(deviceId: 'odin-02c4', create: true);
    File(p.join(odinCopy.path, 'hub.json')).copySync(p.join(hubDir, 'hub.json'));
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    expect(await b.pull(stardew), ['Farm_1: pulled']);
    odin.writeFarm('Farm_1', 'odin day 2');
    expect(await b.push(stardew), ['Farm_1: pushed']);
    await a.hub.open(deviceId: 'thor-7f3a', create: true);

    // Thor's base is listed but is no longer a head: unchanged here, so the child is a plain pull.
    final s = await a.status(stardew);
    expect(s.units['Farm_1']!.plan, isA<PullPlan>());
    expect(await a.pull(stardew), ['Farm_1: pulled']);
    expect(thor.farm('Farm_1'), contains('odin day 2'));
  });

  test('a hub recreated in the same place borrows no base, so the old local save diverges', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    thor.writeFarm('Farm_1', 'day 1');
    expect(await a.push(stardew), ['Farm_1: pushed']);
    Directory(hubDir).deleteSync(recursive: true);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2); // its open writes a new hub.json
    odin.writeFarm('Farm_1', 'odin day 1');
    expect(await b.push(stardew), ['Farm_1: pushed']);
    await a.hub.open(deviceId: 'thor-7f3a', create: true);

    final s = await a.status(stardew);
    expect(s.units['Farm_1']!.plan, isA<Diverged>().having((x) => x.localDiffers, 'localDiffers', isTrue));
    expect(s.canPull, isFalse);
    expect(a.state.base(a.hub.key, 'stardew-valley', 'Farm_1'), isNull);
  });

  test('a stored internal binding without root needs root, and neither pushes nor pulls', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (_, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    await b.state.setBinding(const Binding(recipe: 'stardew-valley', package: stardewPkg, area: Area.internal, root: 'files/Saves'));
    final s = await b.status(stardew);
    expect(s.bind, isA<NeedsRoot>());
    expect(s.canPush, isFalse);
    expect(s.canPull, isFalse);
  });

  test('a running game blocks its units', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    odin.shell.gameRunning = true;
    final s = await b.status(stardew);
    expect(s.running, isTrue);
    expect((s.units['Farm_1']!.plan as Blocked).reason, 'Stardew Valley is running');
    expect(s.canPull, isFalse);
  });

  test('a save from a newer game is blocked before Pull is offered', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (_, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1', version: '1.7.0');
    await a.push(stardew);
    final s = await b.status(stardew);
    expect((s.units['Farm_1']!.plan as Blocked).reason, contains('1.7.0'));
    expect(s.canPull, isFalse);
  });

  test('the next status recovers a pull whose rollback failed, and says so', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    await b.pull(stardew);
    thor.writeFarm('Farm_1', 'day 5');
    await a.push(stardew);
    odin.shell.failReplaceFrom = odin.shell.replaces + 1; // Farm_1/Farm_1 is replaced, then every replace fails
    expect((await b.pull(stardew)).single, contains('putting the old files back failed'));
    expect(odin.farm('Farm_1'), contains('day 5'));

    odin.shell.failReplaceFrom = -1;
    final s = await b.status(stardew);
    expect(s.notes, ['Recovered an interrupted pull of Farm_1']);
    expect(odin.farm('Farm_1'), contains('day 1'));
    expect(s.units['Farm_1']!.plan, isA<PullPlan>());
    expect((await b.status(stardew)).notes, isEmpty);
  });

  test('status does not adopt a base from a half-done pull while the game runs', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    await b.pull(stardew);
    thor.writeFarm('Farm_1', 'day 5');
    await a.push(stardew);
    odin.shell.startGameAfterReplaces = odin.shell.replaces + 2;
    odin.shell.failReplaceFrom = odin.shell.replaces + 2; // both files replaced, the game starts, the rollback fails
    await b.pull(stardew);
    odin.shell.failReplaceFrom = -1; // replaces work again, so a recover now would put day 1 back under the running game
    final during = await b.status(stardew); // the game is running: no recovery, and no adopting either
    expect(during.notes, isEmpty);
    expect(odin.farm('Farm_1'), contains('day 5'));
    odin.shell.startGameAfterReplaces = -1;
    final s = await b.status(stardew);
    expect(odin.farm('Farm_1'), contains('day 1'));
    expect(s.units['Farm_1']!.plan, isA<PullPlan>());
  });

  test('an interrupted pull the game saved over blocks only its unit, and says where both versions are', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (odin, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    thor.writeFarm('Farm_2', 'two day 1');
    await a.push(stardew);
    await b.pull(stardew);
    thor.writeFarm('Farm_1', 'day 5');
    await a.push(stardew);
    odin.shell.failReplaceFrom = odin.shell.replaces + 1; // Farm_1/Farm_1 is replaced, then every replace fails
    expect((await b.pull(stardew)).single, contains('putting the old files back failed'));
    odin.shell.failReplaceFrom = -1;
    odin.writeFarm('Farm_1', 'day 9'); // the game ran and saved before the next status
    thor.writeFarm('Farm_2', 'two day 2');
    await a.push(stardew);

    final s = await b.status(stardew);
    final kept = [
      for (final e in Directory(p.join(odin.paths.saveSync, 'history', 'stardew-valley', 'Farm_1')).listSync())
        if (e.path.endsWith('-before-recover')) e.path,
    ].single;
    expect(s.error, isNull);
    expect(s.notes, ['Farm_1: an interrupted pull could not be undone because the files changed since; both versions are kept in $kept']);
    expect((s.units['Farm_1']!.plan as Blocked).reason, 'interrupted pull needs attention');
    expect(s.units['Farm_2']!.plan, isA<PullPlan>());
    expect(await b.pull(stardew), ['Farm_2: pulled']);
    expect(odin.farm('Farm_2'), contains('two day 2'));
    expect(odin.farm('Farm_1'), contains('day 9'));
  });

  test('a save folder probe that fails gives that game an error and leaves the other game alone', () async {
    final seaOfStars = bundledRecipe('sea-of-stars');
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1, shell: (d) => DeadProbeShell(d.shell, d.paths.area(Area.androidData, seaOfStarsPkg)));
    thor.shell.installed.add(seaOfStarsPkg);
    thor.writeFarm('Farm_1', 'day 1');

    final sea = await a.status(seaOfStars);
    expect(sea.error, contains('bridge gone'));
    expect((sea.bind as NeedsDiscovery).reason, 'could not look in the save folders');

    final farm = await a.status(stardew);
    expect(farm.error, isNull);
    expect(farm.bind, isA<Bound>());
    expect(farm.units['Farm_1']!.plan, isA<PushPlan>());
  });

  test('the game list keeps every game when one status throws', () async {
    final seaOfStars = bundledRecipe('sea-of-stars');
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    thor.writeFarm('Farm_1', 'day 1');

    final games = await gameStatuses(
      [(seaOfStars, 'bundled'), (stardew, 'bundled')],
      (r, source) async => r.id == seaOfStars.id ? throw GameFsError('test failed: exit -1: bridge gone') : await a.status(r, source: source),
    );
    expect([for (final g in games) g.recipe.id], ['sea-of-stars', 'stardew-valley']);
    expect(games.first.error, 'test failed: exit -1: bridge gone');
    expect(games.first.bind, isA<NeedsDiscovery>());
    expect(games.last.error, isNull);
    expect(games.last.units['Farm_1']!.plan, isA<PushPlan>());
  });

  test('push publishes the recipe; report writes the device file and README', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    final hub = Hub(FolderBackend(Directory(hubDir)));
    expect((await hub.recipes())['stardew-valley']!.source, 'bundled');

    await a.report([await a.status(stardew)], access: 'shizuku');
    final me = (await hub.devices()).single;
    expect(me['id'], 'thor-7f3a');
    expect((me['games'] as List).single['units'], ['Farm_1']);
    final readme = File(p.join(hubDir, 'README.txt')).readAsStringSync();
    expect(readme, contains('AYN Thor (thor-7f3a)'));
    expect(readme, contains('Stardew Valley (stardew-valley)'));
    expect(File(p.join(thor.paths.saveSync, 'log.txt')).readAsStringSync(), contains('\tpush\t'));
  });

  test('backup-only binding never pulls', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    final (_, b) = await device('odin-02c4', 'AYN Odin 2 Mini', 2);
    thor.writeFarm('Farm_1', 'day 1');
    await a.push(stardew);
    await b.state.setBinding(const Binding(recipe: 'stardew-valley', package: stardewPkg, area: Area.androidData, root: 'files/Saves', mode: 'backup'));
    final s = await b.status(stardew);
    expect(s.canPull, isFalse);
    expect((await b.pull(stardew)).single, contains('backup only'));
  });

  test('check runs through the engine', () async {
    final (thor, a) = await device('thor-7f3a', 'AYN Thor', 1);
    thor.writeFarm('Farm_1', 'day 1');
    final lines = await a.check(stardew);
    expect(lines.first.title, 'Recipe');
    expect(jsonEncode(lines.map((l) => l.title).toList()), contains('Farm_1'));
  });
}
