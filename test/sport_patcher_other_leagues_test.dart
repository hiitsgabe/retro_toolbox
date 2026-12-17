import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/models/patcher_info.dart';
import 'package:retro_toolbox/screens/sport_patcher_wizard_screen.dart';
import 'package:retro_toolbox/utils/handheld.dart';
import 'package:retro_toolbox/widgets/common/dpad_scope.dart';
import 'package:retro_toolbox/widgets/menu_grid/sport_slug.dart';

/// Hockey and baseball: the Rosters step fetches the game's own league (the
/// NHL, MLB) until Change ticks other leagues, whose clubs then take the
/// game's slots, league by league in tick order.
void main() {
  const hockey = PatcherInfo(
    gameId: 'nhl94-genesis',
    platform: 'genesis',
    sport: 'hockey',
    requiresSlotMapping: false,
    providers: ['espn', 'nhl', 'ahl', 'liiga', 'shl'],
    leagueProviders: ['ahl', 'liiga', 'shl'],
  );
  const baseball = PatcherInfo(
    gameId: 'mvp-psp',
    platform: 'psp',
    sport: 'baseball',
    requiresSlotMapping: false,
    providers: ['espn', 'aaa', 'npb'],
    leagueProviders: ['aaa', 'npb'],
  );

  // (provider, season) of every fetch the step asked for; each one fails, so
  // the step stays put.
  late List<(String, int?)> fetched;

  Future<void> pump(WidgetTester t, PatcherInfo info) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1200, 900);
    addTearDown(t.view.reset);
    fetched = [];
    final key = GlobalKey<NavigatorState>();
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        navigatorKey: key,
        builder: (c, child) => DpadScope(navigatorKey: key, child: child!),
        home: SportPatcherWizardScreen(
          info: info,
          initialStep: 1,
          fetchRosters: ({required gameId, required provider, required season, league, onProgress, onStatus}) async {
            fetched.add((provider, season));
            throw Exception('offline');
          },
        ),
      ),
    ));
    await t.pumpAndSettle();
  }

  Finder box(String league) => find.ancestor(of: find.text(league), matching: find.byType(CheckboxListTile));

  Future<void> tick(WidgetTester t, List<String> leagues, {String button = 'Done'}) async {
    await t.tap(find.text('Change'));
    await t.pumpAndSettle();
    for (final l in leagues) {
      await t.tap(box(l));
      await t.pump();
    }
    await t.tap(find.text(button));
    await t.pumpAndSettle();
  }

  Future<void> load(WidgetTester t) async {
    await t.tap(find.byKey(const ValueKey('kit-primary')));
    await t.pumpAndSettle();
  }

  testWidgets('hockey fetches the NHL until Change ticks other leagues, named in tick order', (t) async {
    await pump(t, hockey);
    expect(find.text('NHL'), findsOneWidget);
    expect(find.text('ESPN'), findsOneWidget);
    await load(t);
    expect(fetched.single, ('espn', defaultSeason('espn')));

    await t.tap(find.text('Change'));
    await t.pumpAndSettle();
    expect(find.byType(CheckboxListTile), findsNWidgets(3));
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();

    await tick(t, ['Liiga', 'AHL']);
    expect(find.text('Liiga + AHL'), findsOneWidget);
    // The NHL that fills the slots left always comes from ESPN: no source to pick.
    expect(find.text('ESPN'), findsNothing);
    expect(find.text('${seasonName('hockey', leagueSeason('hockey'))} season. NHL clubs keep the slots left.'), findsOneWidget);
    await load(t);
    expect(fetched.last, ('liiga,ahl', leagueSeason('hockey')));
  });

  testWidgets('Cancel keeps the leagues as they were, and ticking none goes back to the NHL', (t) async {
    await pump(t, hockey);
    await tick(t, ['SHL']);
    expect(find.text('SHL'), findsOneWidget);

    await tick(t, ['AHL'], button: 'Cancel');
    expect(find.text('SHL'), findsOneWidget);

    await tick(t, ['SHL']);
    expect(find.text('NHL'), findsOneWidget);
    expect(find.text('ESPN'), findsOneWidget);
    await load(t);
    expect(fetched.last, ('espn', defaultSeason('espn')));
  });

  /// The label of the control the d-pad is on: a button's text or a row's title.
  String? focused() {
    String? label;
    FocusManager.instance.primaryFocus?.context?.visitAncestorElements((e) {
      final w = e.widget;
      if (w is ButtonStyleButton && w.child is Text) label = (w.child as Text).data;
      if (w is ListTile) label = (w.title as Text?)?.data;
      return label == null;
    });
    return label;
  }

  testWidgets('d-pad: Change, every league, Cancel and Done are reachable; B closes the list as it was', (t) async {
    Handheld.current = true;
    addTearDown(() => Handheld.current = false);
    await pump(t, hockey);
    Focus.of(t.element(find.text('Change'))).requestFocus();
    await t.pump();
    expect(focused(), 'Change');

    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(focused(), 'AHL'); // the list opens on its first league
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(focused(), 'Liiga');
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(focused(), 'SHL');
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    expect(focused(), anyOf('Cancel', 'Done'));
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(focused(), 'Done');
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(find.text('AHL + SHL'), findsOneWidget);
    expect(focused(), 'Change'); // back where the list was opened

    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.enter); // unticks the AHL
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('AHL + SHL'), findsOneWidget);
  });

  testWidgets('baseball defaults to MLB, with no source to pick', (t) async {
    await pump(t, baseball);
    expect(find.text('MLB'), findsOneWidget);
    expect(find.byType(DropdownButton<String>), findsNothing);

    await tick(t, ['NPB', 'Triple-A']);
    expect(find.text('NPB + Triple-A'), findsOneWidget);
    expect(find.text('${leagueSeason('baseball')} season. MLB clubs keep the slots left.'), findsOneWidget);
    await load(t);
    expect(fetched.last, ('npb,aaa', leagueSeason('baseball')));
  });
}
