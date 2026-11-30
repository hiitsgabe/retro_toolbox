import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:background_downloader/background_downloader.dart';
import 'package:path/path.dart' as path;
import 'package:retro_toolbox/models/game_model.dart';
import 'package:retro_toolbox/models/game_state_model.dart';
import 'package:retro_toolbox/models/extraction_model.dart';
import 'package:retro_toolbox/models/library_snapshot_model.dart';
import 'package:retro_toolbox/models/task_queue_model.dart';
import 'package:retro_toolbox/models/settings_model.dart';
import 'package:retro_toolbox/providers/catalog_provider.dart';
import 'package:retro_toolbox/providers/library_snapshot_provider.dart';
import 'package:retro_toolbox/providers/settings_provider.dart';
import 'package:retro_toolbox/services/archive_extract_service.dart';
import 'package:retro_toolbox/services/directory_service.dart';

final gameStateProvider = Provider.family<GameState, Game>((ref, game) {
  final manager = ref.watch(gameStateManagerProvider.notifier);
  final currentState = ref.watch(gameStateManagerProvider)[game.gameId];

  if (currentState == null) return GameState(game: game);

  if (currentState.status == GameStatus.init && !manager.isResolving(game.gameId)) {
    Future.microtask(() => manager.resolveState(game.gameId));
  }

  return currentState;
});

final gameStateManagerProvider = StateNotifierProvider<GameStateManager, Map<String, GameState>>((ref) {
  return GameStateManager(ref);
});

class GameStateManager extends StateNotifier<Map<String, GameState>> {
  final Ref _ref;
  final Map<String, bool> _resolving = {};

  static bool _isInFlight(GameStatus s) => switch (s) {
        GameStatus.downloadQueued || GameStatus.downloading || GameStatus.downloadPaused || GameStatus.extractionQueued || GameStatus.extracting => true,
        _ => false,
      };

  bool isResolving(String gameId) => _resolving[gameId] == true;

  // The loaded console's library, followed so a game settled earlier changes
  // with it: a resume or launcher mode turning on reads files that came or
  // went outside the app, and the owned view already lists them.
  String _libraryDir = '';
  ProviderSubscription<Map<String, LibrarySnapshot>>? _librarySub;

  void _followLibrary(List<Game> games) {
    final dir = games.isEmpty ? '' : _ref.read(settingsProvider.notifier).downloadDirFor(games.first);
    if (dir == _libraryDir) return;
    _libraryDir = dir;
    _librarySub?.close();
    _librarySub = dir.isEmpty
        ? null
        : _ref.listen<Map<String, LibrarySnapshot>>(librarySnapshotProvider(dir), (_, snapshots) {
            final snapshot = snapshots[dir];
            if (snapshot != null) _settleFrom(dir, snapshot);
          });
  }

  /// The games of [dir] that are settled (on disk or not, nothing running
  /// or resolving) set to what [snapshot] says, where it says otherwise.
  /// Quietly: a game that did not change shows no loading in between.
  void _settleFrom(String dir, LibrarySnapshot snapshot) {
    final settings = _ref.read(settingsProvider.notifier);
    final updates = <String, GameState>{};
    for (final MapEntry(key: id, value: s) in state.entries) {
      final settled = s.status == GameStatus.ready || s.status == GameStatus.downloaded || s.status == GameStatus.extracted;
      if (!settled || s.isTransfer || isResolving(id) || settings.downloadDirFor(s.game) != dir) continue;
      final status = _statusOf(s.game, snapshot.statusFor(s.game.filename));
      if (status == s.status) continue;
      updates[id] = s.copyWith(
        status: status,
        isInteractable: status == GameStatus.ready,
        availableActions: _getActions(status, s.game),
        hasJustCompleted: false,
      );
    }
    if (updates.isNotEmpty) state = {...state, ...updates};
  }

  /// A loose game is on disk by construction, but a real name that
  /// sanitizeForFat changed is not under its filename: it must never read as
  /// ready, which offers a download its local:// url cannot do.
  static GameStatus _statusOf(Game game, LibraryPresence presence) =>
      game.isLocal && presence == LibraryPresence.none ? GameStatus.downloaded : presence.toGameStatus();

  GameStateManager(this._ref) : super({}) {
    _ref.listen(settingWatcherProvider(AppSettings.downloadDir), (prev, next) {
      if (prev != next) {
        _resetStates();
        _followLibrary(_ref.read(catalogProvider).games);
      }
    });
    _ref.listen(catalogProvider, (prev, next) {
      if (prev?.games != next.games) {
        _initGames(next.games);
        _followLibrary(next.games);
      }
    });
    // The catalog puts a game the user has first among its versions.
    var inFlight = <String>{};
    addListener((states) {
      final now = {
        for (final e in states.entries)
          if (_isInFlight(e.value.status)) e.key,
      };
      if (setEquals(now, inFlight)) return;
      inFlight = now;
      _ref.read(inFlightGameIdsProvider.notifier).state = now;
    }, fireImmediately: false);
  }

  void updateDownloadState(String gameId, TaskStatus? status, TaskProgressUpdate? progress, bool isCompleted, {String? error}) {
    final current = state[gameId];
    if (current == null || current.status == GameStatus.extracting) return;

    GameState? updated;
    if (isCompleted) {
      resolveState(gameId, true);
    } else if (status == TaskStatus.canceled) {
      updated = current.copyWith(
        status: GameStatus.ready,
        downloadProgress: 0.0,
        currentProgress: 0.0,
        networkSpeed: 0.0,
        timeRemaining: Duration.zero,
        showProgressBar: false,
        isInteractable: true,
        availableActions: {GameAction.download},
      );
    } else if (status == TaskStatus.running) {
      updated = current.copyWith(
        status: GameStatus.downloading,
        downloadProgress: progress?.progress ?? 0.0,
        currentProgress: progress?.progress ?? 0.0,
        // Older downloader builds report NaN/Infinity while parallel chunks race.
        networkSpeed: (progress?.networkSpeed ?? 0.0).isFinite ? progress?.networkSpeed ?? 0.0 : 0.0,
        timeRemaining: progress?.timeRemaining ?? Duration.zero,
        expectedBytes: progress?.expectedFileSize ?? current.expectedBytes,
        showProgressBar: true,
        isInteractable: false,
        availableActions: {GameAction.pause, GameAction.cancel},
        movingToDestination: false,
      );
    } else if (status == TaskStatus.paused) {
      updated = current.copyWith(
        status: GameStatus.downloadPaused,
        isInteractable: false,
        availableActions: {GameAction.resume, GameAction.cancel},
      );
    } else if (status == TaskStatus.failed) {
      updated = current.copyWith(
        status: GameStatus.downloadFailed,
        errorMessage: error,
        isInteractable: true,
        showProgressBar: false,
        availableActions: {GameAction.retryDownload, GameAction.cancel},
      );
    }

    if (updated != null && updated != current) {
      state = {...state, gameId: updated};
    }
  }

  /// A running download whose bytes all arrived and are now being copied to
  /// the download dir; [fraction] is that copy's progress.
  void updateMovingProgress(String gameId, double fraction, {bool joining = false}) {
    final current = state[gameId];
    if (current == null || current.status != GameStatus.downloading) return;
    state = {
      ...state,
      gameId: current.copyWith(
        downloadProgress: fraction,
        currentProgress: fraction,
        networkSpeed: 0.0,
        timeRemaining: Duration.zero,
        movingToDestination: true,
        joiningFiles: joining,
      ),
    };
  }

  /// Marks [gameId] as timing its connections before the download starts.
  void setEvaluatingDownload(String gameId, bool evaluating) {
    final current = state[gameId];
    if (current == null || current.evaluatingDownload == evaluating) return;
    state = {...state, gameId: current.copyWith(evaluatingDownload: evaluating)};
  }

  void updateExtractionState(String gameId, ExtractionStatus status, double progress, {String? error}) {
    final current = state[gameId];
    if (current == null || current.status == GameStatus.downloading) return;

    GameState? updated;
    if (status == ExtractionStatus.extracting) {
      updated = current.copyWith(
        status: GameStatus.extracting,
        extractionProgress: progress,
        currentProgress: progress,
        showProgressBar: true,
        isInteractable: false,
        availableActions: {GameAction.loading},
      );
    } else if (status == ExtractionStatus.completed && current.isTransfer) {
      // Nothing on disk to resolve against: the output went wherever the user chose.
      updated = current.copyWith(
        status: GameStatus.downloaded,
        hasJustCompleted: true,
        isInteractable: true,
        showProgressBar: false,
        currentProgress: 1.0,
        availableActions: _isArchive(current.outputPath) ? const {GameAction.extract} : const {},
      );
    } else if (status == ExtractionStatus.completed) {
      // A completed step can still carry a warning (a conversion skipped or
      // failed with the game's files kept); it shows on the resolved game.
      resolveState(gameId, true, error);
    } else if (status == ExtractionStatus.failed) {
      updated = current.copyWith(
        status: current.isTransfer ? GameStatus.downloadFailed : GameStatus.extractionFailed,
        errorMessage: error,
        isInteractable: true,
        showProgressBar: false,
        availableActions: {current.isTransfer ? GameAction.retryDownload : GameAction.retryExtraction, GameAction.cancel},
      );
    }

    if (updated != null && updated != current) {
      state = {...state, gameId: updated};
    }
  }

  void updateQueueState(String gameId, TaskType type) {
    final current = state[gameId];
    if (current == null) return;

    GameState updated = current.copyWith(
      status: type == TaskType.download ? GameStatus.downloadQueued : GameStatus.extractionQueued,
      isInteractable: false,
      availableActions: {GameAction.cancel},
    );

    if (updated != current) {
      state = {...state, gameId: updated};
    }
  }

  void resolveState(String gameId, [bool hasJustCompleted = false, String? note]) async {
    if (_resolving[gameId] == true) return;

    final gameState = state[gameId];
    if (gameState == null) return;

    final game = gameState.game;
    final settingsNotifier = _ref.read(settingsProvider.notifier);
    final downloadDir = settingsNotifier.downloadDirFor(game);
    if (downloadDir.isEmpty) return;

    _resolving[gameId] = true;
    _updateState(
        gameId,
        (s) => s.copyWith(
              status: GameStatus.loading,
              isInteractable: false,
              showProgressBar: false,
              availableActions: {GameAction.loading},
            ));

    try {
      final snap = _ref.read(librarySnapshotProvider(downloadDir).notifier);
      final presence = await snap.getStatus(game.filename);
      // A follow-up task (auto-extract, NSZ decompress) is enqueued in a
      // microtask as soon as the download completes, so it can claim the game
      // while this presence lookup is still in flight. Whoever moved the status
      // off `loading` owns it now — overwriting with a disk-derived status here
      // would show the game as done until the next extraction progress tick.
      if (state[gameId]?.status != GameStatus.loading) return;
      final status = _statusOf(game, presence);

      _updateState(
          gameId,
          (s) => s.copyWith(
                status: status,
                showProgressBar: false,
                isInteractable: status == GameStatus.ready,
                availableActions: _getActions(status, game),
                hasJustCompleted: hasJustCompleted,
                errorMessage: note,
              ));
    } catch (_) {
      if (state[gameId]?.status != GameStatus.loading) return;
      _updateState(
          gameId,
          (s) => s.copyWith(
                status: GameStatus.error,
                isInteractable: false,
                showProgressBar: false,
                availableActions: {},
              ));
    } finally {
      _resolving.remove(gameId);
    }
  }

  /// After a queued task is cancelled or a failed one dismissed: a transfer's
  /// transient game goes away; any other game goes back to what's on disk
  /// (a failed extraction leaves the download as `downloaded`).
  void resetAfterCancel(String gameId) {
    final current = state[gameId];
    if (current == null) return;
    if (current.isTransfer) {
      state = {...state}..remove(gameId);
      return;
    }
    // Fresh state also drops the stale error text. A post-download resolve may
    // still be in flight; its result is stale now, and it would block ours.
    _resolving.remove(gameId);
    state = {...state, gameId: GameState(game: current.game)};
    final dir = _ref.read(settingsProvider.notifier).downloadDirFor(current.game);
    if (dir.isEmpty) {
      // resolveState bails without a folder; nothing on disk to find anyway.
      _updateState(gameId, (s) => s.copyWith(status: GameStatus.ready, isInteractable: true, availableActions: {GameAction.download}));
    } else {
      resolveState(gameId);
    }
  }

  /// Register a state for a one-off task (e.g. a manual NSZ decompression) that
  /// isn't part of the loaded catalog, so it shows up in the task manager.
  void registerTransientGame(Game game, {bool isTransfer = false, String? outputPath}) {
    if (state.containsKey(game.gameId)) return;
    state = {...state, game.gameId: GameState(game: game, isTransfer: isTransfer, outputPath: outputPath)};
  }

  /// Whether this build can extract `.rar`; a test seam.
  @visibleForTesting
  static bool Function() rarSupported = ArchiveExtractService.rarSupported;

  static bool _isArchive(String? path) =>
      path != null &&
      switch (ArchiveExtractService.archiveKind(path)) {
        ArchiveKind.zip => true,
        ArchiveKind.rar => rarSupported(),
        ArchiveKind.unsupported => false,
      };

  void _initGames(List<Game> games) {
    final updates = <String, GameState>{};
    for (final game in games) {
      if (!state.containsKey(game.gameId)) {
        updates[game.gameId] = GameState(game: game);
      }
      // An addon downloads and resolves like a game, so it needs its own entry.
      for (final a in [...game.updates, ...game.dlcs, ...game.mods]) {
        final addon = a.toGame(game);
        if (!state.containsKey(addon.gameId)) updates[addon.gameId] = GameState(game: addon);
      }
    }
    if (updates.isNotEmpty) {
      state = {...state, ...updates};
    }
  }

  void _updateState(String gameId, GameState Function(GameState) updater) {
    final current = state[gameId];
    if (current != null) {
      state = {...state, gameId: updater(current)};
    }
  }

  @override
  void dispose() {
    _librarySub?.close();
    super.dispose();
  }

  void _resetStates() {
    final updated = <String, GameState>{};
    for (final entry in state.entries) {
      final game = entry.value.game;
      updated[entry.key] = GameState(game: game, isTransfer: entry.value.isTransfer, outputPath: entry.value.outputPath);
    }
    state = updated;
  }

  Set<GameAction> _getActions(GameStatus status, Game game) => switch (status) {
        GameStatus.ready => {GameAction.download},
        GameStatus.downloaded => _canExtract(game) ? {GameAction.extract} : const {},
        GameStatus.extracted => const {},
        GameStatus.downloadFailed => {GameAction.retryDownload, GameAction.cancel},
        GameStatus.extractionFailed => {GameAction.retryExtraction, GameAction.cancel},
        GameStatus.downloadPaused => {GameAction.resume, GameAction.cancel},
        GameStatus.downloading => {GameAction.pause, GameAction.cancel},
        _ => {GameAction.loading},
      };

  bool _canExtract(Game game) {
    try {
      final settingsNotifier = _ref.read(settingsProvider.notifier);
      final downloadDir = settingsNotifier.downloadDirFor(game);
      final filePath = path.join(downloadDir, game.filename);
      return DirectoryService.isCompressedFile(filePath);
    } catch (_) {
      return false;
    }
  }
}
