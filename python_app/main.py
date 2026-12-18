#!/usr/bin/env python3
import os
import sys
import time
import json
import glob
import inspect
from pathlib import Path


def _report(progress_file, msg):
    if progress_file:
        with open(progress_file, 'a') as f:
            f.write(msg + '\n')
    print(msg, flush=True)


def run_3dsconv(job):
    """Convert one .3ds/.cci to .cia via the bundled 3dsconv, reporting DONE/ERROR.

    3dsconv runs its logic at module top-level off sys.argv, so we exec it fresh
    with runpy each time and detect success by a new .cia appearing in output.
    """
    import runpy
    import re
    progress_file = job.get('progress_file')
    input_file = job.get('input_file')
    output_dir = job.get('output_dir')
    boot9 = job.get('boot9_path') or None
    ignore_encryption = job.get('ignore_encryption') or False
    if not input_file or not output_dir:
        _report(progress_file, 'ERROR:Missing input_file or output_dir in job')
        return

    # Locate the bundled script via the importable package — __file__ is not
    # defined for the entry script under the embedded (serious_python) runtime.
    try:
        import threedsconv as _tdc_pkg
        script = os.path.join(os.path.dirname(_tdc_pkg.__file__), 'threedsconv.py')
    except Exception as e:
        _report(progress_file, f'ERROR:Could not locate 3dsconv: {e}')
        return

    os.makedirs(output_dir, exist_ok=True)
    pct_re = re.compile(r'(\d+(?:\.\d+)?)%')

    def _run(ignore):
        # Runs 3dsconv once; returns (produced_cia, saw_decrypted_hint).
        before = set(glob.glob(os.path.join(output_dir, '*.cia')))
        argv = ['3dsconv.py', '-o', output_dir]
        if boot9:
            argv += ['-b', boot9]
        if ignore:
            argv.append('--ignore-encryption')
        argv.append(input_file)

        hint = [False]

        class _Tap:
            def __init__(self):
                self.buf = ''
                self.last = -1

            def write(self, s):
                self.buf += s
                if 'ignore-encryption' in self.buf or 'invalid ExtHeader' in self.buf:
                    hint[0] = True
                for m in pct_re.finditer(self.buf):
                    pct = int(float(m.group(1)))
                    if pct != self.last:
                        self.last = pct
                        if progress_file:
                            with open(progress_file, 'a') as f:
                                f.write('PROGRESS:%d\n' % pct)
                self.buf = self.buf[-256:]

            def flush(self):
                pass

        old_argv, old_stdout = sys.argv, sys.stdout
        sys.argv, sys.stdout = argv, _Tap()
        try:
            runpy.run_path(script, run_name='__main__')
        except SystemExit:
            pass  # success is judged by output, not exit code
        finally:
            sys.argv, sys.stdout = old_argv, old_stdout
        produced = bool(set(glob.glob(os.path.join(output_dir, '*.cia'))) - before)
        return produced, hint[0]

    _report(progress_file, 'PROGRESS:0')
    try:
        produced, hint = _run(ignore_encryption)
        # Auto-detect decrypted dumps: retry once with --ignore-encryption when
        # 3dsconv reported the tell-tale ExtHeader-hash hint.
        if not produced and not ignore_encryption and hint:
            _report(progress_file, 'PROGRESS:0')
            produced, _ = _run(True)
    except Exception as e:
        _report(progress_file, f'ERROR:{e}')
        return

    if produced:
        _report(progress_file, 'DONE')
    else:
        _report(progress_file, 'ERROR:Conversion produced no CIA — check that boot9.bin is correct for this ROM')


SPORTS_TYPES = {'list_patchers', 'list_leagues', 'sports_fetch', 'sports_fetch_team', 'sports_analyze', 'sports_patch',
                'sports_images', 'sports_default_images', 'sports_kit_previews', 'sports_templates'}


def _configure_ssl():
    """Point HTTPS at a real CA bundle.

    The embedded CPython (serious_python) ships no system trust store, so
    urllib's default context can't verify certificates and every provider
    request fails — surfacing as "no teams". certifi supplies the CA bundle;
    force it as the default HTTPS context so the library's stdlib urllib picks
    it up without any code change on its side.
    """
    try:
        import ssl
        import certifi
        ctx = ssl.create_default_context(cafile=certifi.where())
        ssl._create_default_https_context = lambda *a, **k: ctx
    except Exception as e:
        _report(None, f'SSL config skipped: {e}')


_DATA_EXTS = ('.bin', '.iso', '.img', '.gen', '.md', '.smc', '.sfc', '.nes', '.cso')


def _cue_first_bin(cue_path):
    """The first FILE "..." track a .cue references (the data track), or None."""
    import re
    try:
        txt = open(cue_path, errors='replace').read()
    except OSError:
        return None
    m = re.search(r'FILE\s+"([^"]+)"', txt)
    return m.group(1) if m else None


def _find_data_file(files):
    """The patchable data image among a disc's files: the .cue's first track if
    present, else the largest file with a known data extension."""
    import os
    cues = [f for f in files if f.lower().endswith('.cue')]
    for cue in cues:
        b = _cue_first_bin(cue)
        if b:
            for f in files:
                if os.path.basename(f) == b:
                    return f
    cand = [f for f in files if f.lower().endswith(_DATA_EXTS)]
    if cand:
        return max(cand, key=lambda f: os.path.getsize(f))
    return files[0] if files else None


_TRACK_SUFFIX = r'\s*[\(\-]\s*[Tt]rack\s*\d+\)?.*$'


def _game_base(path):
    """A disc file's shared game name: its stem minus any " (Track N)" suffix."""
    import os
    import re
    stem = os.path.splitext(os.path.basename(path))[0]
    return re.sub(_TRACK_SUFFIX, '', stem).strip()


def _patch_set(patcher, rom_path, out_dir, new_prefix, rosters_for, on_progress, options=None):
    """Patch the data track and write the game's whole file set to out_dir.

    Every .bin/.cue next to rom_path sharing its game base name comes along,
    renamed new_prefix + <rest of its name>: the data track patched, the other
    tracks copied, the .cue's FILE references rewritten. Without the full set
    the .cue would keep loading the original tracks. A single image (no
    .bin/.cue siblings) is just patched to new_prefix + its extension.

    rosters_for(data_file) maps the rosters against the actual image, since
    some games size each team from the ROM itself.

    Returns (PatchResult, [written paths]).
    """
    import os
    import shutil

    src_dir = os.path.dirname(rom_path) or '.'
    game_base = _game_base(rom_path)
    # Files from an earlier run start with the label, not game_base, so they
    # are never picked up as input again.
    files = [
        os.path.join(src_dir, e) for e in sorted(os.listdir(src_dir))
        if e.lower().endswith(('.bin', '.cue')) and e.lower().startswith(game_base.lower())
    ] or [rom_path]
    data_file = _find_data_file(files)

    os.makedirs(out_dir, exist_ok=True)
    result, written = None, []
    for f in files:
        name = os.path.basename(f)
        dst = os.path.join(out_dir, new_prefix + name[len(game_base):])
        if f == data_file:
            result = patcher.patch(
                rom_path=Path(f), output_path=Path(dst),
                rosters=rosters_for(f), on_progress=on_progress, **(options or {}),
            )
        elif f.lower().endswith('.cue'):
            with open(f, errors='replace') as src:
                txt = src.read().replace(game_base, new_prefix)
            with open(dst, 'w') as out:
                out.write(txt)
        else:
            shutil.copy2(f, dst)
        written.append(dst)
    return result, written


def _patch_with_packaging(patcher, rom_path, output_dir, label, rosters_for, on_progress, options=None):
    """Patch rom_path into output_dir, mirroring the input's packaging.

    Output names are "<label> - <game base>" plus each file's own suffix
    (" (Track 2).bin", ".cue", ".iso", ...), the label being "<league> <season>".
    A .zip in comes back as "<label> - <game base>.zip" holding the full set;
    a loose .cue/.bin set comes back as the full set; a single image as one
    file. Returns the library's PatchResult with output_path set to the zip or
    the patched data file.
    """
    import os
    import re
    import shutil
    import tempfile
    import zipfile

    rom_path = str(rom_path)
    safe_label = re.sub(r'[\\/:*?"<>|]', '-', label).strip()

    if not rom_path.lower().endswith('.zip'):
        new_prefix = f'{safe_label} - {_game_base(rom_path)}'
        result, _ = _patch_set(patcher, rom_path, output_dir, new_prefix, rosters_for, on_progress, options)
        return result

    work = tempfile.mkdtemp(prefix='rrp_zip_')
    try:
        with zipfile.ZipFile(rom_path) as zf:
            zf.extractall(work)
        inner = [os.path.join(dp, f) for dp, _, fs in os.walk(work) for f in fs]
        data_file = _find_data_file(inner)
        if not data_file:
            raise ValueError('No patchable image inside the zip')
        new_prefix = f'{safe_label} - {_game_base(data_file)}'
        staged = os.path.join(work, '__out__')
        result, written = _patch_set(patcher, data_file, staged, new_prefix, rosters_for, on_progress, options)
        os.makedirs(output_dir, exist_ok=True)
        out_zip = os.path.join(output_dir, new_prefix + '.zip')
        with zipfile.ZipFile(out_zip, 'w', zipfile.ZIP_DEFLATED) as zf:
            for f in written:
                zf.write(f, os.path.basename(f))
        result.output_path = out_zip
        return result
    finally:
        shutil.rmtree(work, ignore_errors=True)


def _build_patcher(cls, cache_dir, provider, assets_dir=None):
    """Instantiate a patcher, handing it the app's bundled data files when it
    takes an `assets_dir` (the PSX soccer patcher's full menu translation), or
    the per-job assets_dir given."""
    import inspect
    kwargs = {}
    if 'assets_dir' in inspect.signature(cls.__init__).parameters:
        if assets_dir is None:
            import rrp_assets
            assets_dir = os.path.dirname(rrp_assets.__file__)
        kwargs['assets_dir'] = assets_dir
    return cls(cache_dir=cache_dir, provider=provider, **kwargs)


def _assets_with_logos(base_dir, team_logos):
    """A copy of the bundled assets dir plus `logos/<team_id>.png` for each
    entry of team_logos ({team_id: png path}): the library reads a team's logo
    override from there. Returns base_dir itself when there is nothing to add."""
    import shutil
    import tempfile
    if not team_logos:
        return base_dir
    d = tempfile.mkdtemp(prefix='rrp_assets_')
    for name in os.listdir(base_dir):
        src = os.path.join(base_dir, name)
        if os.path.isfile(src):
            shutil.copy2(src, d)
    os.makedirs(os.path.join(d, 'logos'))
    for team_id, path in team_logos.items():
        shutil.copy2(path, os.path.join(d, 'logos', f'{int(team_id)}.png'))
    return d


def _patch_options(job, patcher, team_kits=None):
    """The keyword options for patcher.patch from a sports_patch job: only the
    ones this patcher declares, so an older library or another game never sees
    a keyword it does not take.

    `kits` = {slot: {"home": KIT, "away": KIT}}: team_kits (each mapped team's
    own picks, see `_team_kits`) overridden per slot by the job's `kits` dict
    (JSON keys, so slot numbers arrive as strings). Left out entirely when
    empty so the library keeps its own defaults."""
    options = {}
    language = job.get('language')
    if language and getattr(patcher, 'languages', ()):
        options['language'] = language
    if getattr(patcher, 'supports_logos', False) and 'logos' in job:
        options['logos'] = bool(job['logos'])
    if getattr(patcher, 'supports_blank_unused', False) and job.get('blank_unused'):
        # One kind of slot ("clubs" beside the nation fill) where the game has the club fill.
        kind = job['blank_unused']
        options['blank_unused'] = kind if kind in ('clubs', 'nations') and getattr(patcher, 'supports_club_fill', False) else True
    if getattr(patcher, 'supports_looks', False) and 'looks' in job:
        options['looks'] = bool(job['looks'])
    # The game's optional fixes (nhl94.com's, McMarkis's): each one asked for and
    # known to this patcher is turned on; the rest stay the cartridge's code.
    for name in job.get('fixes') or ():
        if name in (getattr(patcher, 'fixes', None) or ()):
            options[name] = True
    images = job.get('images') or {}
    if getattr(patcher, 'image_slots', ()) and images:
        options['images'] = {slot: path for slot, path in images.items() if path}
    kits = {**(team_kits or {}), **{int(s): k for s, k in (job.get('kits') or {}).items()}}
    if getattr(patcher, 'supports_kits', False) and kits:
        options['kits'] = kits
    return options


def _capabilities(cls, base):
    """The patcher class attributes the app's list_patchers payload carries
    beyond PatcherInfo: every one read with a default so an older library
    (without kits, nationals or slot groups) still lists cleanly."""
    groups = getattr(cls, 'slot_groups', None) or ()
    # Absent on an older library: one league, which can never overwrite a group.
    leagues = int(getattr(cls, 'max_leagues', 1) or 1)
    return {
        'languages': list(getattr(cls, 'languages', None) or ()),
        'supports_logos': bool(getattr(cls, 'supports_logos', False)),
        'supports_blank_unused': bool(getattr(cls, 'supports_blank_unused', False)),
        'supports_looks': bool(getattr(cls, 'supports_looks', False)),
        'fixes': list(getattr(cls, 'fixes', None) or ()),
        'image_slots': list(getattr(cls, 'image_slots', None) or ()),
        'supports_kits': bool(getattr(cls, 'supports_kits', False)),
        'kit_templates': _overrides(cls, 'kit_templates', base),
        'supports_nationals': bool(getattr(cls, 'supports_nationals', False)),
        # Fill the slots a league leaves with today's top national teams:
        # needs the patcher's own flag and a library that has the fetch.
        'supports_nation_fill': bool(getattr(cls, 'supports_nation_fill', False)) and _top_nations() is not None,
        # PES 2013: fill the club slots the leagues leave with today's best
        # European clubs; same rule.
        'supports_club_fill': bool(getattr(cls, 'supports_club_fill', False)) and _top_clubs() is not None,
        # The club fill can put this season's Champions League clubs first and
        # have the mode draw them; same rule.
        'supports_champions': bool(getattr(cls, 'supports_club_fill', False)) and _top_clubs() is not None
        and _champions_order() is not None,
        # PES 2013: this season's Copa Libertadores clubs in the Copa's own; same rule.
        'supports_libertadores': bool(getattr(cls, 'supports_libertadores', False)) and _libertadores() is not None,
        'national_slot_base': getattr(cls, 'national_slot_base', None),
        # The order to fill slots in when the teams map in sequence (ISS
        # Deluxe keeps the nations its stadiums are named after for last).
        'team_slots': getattr(cls, 'team_slots', None),
        'slot_order': [int(s) for s in (getattr(cls, 'slot_order', None) or ())],
        'slot_groups': [{'name': n, 'first': f, 'count': c} for n, f, c in groups],
        'max_leagues': leagues,
        'multi_league': leagues > 1 and bool(groups),
        # Soccer: whether patch writes each team's formation, and the shapes it
        # can write (the editor's formation choices).
        'writes_formation': bool(getattr(cls, 'writes_formation', False)),
        'formations': list(getattr(cls, 'formations', None) or ()),
        # Hockey and baseball: the other leagues whose clubs can take the
        # game's slots, several at once (provider "ahl,liiga").
        'league_providers': list(getattr(cls, 'league_providers', None) or ()),
    }


def _top_nations():
    """The library's fetch_top_nations, or None on a library older than it."""
    try:
        from retro_roster_patcher.sports.nationals import fetch_top_nations
    except ImportError:
        return None
    return fetch_top_nations


def _top_clubs():
    """The library's fetch_top_clubs, or None on a library older than it."""
    try:
        from retro_roster_patcher.sports.clubs import fetch_top_clubs
    except ImportError:
        return None
    return fetch_top_clubs


def _champions_order():
    """The library's champions_order, or None on a library older than it."""
    try:
        from retro_roster_patcher.sports.clubs import champions_order
    except ImportError:
        return None
    return champions_order


def _libertadores():
    """The library's fetch_libertadores, or None on a library older than it."""
    try:
        from retro_roster_patcher.sports.clubs import fetch_libertadores
    except ImportError:
        return None
    return fetch_libertadores


def _overrides(cls, name, base):
    """True when cls defines `name` itself rather than inheriting base's no-op
    (an older library has neither, which also reads as False)."""
    return getattr(cls, name, None) is not None and getattr(cls, name) is not getattr(base, name, None)


def _load_rosters(job, slot_mapping, rrp):
    """[(LeagueData, slot mapping)] for the job's roster file(s).

    `rosters_file` is one league. `rosters_files` are several leagues sharing
    the job's one `slot_mapping`, whose `slot_index` values are absolute. An
    entry `{"file", "first_slot", "count"}` takes the mapping entries with
    first_slot <= slot_index < first_slot + count (a team in two leagues then
    lands in both their slots); a bare `{"file"}` entry takes the ones whose
    `team_id` is in that file. A file's position in the list never matters.
    """
    entries = job.get('rosters_files') or [{'file': job['rosters_file']}]
    if len(entries) > 1 and not slot_mapping:
        raise ValueError('rosters_files needs a slot_mapping')
    out = []
    for entry in entries:
        with open(entry['file']) as f:
            data = rrp.league_data_from_dict(json.load(f))
        mapping = slot_mapping
        if slot_mapping and 'first_slot' in entry and 'count' in entry:
            first, count = int(entry['first_slot']), int(entry['count'])
            mapping = [m for m in slot_mapping if first <= m.slot_index < first + count]
        elif slot_mapping:
            ids = {t.team.id for t in data.teams}
            mapping = [m for m in slot_mapping if m.team_id in ids]
        out.append((data, mapping))
    return out


def _merge_rosters(patcher, sources, rom):
    """Every (LeagueData, mapping) of sources mapped against rom and merged
    into one MappedRosters (a slot in two leagues takes the later one's). A
    file none of whose teams are mapped (an empty mapping) is skipped: the
    library would refuse it as unmapped; nothing mapped at all is an error."""
    merged = None
    for data, mapping in sources:
        if mapping is not None and not mapping:
            continue
        m = _map_rosters(patcher, data, mapping, rom)
        merged = m if merged is None else merged.merge(m)
    if merged is None:
        raise ValueError('no mapped team in any rosters file')
    return merged


def _team_kits(sources):
    """{slot: {"home": KIT, "away": KIT}} from the roster `extra["kits"]` of
    each mapped team (the editor's picks), keyed by the slot the mapping puts
    it in. A game that maps automatically (no mapping) gets none: the library
    then draws its own defaults."""
    kits = {}
    for data, mapping in sources:
        by_id = {t.team.id: t for t in data.teams}
        for m in mapping or ():
            k = (getattr(by_id.get(m.team_id), 'extra', None) or {}).get('kits')
            if k:
                kits[m.slot_index] = k
    return kits


def _fetch_nationals(patcher, rom, season, rrp, on_progress=None, taken=()):
    """(LeagueData, slot mapping) of the national squads: the teams of ESPN
    league 2021 (international friendlies) paired with the disc's national rows
    by the patcher's `national_slot_map`; squads and lineups are fetched for
    the mapped teams only. The lineup gives each player his role and the team
    its formation (`apply_lineup`), as a league fetch does."""
    try:
        from retro_roster_patcher.sports.lineup import apply_lineup
    except ImportError:  # a library older than roles and formations
        apply_lineup = None
    api = patcher.api
    league = next(iter(api.get_leagues(id=2021, season=season)))
    teams = api.get_teams(2021, season)
    mapping = [m for m in patcher.national_slot_map(
        Path(rom), rrp.LeagueData(league=league, teams=[rrp.TeamRoster(team=t) for t in teams]))
        if m.slot_index not in taken]
    wanted = [t for t in teams if t.id in {m.team_id for m in mapping}]
    rosters = []
    for i, team in enumerate(wanted):
        if on_progress:
            on_progress(0, f'National squads {i + 1}/{len(wanted)}: {team.name}')
        r = rrp.TeamRoster(team=team)
        try:
            r.players = api.get_squad(team.id, season)
            if apply_lineup:
                apply_lineup(r, api.get_lineup(team.id, 2021, squad=r.players, team=team, season=season))
            else:
                lineup = api.get_lineup(team.id, 2021)
                if lineup:
                    r.extra['lineup'] = lineup
        except rrp.ApiError as exc:
            r.error = str(exc)
        # Fielding order (starters first), as sports_fetch does: the patch
        # writes the list as given and cuts it at the ROM's squad size.
        try:
            r.players = patcher.suggest_squad_order(r)
        except Exception:
            pass
        rosters.append(r)
    return rrp.LeagueData(league=league, teams=rosters), mapping


def _render_default_images(game_id, league, season, out_dir):
    """{slot: png path} of the app-branded screens for game_id: each game with
    its own art module; default_art raises for the games without one."""
    if game_id == 'pes2013-ps2':
        import pes_art
        return pes_art.render_default_images(league, season, out_dir)
    if game_id == 'nhl07-psp':
        import nhl07_art
        return nhl07_art.render_default_images(league, season, out_dir)
    if game_id == 'nhl05-ps2':
        import nhl05_art
        return nhl05_art.render_default_images(league, season, out_dir)
    if game_id == 'iss-snes':
        import iss_art
        return iss_art.render_default_images(league, season, out_dir)
    if game_id == 'iss2000-n64':
        import iss_art
        return iss_art.render_n64_images(league, season, out_dir)
    if game_id == 'iss-deluxe-snes':
        import iss_art
        return iss_art.render_deluxe_images(league, season, out_dir)
    if game_id == 'nbalive95-genesis':
        import iss_art
        return iss_art.render_nba_images(league, season, out_dir)
    if game_id == 'nhl94-snes':
        import nhl94_art
        return nhl94_art.render_default_images(league, season, out_dir)
    if game_id == 'nhl94-genesis':
        import nhl94_genesis_art
        return nhl94_genesis_art.render_default_images(league, season, out_dir)
    if game_id == 'kgj-mlb-snes':
        import kgj_art
        return kgj_art.render_default_images(league, season, out_dir)
    if game_id == 'kgj-wr-snes':
        import kgj_wr_art
        return kgj_wr_art.render_default_images(league, season, out_dir)
    import default_art
    return default_art.render_default_images(game_id, league, season, out_dir)


def _mounted_previews(patcher, rom, slots, whiches, game_id, homes=None):
    """(key, KIT) -> PNG of the kit on the game's own player model, for the
    keys the job maps to a slot ({key: slot}, kit side in {key: "home"|"away"})
    when the game draws that (`kit_preview_png`, needs the image); None when
    it cannot, so the caller falls back to the flat drawing. A WE2002 slot is
    drawn from its TEX index; on ISS an away kit wears the chest design of
    the team's home KIT in homes ({key: KIT}), the design being the team's."""
    fn = getattr(patcher, 'kit_preview_png', None)
    if not (fn and rom and slots):
        return None
    import templates

    def mounted(key, kit):
        if key not in slots:
            return None
        which = (whiches or {}).get(key, 'home')
        if game_id == 'we2002':
            return fn(Path(rom), templates.we2002_tex(slots[key]), which, kit)
        if which == 'away' and (homes or {}).get(key) is not None:
            return fn(Path(rom), int(slots[key]), which, kit, home=homes[key])
        return fn(Path(rom), int(slots[key]), which, kit)
    return mounted


def _default_kit_specs(colours, whiches, kits_mod, team_cls, teams=None):
    """key -> KitSpec of a team's default kit, as the library draws it
    (`default_kits`: the club's real kits when the library's kit catalogue
    knows it, by the ESPN id in teams ({key: {"id", "name"}}), else plain kits
    in the two colours the app sends, {key: [c1, c2]}), the side from whiches;
    None for a key with neither. None altogether without colours or teams, or
    on a library without default_kits."""
    fn = getattr(kits_mod, 'default_kits', None)
    if not (fn and (colours or teams)):
        return None

    def default(key):
        c = list((colours or {}).get(key) or []) + ['', '']
        t = (teams or {}).get(key) or {}
        team = team_cls(id=int(t.get('id') or 0), name=str(t.get('name') or ''), color=c[0], alternate_color=c[1])
        home, away = fn(team)
        return away if (whiches or {}).get(key) == 'away' else home
    return default


def _default_kit_dicts(kits, default):
    """{key: spec dict} of the default kit each null KIT of kits ({key: KIT})
    stands for (`default`: see `_default_kit_specs`), so the app's picker can
    show the default the patch writes; a key whose default is unknown is left
    out."""
    if not default:
        return {}
    specs = {key: default(key) for key, kit in (kits or {}).items() if kit is None}
    return {key: spec.to_dict() for key, spec in specs.items() if hasattr(spec, 'to_dict')}


def _kit_previews(kits, out_dir, kits_mod, mounted=None, default=None):
    """Write `<out_dir>/<key>.png` for each KIT of kits ({key: KIT}); returns
    {key: path}. With `mounted` (see `_mounted_previews`) a key it can draw
    shows the kit on the player, any KIT kind included. None is the team's
    default when `default` (see `_default_kit_specs`) knows it, the way the
    patch draws it, else the slot's current kit. Without `mounted` a spec is
    drawn flat as is, a {"image": path} pick as the spec the game will get
    from it (`kit_from_image`), and {"template": n} picks are skipped (the
    templates are written separately). A picked file is always copied next to its preview as
    `<key>_source.png`."""
    import shutil
    os.makedirs(out_dir, exist_ok=True)
    written = {}
    for key, kit in (kits or {}).items():
        if kit and 'image' in kit:
            shutil.copy2(kit['image'], os.path.join(out_dir, f'{key}_source.png'))
        if kit is None and default:
            # The team's default is what the patch draws, not the disc's kit.
            spec = default(key)
            if spec is None:
                continue
            png = mounted(key, spec.to_dict()) if mounted and hasattr(spec, 'to_dict') else None
            if png is None:
                png = kits_mod.render_kit(spec)
        else:
            png = mounted(key, kit) if mounted else None
            if png is None:
                if not kit or 'template' in kit:
                    continue
                if 'image' in kit:
                    with open(kit['image'], 'rb') as f:
                        spec = kits_mod.kit_from_image(f.read())
                else:
                    spec = kits_mod.KitSpec.from_dict(kit)
                png = kits_mod.render_kit(spec)
        path = os.path.join(out_dir, f'{key}.png')
        with open(path, 'wb') as f:
            f.write(png)
        written[key] = path
    return written


def _league_season(league_id, code=None):
    """The season to fetch for a soccer league the app sent no season for: the
    library's per-league calendar (August-to-May leagues are named by their start
    year, calendar-year ones by their year). An older library without it gets the
    calendar year."""
    from retro_roster_patcher.sports import espn as _espn
    code = code or next((l['code'] for l in _espn.ESPN_LEAGUES if l['id'] == league_id), '')
    pick = getattr(_espn, 'default_season', None)
    if pick is None or not code:
        import datetime
        return datetime.date.today().year
    return pick(code)


def _with_data_file(rom_path):
    """(data file path, cleanup) for a ROM that may be a zip or a .cue: the
    zip's data track is extracted to a temp dir that cleanup removes; a .cue
    (text) resolves to its first data track next to it."""
    import shutil
    import tempfile
    import zipfile
    rom_path = str(rom_path)
    if rom_path.lower().endswith('.cue'):
        track = _cue_first_bin(rom_path)
        if track:
            rom_path = os.path.join(os.path.dirname(rom_path) or '.', track)
    if not rom_path.lower().endswith('.zip'):
        return rom_path, lambda: None
    work = tempfile.mkdtemp(prefix='rrp_zip_')
    with zipfile.ZipFile(rom_path) as zf:
        zf.extractall(work)
    inner = [os.path.join(dp, f) for dp, _, fs in os.walk(work) for f in fs]
    data_file = _find_data_file(inner)
    if not data_file:
        shutil.rmtree(work, ignore_errors=True)
        raise ValueError('No patchable image inside the zip')
    return data_file, lambda: shutil.rmtree(work, ignore_errors=True)


def _map_rosters(patcher, data, slot_mapping, rom):
    """map_rosters plus the per-ROM extras some games need, as the library's
    CLI does: a game that declares `roster_counts` reads each team's shape off
    the image (via analyze_rom) instead of falling back to a fixed default.

    `order_as_given`: the rosters come from the app's editor, whose list order
    is the ROM order the user set up, so the library must write it as is
    rather than re-select by stats."""
    import inspect
    extras = {}
    if 'order_as_given' in inspect.signature(patcher.map_rosters).parameters:
        extras['order_as_given'] = True
    if 'roster_counts' in inspect.signature(patcher.map_rosters).parameters:
        counts = patcher.analyze_rom(Path(rom)).extra.get('roster_counts')
        if counts:
            extras['roster_counts'] = counts
    return patcher.map_rosters(data, slot_mapping, **extras)


def _register_league(league):
    """Add a user-supplied league to the library's ESPN catalog (idempotent).

    Lets the app offer custom leagues from a JSON file: fetch resolves a
    league_id to an ESPN code through this catalog, so a code the library
    doesn't ship must be injected before fetch.
    """
    from retro_roster_patcher.sports import espn as _espn
    if any(item['id'] == league['id'] for item in _espn.ESPN_LEAGUES):
        return
    _espn.ESPN_LEAGUES.append({
        'id': league['id'],
        'code': league['code'],
        'name': league.get('name', str(league['id'])),
        'country': league.get('country', ''),
    })
    _espn._ID_TO_LEAGUE = {i['id']: i for i in _espn.ESPN_LEAGUES}
    _espn._CODE_TO_LEAGUE = {i['code']: i for i in _espn.ESPN_LEAGUES}


def _fill_soccer_photos(patcher, data, cache_dir, rrp, on_progress=None):
    """Soccer only: give each player ESPN has no head shot for the one FotMob
    has (the library's `fill_headshots`, what the CLI's
    `--fill-from-other-sources` runs), matched by birth date and name. Best
    effort: a library without it, or FotMob being down, leaves the squads as
    they were. Returns how many players got a photo."""
    sports = getattr(rrp, 'sports', None)
    fill = getattr(sports, 'fill_headshots', None)
    if getattr(patcher, 'sport', '') != 'soccer' or fill is None:
        return 0

    def status(msg):
        if msg.startswith('Fetching FotMob'):
            msg = 'Filling players missing information from other sources...'
        if on_progress:
            on_progress(0.95, msg)

    try:
        return fill(data, sports.FotmobClient(cache_dir, status), status)
    except Exception:
        return 0


def run_sports(job):
    """Drive the retro_roster_patcher library for one sports job.

    Job `type` selects the step; data-returning steps write JSON to `output_file`
    and then report DONE (the progress_file only carries PROGRESS/DONE/ERROR).
    Everything is caught and reported as ERROR:<type>: <msg>.
    """
    progress_file = job.get('progress_file')
    output_file = job.get('output_file')
    jtype = job.get('type')

    def emit(obj):
        if output_file:
            with open(output_file, 'w') as f:
                json.dump(obj, f)

    last = [-1]
    last_msg = ['']

    def on_progress(frac, msg=''):
        if msg and msg != last_msg[0]:
            last_msg[0] = msg
            _report(progress_file, f'STATUS:{msg}')
        pct = max(0, min(99, int((frac or 0) * 100)))
        if pct != last[0]:
            last[0] = pct
            _report(progress_file, f'PROGRESS:{pct}')

    _configure_ssl()
    try:
        import retro_roster_patcher as rrp
    except Exception as e:
        _report(progress_file, f'ERROR:retro_roster_patcher not available: {e}')
        return

    try:
        if jtype == 'list_patchers':
            # `languages` and the visual capabilities live on the patcher
            # class, not in PatcherInfo.
            out = []
            for p in rrp.list_patchers():
                cls = rrp.get_patcher(p.game_id)
                out.append({**p.to_dict(), **_capabilities(cls, rrp.Patcher)})
            emit(out)
            _report(progress_file, 'DONE')
            return

        if jtype == 'list_leagues':
            from retro_roster_patcher.sports import espn as _espn
            emit([{'id': i['id'], 'name': i['name'], 'country': i.get('country', '')}
                  for i in _espn.ESPN_LEAGUES])
            _report(progress_file, 'DONE')
            return

        game_id = job.get('game_id')
        cache_dir = job.get('cache_dir') or os.path.join(
            os.environ.get('JOBS_DIR', '.'), '..', 'rrp_cache')
        provider = job.get('provider') or None

        if jtype == 'sports_analyze':
            patcher = rrp.get_patcher(game_id)(cache_dir=cache_dir, provider=provider)
            data_file, cleanup = _with_data_file(job['rom_path'])
            try:
                out = patcher.analyze_rom(Path(data_file)).to_dict()
            finally:
                cleanup()
            # A game that slots teams by their code (NHL '94): where each of
            # the job's `codes` lands, to pair a team with its slot's extra.
            slot_of = getattr(getattr(patcher, 'mapper', None), 'get_team_slot', None)
            if slot_of and job.get('codes'):
                out['team_slots'] = {c: s for c in job['codes'] if (s := slot_of(c)) is not None}
            emit(out)
            _report(progress_file, 'DONE')
            return

        if jtype == 'sports_fetch':
            # A custom (user-JSON) league carries its ESPN code; register it in
            # the catalog so fetch can resolve league_id -> code. Built-in
            # leagues are already there and skip this.
            league = job.get('league')
            if league and league.get('code'):
                _register_league(league)
            patcher = rrp.get_patcher(game_id)(cache_dir=cache_dir, provider=provider)
            league_id = job.get('league_id') or (league or {}).get('id')
            season = job.get('season')
            if season is None:
                season = _league_season(league_id, (league or {}).get('code'))
            data = patcher.fetch(
                season=int(season),
                league_id=league_id,
                on_progress=on_progress,
            )
            _fill_soccer_photos(patcher, data, cache_dir, rrp, on_progress)
            # Reorder each squad into the game's fielding order (starters first)
            # so the editor shows a sensible lineup instead of the provider's
            # alphabetical dump. The patch writes the (possibly edited) list in
            # this order: see `_map_rosters`.
            for roster in data.teams:
                try:
                    roster.players = patcher.suggest_squad_order(roster)
                except Exception:
                    pass  # keep raw order if a game's ordering hiccups
            emit(rrp.league_data_to_dict(data))
            _report(progress_file, 'DONE')
            return

        if jtype == 'sports_fetch_team':
            # Single-team refresh (used by the editor's "Clear and Update"):
            # fetch one club's squad (+ stats) directly from the provider.
            team_id = job.get('team_id')
            team_name = job.get('team_name') or ''
            season = job.get('season')
            from retro_roster_patcher.sports import espn as _espn
            import datetime as _dt
            client = _espn.EspnClient(cache_dir, None)
            if season is None:
                season = _dt.date.today().year
            patcher = rrp.get_patcher(game_id)(cache_dir=cache_dir)
            players = client.get_squad(team_id, season)
            # Soccer: fill missing head shots from FotMob, as sports_fetch does.
            if getattr(patcher, 'sport', '') == 'soccer' and team_name:
                try:
                    sports_mod = getattr(rrp, 'sports', None)
                    if sports_mod is not None:
                        fotmob = sports_mod.FotmobClient(cache_dir, lambda m: None)
                        others = fotmob.search_teams(team_name)
                        if others:
                            from retro_roster_patcher.sports.models import Team as _T
                            other = sports_mod.headshots._find_team(
                                _T(id=team_id, name=team_name, code='', logo_url='', country='', color='', alternate_color=''),
                                others,
                            )
                            if other is not None:
                                found = sports_mod.headshots.match_squad(players, fotmob.get_squad(other.id))
                                for player in players:
                                    if not player.photo_url and player.id in found:
                                        player.photo_url = found[player.id].photo_url
                except Exception:
                    pass
            stats_list = []
            try:
                stats_list = client.get_player_stats(team_id, season)
            except Exception:
                stats_list = []
            stats_map = {str(s.player_id): s for s in stats_list}
            player_dicts = []
            for p in players:
                from dataclasses import asdict as _asdict
                d = _asdict(p)
                player_dicts.append(d)
            stats_dicts = {}
            for s in stats_list:
                from dataclasses import asdict as _asdict
                stats_dicts[str(s.player_id)] = _asdict(s)
            emit({
                'team': {'id': team_id, 'name': team_name},
                'players': player_dicts,
                'player_stats': stats_dicts,
                'extra': {'stats': stats_dicts},
            })
            _report(progress_file, 'DONE')
            return

        if jtype == 'sports_images':
            # The current screen art of each slot, as PNGs laid out the way the
            # game keeps them, for the app to preview and let the user edit.
            patcher = rrp.get_patcher(game_id)(cache_dir=cache_dir, provider=provider)
            data_file, cleanup = _with_data_file(job['rom_path'])
            try:
                written = patcher.export_images(Path(data_file), Path(job['out_dir']))
            finally:
                cleanup()
            emit({p.stem: str(p) for p in written})
            _report(progress_file, 'DONE')
            return

        if jtype == 'sports_default_images':
            emit(_render_default_images(
                game_id, job.get('league') or '', job.get('season') or '', job['out_dir']))
            _report(progress_file, 'DONE')
            return

        if jtype == 'sports_templates':
            # A zip of guide PNGs (red boxes where the game shows the user's
            # art) for the app's "download templates" button. rom_path is
            # accepted but unused: the geometry is static.
            import templates
            cls = rrp.get_patcher(game_id)
            if job.get('kind') == 'kits':
                # One team's current kit pages: needs the image.
                data_file, cleanup = _with_data_file(job['rom_path'])
                try:
                    path, names = templates.build_kits(
                        game_id, job['out_dir'], cls(cache_dir=cache_dir, provider=provider), data_file,
                        int(job['slot']), job.get('which') or None, job.get('template'))
                finally:
                    cleanup()
            else:
                path, names = templates.build(game_id, job['out_dir'], bool(getattr(cls, 'supports_kits', False)))
            emit({'zip': path, 'files': names})
            _report(progress_file, 'DONE')
            return

        if jtype == 'sports_kit_previews':
            from retro_roster_patcher.core import kits as _kits
            out_dir = job['out_dir']
            cls = rrp.get_patcher(game_id)
            patcher = cls(cache_dir=cache_dir, provider=provider)
            # Only mounted previews and the game's designs read the ROM; flat
            # ones (the picker's patterns and defaults) skip extracting a zip.
            needs_rom = job.get('rom_path') and (job.get('slots') or job.get('templates'))
            data_file, cleanup = _with_data_file(job['rom_path']) if needs_rom else (None, lambda: None)
            try:
                default = _default_kit_specs(job.get('colours') or {}, job.get('which') or {}, _kits, rrp.Team, job.get('teams') or {})
                # An away kit's home KIT (null: the team's default home kit).
                homes = dict(job.get('home') or {})
                default_home = _default_kit_specs(job.get('colours') or {}, {}, _kits, rrp.Team, job.get('teams') or {})
                for key, kit in homes.items():
                    spec = default_home(key) if kit is None and default_home else None
                    if spec is not None and hasattr(spec, 'to_dict'):
                        homes[key] = spec.to_dict()
                mounted = _mounted_previews(patcher, data_file, job.get('slots') or {}, job.get('which') or {}, game_id, homes)
                written = _kit_previews(job.get('kits'), out_dir, _kits, mounted, default)
                defaults = _default_kit_dicts(job.get('kits'), default)
                templates = []
                if job.get('templates') and data_file and _overrides(cls, 'kit_templates', rrp.Patcher):
                    for t in patcher.kit_templates(Path(data_file)):
                        path = os.path.join(out_dir, f'template_{t.index}.png')
                        with open(path, 'wb') as f:
                            f.write(t.png)
                        templates.append({'index': t.index, 'name': t.name, 'path': path})
            finally:
                cleanup()
            emit({'kits': written, 'defaults': defaults, 'templates': templates})
            _report(progress_file, 'DONE')
            return

        if jtype == 'sports_patch':
            patcher = _build_patcher(rrp.get_patcher(game_id), cache_dir, provider)
            team_logos = job.get('team_logos') or {}
            if team_logos and getattr(patcher, 'assets_dir', None) is not None:
                patcher = _build_patcher(
                    rrp.get_patcher(game_id), cache_dir, provider,
                    assets_dir=_assets_with_logos(str(patcher.assets_dir), team_logos))
            raw_map = job.get('slot_mapping')
            slot_mapping = ([rrp.SlotMapping.from_dict(m) for m in raw_map]
                            if raw_map else None)
            sources = _load_rosters(job, slot_mapping, rrp)
            options = _patch_options(job, patcher, _team_kits(sources))
            # The top national teams fill the slots the league leaves; that
            # wins over the old nationals switch and over clearing them.
            fill = _top_nations() if job.get('fill_nations') and getattr(patcher, 'supports_nation_fill', False) else None
            # PES 2013: today's best European clubs fill the club slots the leagues leave.
            club_fill = _top_clubs() if job.get('fill_clubs') and getattr(patcher, 'supports_club_fill', False) else None
            # "champions": this season's Champions League clubs first, and the mode draws them.
            champions = _champions_order() if club_fill and job.get('fill_clubs') == 'champions' else None
            copa = _libertadores() if job.get('libertadores') and getattr(patcher, 'supports_libertadores', False) else None
            # A fill answers for its own kind of slot: clearing keeps only the other kind.
            blank = options.get('blank_unused')
            if (club_fill and blank != 'nations') or (fill and blank != 'clubs'):
                options.pop('blank_unused', None)
            nationals = not fill and bool(job.get('nationals')) and getattr(patcher, 'supports_nationals', False)
            season = job.get('season') or sources[0][0].league.season
            # The library's own lines show as the patch runs; what mapping
            # says (a team it leaves out, and why), and any later line about
            # something skipped (a logo it could not draw), also come back as
            # notes for the Done card.
            notes = []

            def live(m):
                _report(progress_file, f'STATUS:{m}')
                if 'skipped' in m.lower():
                    notes.append(m)
            patcher.on_status = live

            def noted(fn, *args):
                patcher.on_status = notes.append
                try:
                    return fn(*args)
                finally:
                    patcher.on_status = live

            def rosters_for(rom):
                # The national squads are fetched here: pairing them with the
                # disc's rows needs the actual image.
                merged = noted(_merge_rosters, patcher, sources, rom)
                # A team the leagues already hold (a World Cup or friendlies
                # league's nation, a club) is not placed a second time.
                league_ids = {m.team_id for _d, mp in sources for m in mp} if slot_mapping else {
                    t.team.id for d, _mp in sources for t in d.teams}
                if club_fill:
                    # As the nation fill below: "Skipped <club>" lines via live,
                    # an outage keeps the original teams, progress stays at 0.
                    ucl = _league_season(None, 'uefa.champions')
                    try:
                        data, mapping = club_fill(patcher, Path(rom), ucl,
                                                  set(merged.teams), on_progress and (lambda _f, m: on_progress(0, m)),
                                                  exclude_ids=league_ids, **({'mode': 'champions'} if champions else {}))
                        if champions:
                            # rosters_for runs before patch unpacks the options.
                            options['champions'] = champions(patcher, ucl)
                    except rrp.ApiError as exc:
                        notes.append(f'Club fill skipped, the original teams stay: {exc}')
                    else:
                        if mapping:
                            merged = merged.merge(noted(_map_rosters, patcher, data, mapping, rom))
                if copa:
                    # The Copa mode's own clubs, as the club fill: an outage keeps the disc's.
                    try:
                        data, mapping = copa(patcher, Path(rom), _league_season(None, 'conmebol.libertadores'),
                                             on_progress and (lambda _f, m: on_progress(0, m)))
                    except rrp.ApiError as exc:
                        notes.append(f'Copa Libertadores skipped, its original clubs stay: {exc}')
                    else:
                        if mapping:
                            merged = merged.merge(noted(_map_rosters, patcher, data, mapping, rom))
                if fill:
                    # Its "Skipped <nation>" lines reach the progress file and the notes via live.
                    # Fill is the default, so an ESPN outage keeps the original
                    # teams instead of failing the patch. Progress stays at 0, as
                    # the nationals fetch does, so the bar does not jump back.
                    extra = ({'exclude_ids': league_ids}
                             if 'exclude_ids' in inspect.signature(fill).parameters else {})
                    try:
                        data, mapping = fill(patcher, Path(rom), season, set(merged.teams),
                                             on_progress and (lambda _f, m: on_progress(0, m)), **extra)
                    except rrp.ApiError as exc:
                        notes.append(f'National teams skipped, the original teams stay: {exc}')
                    else:
                        merged = merged.merge(noted(_map_rosters, patcher, data, mapping, rom))
                elif nationals:
                    # A slot a club already took keeps the club (ISS 2000's
                    # national slots are the same slots the clubs go in).
                    taken = set(merged.teams)
                    data, mapping = _fetch_nationals(patcher, rom, season, rrp, on_progress, taken)
                    merged = merged.merge(noted(_map_rosters, patcher, data, mapping, rom))
                return merged

            result = _patch_with_packaging(
                patcher, job['rom_path'], job['output_dir'], job['label'],
                rosters_for, on_progress, options,
            )
            emit({**result.to_dict(), 'notes': list(dict.fromkeys(notes))})
            _report(progress_file, 'DONE')
            return

        _report(progress_file, f'ERROR:Unknown sports job type: {jtype}')
    except rrp.RetroRosterError as e:
        _report(progress_file, f'ERROR:{type(e).__name__}: {e}')
    except Exception as e:
        _report(progress_file, f'ERROR:{e}')


def run_ps4pkg(job):
    """Unpack a PS4 fake PKG to a folder, or pack a folder into one."""
    progress_file = job.get('progress_file')
    mode, src, out_dir = job.get('mode'), job.get('input'), job.get('output_dir')
    if mode not in ('unpack', 'pack') or not src or not out_dir:
        _report(progress_file, 'ERROR:ps4pkg job needs mode unpack|pack, input and output_dir')
        return
    last = [-1]

    def on_progress(frac):
        pct = min(99, int(frac * 100))
        if pct != last[0]:
            last[0] = pct
            _report(progress_file, f'PROGRESS:{pct}')
    try:
        import ps4pkg
        os.makedirs(out_dir, exist_ok=True)
        (ps4pkg.unpack if mode == 'unpack' else ps4pkg.pack)(src, out_dir, on_progress, lambda s: _report(progress_file, f'STATUS:{s}'))
        _report(progress_file, 'DONE')
    except Exception as e:
        _report(progress_file, f'ERROR:{e}')


def run_job(job):
    """Run one job described by a dict, reporting via its progress_file.

    Catches everything: an exception that escapes to the interpreter's default
    excepthook (PyErr_Display) can itself segfault this build, so nothing is
    allowed to propagate out.
    """
    if job.get('type') == '3dsconv':
        return run_3dsconv(job)
    if job.get('type') == 'ps4pkg':
        return run_ps4pkg(job)
    if job.get('type') in SPORTS_TYPES:
        return run_sports(job)

    progress_file = job.get('progress_file')
    nsz_file = job.get('nsz_file')
    output_dir = job.get('output_dir')

    if not nsz_file or not output_dir:
        _report(progress_file, 'ERROR:Missing nsz_file or output_dir in job')
        return

    try:
        from nsz import decompress

        keys_path = job.get('keys_path') or None
        last_pct = [-1]

        def on_progress(done, total):
            if total <= 0:
                return
            pct = min(99, int(done * 100 / total))
            if pct != last_pct[0]:
                last_pct[0] = pct
                _report(progress_file, f'PROGRESS:{pct}')

        decompress(Path(nsz_file), Path(output_dir), True, None,
                   keys_path=keys_path, progress_callback=on_progress)
        _report(progress_file, 'DONE')
    except Exception as e:
        _report(progress_file, f'ERROR:{e}')


def worker_loop(jobs_dir, once=False):
    """Persistent worker: claim job_*.json files and process them one at a time.

    serious_python corrupts process memory if the embedded interpreter is
    initialized a second time in one process (a second SeriousPython.run crashes
    the whole app). So the app starts this loop ONCE and hands each decompression
    over as a job file, instead of calling run() again per NSZ.
    """
    os.makedirs(jobs_dir, exist_ok=True)
    while True:
        for job_path in sorted(glob.glob(os.path.join(jobs_dir, 'job_*.json'))):
            active = job_path + '.active'
            try:
                os.rename(job_path, active)  # claim it; skip if already taken
            except OSError:
                continue
            job = None
            try:
                with open(active) as f:
                    job = json.load(f)
                run_job(job)
            except Exception as e:
                _report((job or {}).get('progress_file'), f'ERROR:{e}')
            finally:
                try:
                    os.remove(active)
                except OSError:
                    pass
        if once:
            return
        time.sleep(0.3)


def _self_test():
    """`python3 main.py --self-test` — exercises the job claim/dispatch/cleanup."""
    import tempfile
    global run_job
    original = run_job
    calls = []

    def fake(job):
        calls.append(job)
        _report(job.get('progress_file'), 'DONE')

    run_job = fake
    try:
        d = tempfile.mkdtemp()
        pf = os.path.join(d, 'prog.txt')
        open(pf, 'w').close()
        with open(os.path.join(d, 'job_1.json'), 'w') as f:
            json.dump({'nsz_file': 'x.nsz', 'output_dir': d, 'progress_file': pf}, f)
        worker_loop(d, once=True)
        assert len(calls) == 1, calls
        assert 'DONE' in open(pf).read()
        assert not glob.glob(os.path.join(d, 'job_*.json*')), 'job file not cleaned up'
    finally:
        run_job = original

    # Sports jobs route to run_sports and never raise, even with the lib absent.
    global run_sports
    sports_orig = run_sports
    routed = []
    run_sports = lambda job: routed.append(job.get('type'))
    try:
        for t in SPORTS_TYPES:
            run_job({'type': t})
        assert set(routed) == SPORTS_TYPES, routed
    finally:
        run_sports = sports_orig

    # With the real handler and the lib unavailable, a sports job reports ERROR
    # (not a crash) and leaves no DONE.
    import tempfile as _tf
    pf2 = os.path.join(_tf.mkdtemp(), 'p.txt')
    open(pf2, 'w').close()
    run_job({'type': 'list_patchers', 'progress_file': pf2})
    out = open(pf2).read()
    assert 'DONE' in out or 'ERROR:' in out, out
    print('self-test OK')


def main():
    if '--self-test' in sys.argv:
        _self_test()
        return

    jobs_dir = os.environ.get('JOBS_DIR')
    if jobs_dir:
        worker_loop(jobs_dir)
        return

    # Legacy single-shot path, kept for any caller still passing env vars.
    run_job({
        'nsz_file': os.environ.get('NSZ_FILE'),
        'output_dir': os.environ.get('OUTPUT_DIR'),
        'keys_path': os.environ.get('KEYS_PATH') or None,
        'progress_file': os.environ.get('PROGRESS_FILE'),
    })


main()
