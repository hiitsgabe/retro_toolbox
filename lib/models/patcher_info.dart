// Dart mirrors of the retro_roster_patcher JSON payloads. Parsing is defensive
// (missing keys tolerated) because the library is the source of truth for shape
// and evolves independently.

class PatcherInfo {
  final String gameId;
  final String platform;
  final String sport;
  final bool requiresSlotMapping;
  final List<String> providers;

  /// Among [providers], the other leagues whose clubs can take the game's
  /// slots, several at once (`ahl,liiga`), the game's own league keeping the
  /// slots left. Empty from a library older than them.
  final List<String> leagueProviders;

  /// In-game text languages the patch can apply (codes like `en`); empty when
  /// the game has no translation choice.
  final List<String> languages;

  /// The patch can draw each team's logo into the game's flag slots.
  final bool supportsLogos;

  /// The patch can empty the team slots the league leaves unused.
  final bool supportsBlankUnused;

  /// The patch can dress each player after his provider photo.
  final bool supportsLooks;

  /// Screen art slots (`title`, `menu`, ...) whose image the patch can replace.
  final List<String> imageSlots;

  /// The game's optional fixes (`weight_fix`, ...), each off unless asked for.
  final List<String> fixes;

  /// The patch draws each team's home and away kit (from its colours, a
  /// pattern, one of the game's designs or a PNG).
  final bool supportsKits;

  /// The game ships jersey designs a kit can reuse (previewed from the ROM).
  final bool kitTemplates;

  /// The patch can update the national sides too.
  final bool supportsNationals;
  final int? nationalSlotBase;

  /// Soccer: the patch can fill the slots a league leaves with today's top
  /// national teams. False from a library older than the fill.
  final bool supportsNationFill;

  /// PES 2013: fill the club slots the leagues leave with today's best
  /// European clubs; the nation fill becomes a box of its own. False from a
  /// library older than the club fill.
  final bool supportsClubFill;

  /// PES 2013: the club fill can put this season's Champions League clubs
  /// first and have the mode draw them. False from a library older than it.
  final bool supportsChampions;

  /// PES 2013: this season's Copa Libertadores clubs can take the Copa
  /// mode's own. False from a library older than it.
  final bool supportsLibertadores;

  /// Team-slot groups the game splits its clubs into; empty when it has none.
  final List<SlotGroup> slotGroups;

  /// The slots to fill, in order, when teams map in sequence; empty for 0, 1, 2…
  final List<int> slotOrder;

  /// How many teams one league can fill (the rest cannot be patched); null when
  /// the library states no limit.
  final int? teamSlots;

  /// How many leagues one patch takes, the k-th filling slot group k. 1 when
  /// the groups only describe the slots (WE2002): a second league would
  /// overwrite the next group.
  final int maxLeagues;

  /// Soccer: the patch writes each team's formation, the nearest of
  /// [formations]. False from a library older than formations.
  final bool writesFormation;

  /// Soccer: the formations the patch can write ("4-4-2"), in the game's
  /// order; empty when the library does not say.
  final List<String> formations;

  const PatcherInfo({
    required this.gameId,
    required this.platform,
    required this.sport,
    required this.requiresSlotMapping,
    required this.providers,
    this.leagueProviders = const [],
    this.languages = const [],
    this.supportsLogos = false,
    this.supportsBlankUnused = false,
    this.supportsLooks = false,
    this.imageSlots = const [],
    this.fixes = const [],
    this.supportsKits = false,
    this.kitTemplates = false,
    this.supportsNationals = false,
    this.nationalSlotBase,
    this.supportsNationFill = false,
    this.supportsClubFill = false,
    this.supportsChampions = false,
    this.supportsLibertadores = false,
    this.slotGroups = const [],
    this.slotOrder = const [],
    this.teamSlots,
    this.maxLeagues = 1,
    this.writesFormation = false,
    this.formations = const [],
  });

  /// How many of [n] teams of a single league the patch takes.
  int keptTeams(int n) => teamSlots == null || n < teamSlots! ? n : teamSlots!;

  /// The slot the i-th team of a single league takes.
  int slotFor(int i) => i < slotOrder.length ? slotOrder[i] : i;

  /// Whether the wizard has a visuals step to show for this game.
  /// (Where the fill is offered, clearing the slots is a Rosters step choice.)
  bool get hasVisuals => supportsLogos || (supportsBlankUnused && !supportsNationFill) || supportsLooks || imageSlots.isNotEmpty || fixes.isNotEmpty;

  /// The sports_patch job keys for the slots a league leaves: [left] where the
  /// fill is offered, else the Look step's [blankUnused] and the [nationals]
  /// switches. The fill never travels with blank_unused or nationals.
  /// With the club fill, [left] is about the club slots and [fillNations] (the
  /// nations box) updates the national teams; clearing then empties the clubs only.
  /// [libertadores] (the Copa box) travels on its own where the game has it.
  Map<String, Object> leftSlotsJob(LeftSlots left,
          {bool blankUnused = false, bool nationals = false, bool fillNations = false, bool libertadores = false}) =>
      {
        ..._leftSlotsJob(left, blankUnused, nationals, fillNations),
        if (libertadores && supportsLibertadores) 'libertadores': true,
      };

  Map<String, Object> _leftSlotsJob(LeftSlots left, bool blankUnused, bool nationals, bool fillNations) => supportsClubFill
      ? {
          if (left == LeftSlots.fill) 'fill_clubs': true,
          if (left == LeftSlots.champions && supportsChampions) 'fill_clubs': 'champions',
          if (left == LeftSlots.clear && supportsBlankUnused) 'blank_unused': fillNations ? 'clubs' : true,
          if (fillNations) 'fill_nations': true,
        }
      : supportsNationFill
      ? {
          if (left == LeftSlots.fill) 'fill_nations': true,
          if (left == LeftSlots.clear && supportsBlankUnused) 'blank_unused': true,
        }
      : {
          if (supportsBlankUnused && blankUnused) 'blank_unused': true,
          if (supportsNationals && nationals) 'nationals': true,
        };

  /// One league per slot group: the wizard fetches several leagues.
  bool get multiLeague => leagueCap > 1;

  /// Leagues the wizard lets the user tick: one per slot group, at most
  /// [maxLeagues].
  int get leagueCap => maxLeagues < slotGroups.length ? maxLeagues : slotGroups.length;

  factory PatcherInfo.fromJson(Map<String, dynamic> j) => PatcherInfo(
        gameId: (j['game_id'] ?? '') as String,
        platform: (j['platform'] ?? '') as String,
        sport: (j['sport'] ?? '') as String,
        requiresSlotMapping: (j['requires_slot_mapping'] ?? false) as bool,
        providers: ((j['providers'] as List?) ?? const []).map((e) => '$e').toList(),
        leagueProviders: ((j['league_providers'] as List?) ?? const []).map((e) => '$e').toList(),
        languages: ((j['languages'] as List?) ?? const []).map((e) => '$e').toList(),
        supportsLogos: (j['supports_logos'] ?? false) as bool,
        supportsBlankUnused: (j['supports_blank_unused'] ?? false) as bool,
        supportsLooks: (j['supports_looks'] ?? false) as bool,
        imageSlots: ((j['image_slots'] as List?) ?? const []).map((e) => '$e').toList(),
        fixes: ((j['fixes'] as List?) ?? const []).map((e) => '$e').toList(),
        supportsKits: (j['supports_kits'] ?? false) as bool,
        kitTemplates: (j['kit_templates'] ?? false) as bool,
        supportsNationals: (j['supports_nationals'] ?? false) as bool,
        nationalSlotBase: (j['national_slot_base'] as num?)?.toInt(),
        supportsNationFill: (j['supports_nation_fill'] ?? false) as bool,
        supportsClubFill: (j['supports_club_fill'] ?? false) as bool,
        supportsChampions: (j['supports_champions'] ?? false) as bool,
        supportsLibertadores: (j['supports_libertadores'] ?? false) as bool,
        slotGroups: [
          for (final g in ((j['slot_groups'] as List?) ?? const [])) SlotGroup.fromJson(Map<String, dynamic>.from(g as Map)),
        ],
        teamSlots: (j['team_slots'] as num?)?.toInt(),
        slotOrder: [for (final s in ((j['slot_order'] as List?) ?? const [])) (s as num).toInt()],
        maxLeagues: ((j['max_leagues'] ?? 1) as num).toInt(),
        writesFormation: (j['writes_formation'] ?? false) as bool,
        formations: ((j['formations'] as List?) ?? const []).map((e) => '$e').toList(),
      );

  String get defaultProvider => providers.isNotEmpty ? providers.first : '';

  /// The sources of the game's own league: [providers] less the other leagues.
  List<String> get sources => [for (final p in providers) if (!leagueProviders.contains(p)) p];

  /// The league the game ships with, which keeps the slots other leagues leave.
  String get homeLeague => switch (sport) { 'hockey' => 'NHL', 'baseball' => 'MLB', _ => '' };
}

const _leagueNames = {
  'ahl': ('AHL', 'American Hockey League. Each club takes its NHL parent club\'s slot.'),
  'ohl': ('OHL', 'Ontario Hockey League (junior)'),
  'whl': ('WHL', 'Western Hockey League (junior)'),
  'qmjhl': ('QMJHL', 'Quebec Maritimes Junior Hockey League'),
  'echl': ('ECHL', 'North American minor league'),
  'liiga': ('Liiga', 'Finland'),
  'shl': ('SHL', 'Sweden, this season only'),
  'aaa': ('Triple-A', 'International and Pacific Coast Leagues. Each club takes its MLB parent club\'s slot.'),
  'aa': ('Double-A', 'Each club takes its MLB parent club\'s slot.'),
  'a+': ('High-A', 'Each club takes its MLB parent club\'s slot.'),
  'a': ('Single-A', 'Each club takes its MLB parent club\'s slot.'),
  'lmb': ('LMB', 'Liga Mexicana de Béisbol'),
  'npb': ('NPB', 'Nippon Professional Baseball, Japan'),
};

/// Short name of another league a hockey or baseball patch takes clubs from
/// (`a+` reads High-A); the upper-cased code when unknown.
String leagueName(String code) => _leagueNames[code]?.$1 ?? code.toUpperCase();

/// One line on that league: what it is, and where its clubs go.
String leagueDescription(String code) => _leagueNames[code]?.$2 ?? '';

/// What the patch does with the slots a league leaves. [champions]: the club
/// fill with this season's Champions League clubs first.
enum LeftSlots { keep, clear, fill, champions }

/// A run of team slots one league fills: [count] slots from [first].
class SlotGroup {
  final String name;
  final int first;
  final int count;
  const SlotGroup(this.name, this.first, this.count);

  factory SlotGroup.fromJson(Map<String, dynamic> j) => SlotGroup('${j['name'] ?? ''}', ((j['first'] ?? 0) as num).toInt(), ((j['count'] ?? 0) as num).toInt());
}

/// One of the game's own jersey designs, previewed from the ROM.
class KitTemplate {
  final int index;
  final String name;
  final String path;
  const KitTemplate({required this.index, required this.name, required this.path});

  factory KitTemplate.fromJson(Map<String, dynamic> j) => KitTemplate(
        index: ((j['index'] ?? 0) as num).toInt(),
        name: '${j['name'] ?? ''}',
        path: '${j['path'] ?? ''}',
      );
}

const _languageNames = {'en': 'English', 'es': 'Español', 'fr': 'Français', 'pt': 'Português'};

/// Display name for a patch language code; the upper-cased code when unknown.
String languageName(String code) => _languageNames[code] ?? code.toUpperCase();

const _slotNames = {
  'title': ('Title screen', 'The logo and ball on the title screen.'),
  'menu': ('Main menu', 'The ball, banner and year beside the main menu.'),
  'boot': ('Boot screens', 'The publisher and licence screens shown at start-up.'),
  'loading': ('Loading screen', 'Shown while a match loads.'),
  'match': ('Match screen', 'Behind the match menus.'),
};

/// Per-game wording where a slot shows something else than in WE2002/PES.
const _gameSlotNames = {
  'iss-snes': {
    'konami': ('Konami screen', 'The logo screen at boot; a line sweeps it in from the top.'),
    'title': ('Title screen', 'Behind the ISS logo, PRESS START, the two players and the copyright lines.'),
    'menu': ('Menu wallpaper', 'A pattern the menus scroll: it repeats both ways, so match its edges.'),
  },
  'iss2000-n64': {
    'menu': ('Menu wallpaper', 'Behind every menu, team select and the lineups; the panels cover most of the middle.'),
    'title': ('Title screen', 'The whole PRESS START screen, logo included; the game only blinks PRESS START over it.'),
  },
  'iss-deluxe-snes': {
    'konami': ('Konami screen', 'The logo screen at boot; a line sweeps it in from the top.'),
    'title': ('Title screen', 'The whole title; the ISS lettering, PRESS START and the copyright are drawn over it.'),
    'menu': ('Menu wallpaper', 'A pattern the menus scroll: it repeats both ways. Only 128 tiles, so keep it simple; shown darker.'),
  },
  'nhl07-psp': {
    'boot': ('Boot screen', 'The splash before the autosave prompt; the game draws its loading bar over it.'),
    'title': ('Title screen', 'Behind PRESS START; the game writes its own lines in the bottom quarter.'),
    'menu': ('Menu backdrop', 'Under every menu and the legal screen; keep the middle light, the game writes navy text there.'),
    'logo': ('Game logo', 'The logo above the main menu, on transparency.'),
    'player': ('Menu player', 'Beside the main menu, on transparency; the top 272 rows show.'),
    'loading': ('Loading screens', 'All eight screens shown while a game loads.'),
    'league_badge': ('League badge', 'Where the NHL shield shows on the legal and title screens.'),
    'players_badge': ('Players badge', 'Where the NHLPA logo shows on the legal and title screens.'),
  },
  'nhl05-ps2': {
    'boot': ('Boot screen', 'The splash before the memory card check; the game draws its loading dots over the middle.'),
    'title': ('Title screen', 'Behind PRESS START and the copyright line, which the game writes across the lower middle.'),
    'legal': ('Legal screen', 'The backdrop of the trademark notice, written over most of it in white; keep it dark.'),
    'menu': ('Menu backdrop', 'The arena behind the main menu: the NHL logo sits top left, the menu items below it, and the player photo covers the right side.'),
  },
  'nbalive95-genesis': {
    'title': ('Title screen', 'Behind the NBA LIVE 95 logo, which animates in over the middle and right; the credits run along the bottom.'),
  },
  'nhl94-snes': {
    'boot': ('Boot screen', 'The EA SPORTS screen at power-on, held still about 12 seconds.'),
    'title': ('Title screen', 'The whole title; the credits and the NHL and NHLPA shields sit over the bottom.'),
    'menu': ('Menu wallpaper', 'Behind every menu and pause screen; keep the logo boxes plain and the lower part dark.'),
  },
  'nhl94-genesis': {
    'title': ('Title screen', 'The whole title; the NHL and NHLPA shields, the NHL HOCKEY 94 letters and the credits are drawn over it.'),
    'menu': ('Game Setup', 'The rink behind Game Setup, the main menu; it shows through the options box. Only 240 tiles, so keep it simple.'),
  },
  'kgj-mlb-snes': {
    'boot': ('Boot screen', 'The licence screen at power-on, faded in and out.'),
    'title': ('Stadium', 'Behind the title and the menus; the logo, Griffey, PUSH START and the menu box sit over most of it.'),
  },
  'kgj-wr-snes': {
    'title': ('Title picture', 'The whole title picture, Griffey over the stadium; PRESS START and the credits are drawn over its lower third.'),
  },
};

/// Display name and one-line description of a screen art slot, worded for
/// [gameId] when that game has its own.
(String, String) imageSlotLabel(String slot, [String? gameId]) =>
    _gameSlotNames[gameId]?[slot] ??
    _slotNames[slot] ??
    ('${slot[0].toUpperCase()}${slot.substring(1).replaceAll('_', ' ')}', 'Screen art the patch can replace.');

/// A selectable soccer league. Built-in leagues come from the library; custom
/// ones come from the user's JSON file and carry an ESPN [code] so the worker
/// can register them before fetch.
class League {
  final int id;
  final String name;
  final String country;
  final String? code;
  const League({required this.id, required this.name, this.country = '', this.code});

  factory League.fromJson(Map<String, dynamic> j) => League(
        id: (j['id'] as num).toInt(),
        name: (j['name'] ?? '${j['id']}') as String,
        country: (j['country'] ?? '') as String,
        code: j['code'] as String?,
      );

  /// Payload for the fetch job. Includes [code] only for custom leagues.
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'country': country,
        if (code != null) 'code': code,
      };

  String get label => country.isEmpty ? name : '$name · $country';
}

class RomSlot {
  final int index;
  final String displayName;
  const RomSlot({required this.index, required this.displayName});

  factory RomSlot.fromJson(Map<String, dynamic> j) => RomSlot(
        index: (j['index'] ?? 0) as int,
        displayName: ((j['display_name'] ?? j['current_name'] ?? '') as String),
      );
}

class RomInfo {
  final bool isValid;
  final List<RomSlot> slots;

  /// Per slot, the (goalies, forwards, defencemen) the image keeps (NHL '94);
  /// empty when the game does not say.
  final List<List<int>> rosterCounts;

  /// The slot each asked team code lands in, for games that slot by code.
  final Map<String, int> teamSlots;
  const RomInfo({required this.isValid, required this.slots, this.rosterCounts = const [], this.teamSlots = const {}});

  factory RomInfo.fromJson(Map<String, dynamic> j) => RomInfo(
        isValid: (j['is_valid'] ?? false) as bool,
        slots: ((j['slots'] as List?) ?? const []).map((e) => RomSlot.fromJson(Map<String, dynamic>.from(e as Map))).toList(),
        rosterCounts: [
          for (final row in (((j['extra'] as Map?)?['roster_counts'] as List?) ?? const []))
            [for (final n in row as List) (n as num).toInt()],
        ],
        teamSlots: {for (final e in ((j['team_slots'] as Map?) ?? const {}).entries) '${e.key}': (e.value as num).toInt()},
      );

  /// The (goalies, forwards, defencemen) of the slot team [code] lands in, or null.
  List<int>? countsFor(String code) {
    final slot = teamSlots[code];
    return slot != null && slot < rosterCounts.length ? rosterCounts[slot] : null;
  }
}

class LeagueTeam {
  final int id;
  final String name;
  final int playerCount;
  const LeagueTeam({required this.id, required this.name, required this.playerCount});
}

class LeagueData {
  final String leagueName;
  final int season;
  final List<LeagueTeam> teams;
  const LeagueData({required this.leagueName, required this.season, required this.teams});

  factory LeagueData.fromJson(Map<String, dynamic> j) {
    final league = (j['league'] as Map?) ?? const {};
    final teams = <LeagueTeam>[];
    for (final raw in ((j['teams'] as List?) ?? const [])) {
      final tr = Map<String, dynamic>.from(raw as Map);
      final team = Map<String, dynamic>.from((tr['team'] as Map?) ?? const {});
      final players = (tr['players'] as List?) ?? const [];
      teams.add(LeagueTeam(
        id: (team['id'] ?? 0) as int,
        name: (team['name'] ?? team['short_name'] ?? 'Team') as String,
        playerCount: players.length,
      ));
    }
    return LeagueData(
      leagueName: (league['name'] ?? 'League') as String,
      season: (league['season'] ?? 0) as int,
      teams: teams,
    );
  }
}

class PatchResult {
  final String outputPath;
  final int teamsPatched;
  final int playersPatched;

  /// What mapping said, e.g. a team it left out and why.
  final List<String> notes;
  const PatchResult({
    required this.outputPath,
    required this.teamsPatched,
    required this.playersPatched,
    this.notes = const [],
  });

  factory PatchResult.fromJson(Map<String, dynamic> j) => PatchResult(
        outputPath: (j['output_path'] ?? '') as String,
        teamsPatched: (j['teams_patched'] ?? 0) as int,
        playersPatched: (j['players_patched'] ?? 0) as int,
        notes: [for (final n in (j['notes'] as List?) ?? const []) '$n'],
      );
}

/// One ROM-slot → real-team binding for games that require manual mapping.
class SlotMapping {
  final int slotIndex;
  final int teamId;
  final String teamName;
  const SlotMapping({required this.slotIndex, required this.teamId, this.teamName = ''});

  Map<String, dynamic> toJson() => {'slot_index': slotIndex, 'team_id': teamId, 'team_name': teamName};
}
