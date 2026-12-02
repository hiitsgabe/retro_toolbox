import 'dart:io';

import 'package:retro_toolbox/utils/handheld.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:retro_toolbox/providers/download_provider.dart';
import 'package:retro_toolbox/providers/task_queue_provider.dart';
import 'package:retro_toolbox/providers/game_state_provider.dart';
import 'package:retro_toolbox/providers/settings_provider.dart';
import 'package:retro_toolbox/widgets/footer/task_panel_modal.dart';
import 'package:retro_toolbox/screens/console_grid_screen.dart';
import 'package:retro_toolbox/screens/console_info_screen.dart';
import 'package:retro_toolbox/screens/launcher_wizard_screen.dart';
import 'package:retro_toolbox/screens/link_download_screen.dart';
import 'package:retro_toolbox/screens/sports_grid_screen.dart';
import 'package:retro_toolbox/screens/menu_grid_screen.dart';
import 'package:retro_toolbox/screens/settings_screen.dart';
import 'package:retro_toolbox/screens/about_screen.dart';
import 'package:retro_toolbox/screens/setup_wizard_screen.dart';
import 'package:retro_toolbox/screens/tinfoil_server_screen.dart';
import 'package:retro_toolbox/screens/jdkv_server_screen.dart';
import 'package:retro_toolbox/screens/smb_screen.dart';
import 'package:retro_toolbox/screens/ftp_screen.dart';
import 'package:retro_toolbox/screens/nsz_decompress_screen.dart';
import 'package:retro_toolbox/screens/ps4_pkg_screen.dart';
import 'package:retro_toolbox/screens/steam_shortcut_screen.dart';
import 'package:retro_toolbox/screens/add_catalog_source_screen.dart';
import 'package:retro_toolbox/screens/collection_clean_screen.dart';
import 'package:retro_toolbox/screens/file_explorer_screen.dart';
import 'package:retro_toolbox/screens/rar_decompress_screen.dart';
import 'package:retro_toolbox/services/archive_extract_service.dart';
import 'package:retro_toolbox/screens/cia_convert_screen.dart';
import 'package:retro_toolbox/screens/m3u_screen.dart';
import 'package:retro_toolbox/screens/chd_convert_screen.dart';
import 'package:retro_toolbox/screens/rts_server_screen.dart';
import 'package:retro_toolbox/screens/fbi_server_screen.dart';
import 'package:retro_toolbox/screens/fpkgi_server_screen.dart';
import 'package:retro_toolbox/screens/save_sync_screen.dart';
import 'package:retro_toolbox/theme/style_tokens.dart';
import 'package:retro_toolbox/widgets/menu_grid/menu_grid.dart';
import 'package:retro_toolbox/widgets/pixel_icon/pixel_icons.dart';

/// Root 3DS-style grid: the app's home screen. Owns the first-run setup wizard.
class MenuScreen extends ConsumerStatefulWidget {
  const MenuScreen({super.key});

  /// Android only, like before it left Tools. Tests flip it, the host platform is Linux.
  @visibleForTesting
  static bool? saveSyncShownForTest;

  @override
  ConsumerState<MenuScreen> createState() => _MenuScreenState();
}

class _MenuScreenState extends ConsumerState<MenuScreen> {
  @override
  void initState() {
    super.initState();
    // Start listening to the downloader at boot: downloads the OS resumed after
    // a crash must reach the task manager before any games screen opens.
    ref.read(downloadProvider);
    // Downloads that were still waiting in the queue come back the same way.
    ref.read(taskQueueProvider);
  }

  void _push(Widget screen) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));

  /// First time into the Games Library, run the setup wizard to configure a
  /// catalog; after that (or once seen) go straight to the console grid. Keeps
  /// setup out of app boot so the rest of the app is usable immediately.
  Future<void> _openGamesLibrary() async {
    final prefs = await SharedPreferences.getInstance();
    final seen = prefs.getBool(SetupWizardScreen.seenKey) ?? false;
    if (!mounted) return;
    await enterGamesLibrary(Navigator.of(context), seen: seen);
  }

  @override
  Widget build(BuildContext context) {
    // Game states (not queue entries): downloads resumed after a restart have
    // no queue entry but still need the Tasks tile.
    final activeTasks = ref.watch(gameStateManagerProvider.select((m) => m.values.where((g) => g.isActive).length));
    // Opt-in (Settings): everything that browses a catalog or downloads games.
    final library = ref.watch(settingsProvider.select((s) => s.isLibraryEnabled));
    // Extra console servers, each with its own opt-in switch.
    final tinfoil = ref.watch(settingsProvider.select((s) => s.isTinfoilEnabled));
    final fbi = ref.watch(settingsProvider.select((s) => s.isFbiEnabled));
    final fpkgi = ref.watch(settingsProvider.select((s) => s.isFpkgiEnabled));

    final tiles = [
      if (library)
        MenuTile(
          id: 'games',
          label: 'Games Library',
          area: AppArea.games,
          pixelIcon: PixelIcons.games,
          icon: Icons.download,
          accentColor: const Color(0xFF2E6DB4),
          onTap: _openGamesLibrary,
        ),
      if (MenuScreen.saveSyncShownForTest ?? Platform.isAndroid)
        MenuTile(
          id: 'save-sync',
          label: 'Save Sync',
          area: AppArea.saves,
          pixelIcon: PixelIcons.saves,
          icon: Icons.sync,
          accentColor: const Color(0xFF2E7D5B),
          badge: 'ALPHA',
          onTap: () => _push(const SaveSyncScreen()),
        ),
      MenuTile(
        id: 'servers',
        label: 'Servers',
        area: AppArea.servers,
        pixelIcon: PixelIcons.servers,
        icon: Icons.dns,
        accentColor: const Color(0xFF167C80),
        onTap: () => _push(MenuGridScreen(title: 'Servers', menuId: 'servers', tiles: [
          // Tinfoil, FBI and FPKGi are opt-in (Settings → Extra servers); the
          // handheld keeps the pure-Dart servers that make sense there.
          if (tinfoil && !Handheld.current)
            MenuTile(
              id: 'tinfoil',
              label: 'Tinfoil Server',
              area: AppArea.servers,
              pixelIcon: PixelIcons.tinfoil,
              icon: Icons.cloud_upload,
              accentColor: const Color(0xFF167C80),
              onTap: () => _push(TinfoilServerScreen()),
            ),
          if (!Handheld.current)
            MenuTile(
              id: 'jdkv',
              label: 'JDKV Server',
              area: AppArea.servers,
              pixelIcon: PixelIcons.jdkv,
              icon: Icons.folder_shared,
              accentColor: const Color(0xFF2E7D5B),
              onTap: () => _push(const JdkvServerScreen()),
            ),
          MenuTile(
            id: 'smb',
            label: 'SMB Share',
            area: AppArea.servers,
            pixelIcon: PixelIcons.smb,
            icon: Icons.folder_open,
            accentColor: const Color(0xFF7A5CA8),
            onTap: () => _push(const SmbScreen()),
          ),
          MenuTile(
            id: 'ftp',
            label: 'FTP',
            area: AppArea.servers,
            pixelIcon: PixelIcons.ftp,
            icon: Icons.cloud_sync,
            accentColor: const Color(0xFFB4632E),
            onTap: () => _push(const FtpScreen()),
          ),
          MenuTile(
            id: 'rts',
            label: 'Retro Tools Server',
            area: AppArea.servers,
            pixelIcon: PixelIcons.rts,
            icon: Icons.dns_rounded,
            accentColor: const Color(0xFF167C80),
            onTap: () => _push(const RtsServerScreen()),
          ),
          if (fbi && !Handheld.current)
            MenuTile(
              id: 'fbi',
              label: 'FBI Server',
              area: AppArea.servers,
              pixelIcon: PixelIcons.fbi,
              icon: Icons.install_mobile,
              accentColor: const Color(0xFF9C4DA0),
              onTap: () => _push(const FbiServerScreen()),
            ),
          if (fpkgi && !Handheld.current)
            MenuTile(
              id: 'fpkgi',
              label: 'FPKGi Server',
              area: AppArea.servers,
              pixelIcon: PixelIcons.fpkgi,
              icon: Icons.install_desktop,
              accentColor: const Color(0xFF0A5BB0),
              onTap: () => _push(const FpkgiServerScreen()),
            ),
        ])),
      ),
      MenuTile(
        id: 'tools',
        label: 'Tools',
        area: AppArea.tools,
        pixelIcon: PixelIcons.tools,
        icon: Icons.build,
        accentColor: const Color(0xFFE56717),
        onTap: () => _push(MenuGridScreen(title: 'Tools', menuId: 'tools', tiles: [
          if (Handheld.current)
            MenuTile(
              id: 'console-info',
              label: 'Console Info',
              area: AppArea.tools,
              pixelIcon: PixelIcons.consoleInfo,
              icon: Icons.memory,
              accentColor: const Color(0xFF3B6FB5),
              onTap: () => _push(const ConsoleInfoScreen()),
            ),
          if (Handheld.current)
            MenuTile(
              id: 'link-download',
              label: 'Download from link',
              area: AppArea.tools,
              pixelIcon: PixelIcons.link,
              icon: Icons.link,
              accentColor: const Color(0xFF2E7D5B),
              onTap: () => _push(const LinkDownloadScreen()),
            ),
          if (!Handheld.current)
            MenuTile(
              id: 'nsz',
              label: 'NSZ Decompress',
              area: AppArea.tools,
              pixelIcon: PixelIcons.nsz,
              icon: Icons.unarchive,
              accentColor: const Color(0xFFE56717),
              onTap: () => _push(const NszDecompressScreen()),
            ),
          if (!Handheld.current)
            MenuTile(
              id: 'steam',
              label: 'Steam Shortcuts',
              area: AppArea.tools,
              pixelIcon: PixelIcons.steam,
              icon: Icons.videogame_asset,
              accentColor: const Color(0xFF3B6FB5),
              onTap: () => _push(SteamShortcutScreen()),
            ),
          if (library)
            MenuTile(
                id: 'catalog-source',
                label: 'New Catalog Source',
                area: AppArea.tools,
                pixelIcon: PixelIcons.catalogSource,
                icon: Icons.playlist_add,
                accentColor: const Color(0xFF2E7D5B),
                onTap: () => _push(const AddCatalogSourceScreen())),
          MenuTile(
              id: 'collection-clean',
              label: 'Collection Clean',
              area: AppArea.tools,
              pixelIcon: PixelIcons.clean,
              icon: Icons.cleaning_services,
              accentColor: const Color(0xFF9C4DA0),
              onTap: () => _push(const CollectionCleanScreen())),
          MenuTile(
            id: 'file-explorer',
            label: 'File Explorer',
            area: AppArea.tools,
            pixelIcon: PixelIcons.explorer,
            icon: Icons.folder_copy,
            accentColor: const Color(0xFF2E7D5B),
            onTap: () => _push(const FileExplorerScreen()),
          ),
          if (!Handheld.current || ArchiveExtractService.rarSupported())
            MenuTile(
              id: 'rar',
              label: 'Rar Decompress',
              area: AppArea.tools,
              pixelIcon: PixelIcons.rar,
              icon: Icons.folder_zip,
              accentColor: const Color(0xFFB4632E),
              onTap: () => _push(const RarDecompressScreen()),
            ),
          MenuTile(
            id: 'm3u',
            label: 'M3U Playlists',
            area: AppArea.tools,
            pixelIcon: PixelIcons.m3u,
            icon: Icons.playlist_play,
            accentColor: const Color(0xFF3B6FB5),
            onTap: () => _push(const M3uScreen()),
          ),
          if (!Handheld.current)
            MenuTile(
              id: 'chd',
              label: 'CHD Converter',
              area: AppArea.tools,
              pixelIcon: PixelIcons.chd,
              icon: Icons.compress,
              accentColor: const Color(0xFF167C80),
              onTap: () => _push(const ChdConvertScreen()),
            ),
          if (!Handheld.current)
            MenuTile(
              id: 'cia',
              label: '3DS → CIA',
              area: AppArea.tools,
              pixelIcon: PixelIcons.cia,
              icon: Icons.sd_card,
              accentColor: const Color(0xFF9C4DA0),
              onTap: () => _push(const CiaConvertScreen()),
            ),
          MenuTile(
            id: 'ps4-pkg',
            label: 'PS4 PKG',
            area: AppArea.tools,
            pixelIcon: PixelIcons.fpkgi,
            icon: Icons.inventory_2,
            accentColor: const Color(0xFF3B6FB5),
            onTap: () => _push(const Ps4PkgScreen()),
          ),
        ])),
      ),
      MenuTile(
        id: 'sports',
        label: 'Sports',
        area: AppArea.sports,
        pixelIcon: PixelIcons.sports,
        icon: Icons.sports_esports,
        accentColor: const Color(0xFF2E9E4F),
        onTap: () => _push(const SportsGridScreen()),
      ),
      MenuTile(
        id: 'settings',
        label: 'Settings',
        area: AppArea.settings,
        pixelIcon: PixelIcons.settings,
        icon: Icons.settings,
        accentColor: const Color(0xFF55606E),
        onTap: () => _push(const SettingsScreen(consoleId: null)),
      ),
      MenuTile(
        id: 'about',
        label: 'About',
        area: AppArea.info,
        pixelIcon: PixelIcons.info,
        icon: Icons.info_outline,
        accentColor: const Color(0xFF6C4AB6),
        onTap: () => _push(AboutScreen()),
      ),
    ];

    // Task manager surfaces as a menu tile only while work is running.
    if (activeTasks > 0) {
      tiles.insert(
        0,
        MenuTile(
          id: MenuTile.tasksId,
          label: 'Tasks ($activeTasks)',
          area: AppArea.tasks,
          pixelIcon: PixelIcons.tasks,
          icon: Icons.sync,
          accentColor: const Color(0xFF8A5CF0),
          onTap: () => TaskPanelModal.show(context),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        centerTitle: true,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset('assets/icon.png', height: 30),
            const SizedBox(width: 10),
            // The app's name keeps its own face in every style.
            const Text('Retro Toolbox', style: TextStyle(fontFamily: StyleTokens.displayFont, fontWeight: FontWeight.w600)),
          ],
        ),
      ),
      body: MenuGrid(menuId: 'home', tiles: tiles),
    );
  }
}

/// The way into the Games Library: the setup wizard on the first visit, the
/// launcher wizard when the setup's Finish asked for it, then the console
/// grid. The setup only pops with that answer: a route it pushed on Finish
/// would be the one its own pop removes, and one pushed after the pop would
/// have a dead context. A Home press during a wizard closes it and opens the
/// grid itself, so the grid is pushed only when it is not on top already.
/// The builders are for tests.
Future<void> enterGamesLibrary(
  NavigatorState nav, {
  required bool seen,
  WidgetBuilder setup = _setup,
  WidgetBuilder launcher = _launcherWizard,
  WidgetBuilder grid = _grid,
}) async {
  if (!seen) {
    final wantsLauncher = await nav.push<bool>(MaterialPageRoute(fullscreenDialog: true, builder: setup));
    if (!nav.mounted) return;
    if (wantsLauncher == true) {
      await nav.push<bool>(MaterialPageRoute(fullscreenDialog: true, builder: launcher));
      if (!nav.mounted) return;
    }
    if (_gridOnTop(nav)) return;
  }
  nav.push<void>(MaterialPageRoute(settings: const RouteSettings(name: ConsoleGridScreen.routeName), builder: grid));
}

/// Whether the console grid is the top route. A predicate that is true at
/// once makes popUntil a peek: it sees the top route and pops nothing.
bool _gridOnTop(NavigatorState nav) {
  Route<dynamic>? top;
  nav.popUntil((route) {
    top = route;
    return true;
  });
  return top?.settings.name == ConsoleGridScreen.routeName;
}

/// A Home press with Retro Toolbox as the home app: back to the console
/// list, the library's root. Every route above it closes; with none open,
/// what is open closes and the list opens over the menu.
void goToLibraryRoot(NavigatorState nav, {WidgetBuilder grid = _grid}) {
  Route<dynamic>? top;
  nav.popUntil((route) {
    top = route;
    return route.settings.name == ConsoleGridScreen.routeName || route.isFirst;
  });
  if (top?.settings.name != ConsoleGridScreen.routeName) {
    nav.push<void>(MaterialPageRoute(settings: const RouteSettings(name: ConsoleGridScreen.routeName), builder: grid));
  }
}

Widget _setup(BuildContext _) => const SetupWizardScreen();

Widget _launcherWizard(BuildContext _) => const LauncherWizardScreen();

Widget _grid(BuildContext _) => const ConsoleGridScreen();
