import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:background_downloader/background_downloader.dart';
import 'package:retro_toolbox/providers/extraction_provider.dart';
import 'package:retro_toolbox/widgets/download/buzzheavier_verify_screen.dart';
import 'package:retro_toolbox/widgets/download/link_resolve_screen.dart';
import 'package:retro_toolbox/widgets/download/shortlink_bypass_screen.dart';
import 'package:retro_toolbox/models/game_handler.dart';
import 'package:retro_toolbox/models/game_model.dart';
import 'package:retro_toolbox/models/download_model.dart';
import 'package:retro_toolbox/models/task_queue_model.dart';
import 'package:retro_toolbox/providers/library_snapshot_provider.dart';
import 'package:retro_toolbox/services/link_download.dart';
import 'package:retro_toolbox/services/apk_installer.dart';
import 'package:retro_toolbox/services/download_service.dart';
import 'package:retro_toolbox/services/download_staging.dart';
import 'package:retro_toolbox/providers/catalog_provider.dart';
import 'package:retro_toolbox/providers/game_state_provider.dart';
import 'package:retro_toolbox/providers/settings_provider.dart';
import 'package:retro_toolbox/services/directory_service.dart';
import 'package:retro_toolbox/services/shortlink_detector.dart';
import 'package:retro_toolbox/providers/task_queue_provider.dart';
import 'package:retro_toolbox/services/catalog_service.dart';
import 'package:retro_toolbox/utils/network.dart';
import 'package:retro_toolbox/app.dart';
import 'package:retro_toolbox/screens/settings_screen.dart';

final downloadProvider = StateNotifierProvider<DownloadNotifier, DownloadState>((ref) {
  final catalogNotifier = ref.read(catalogProvider.notifier);
  final gameStateManager = ref.read(gameStateManagerProvider.notifier);
  return DownloadNotifier(ref, catalogNotifier, gameStateManager);
});

class DownloadNotifier extends StateNotifier<DownloadState> {
  final Ref _ref;
  final Map<String, DownloadTask> _tasks = {};
  StreamSubscription<TaskUpdate>? _updateSubscription;
  Timer? _movingPoll;
  bool _polling = false;

  final DownloadService downloadService = DownloadService();
  final CatalogNotifier catalogNotifier;
  final GameStateManager gameStateManager;

  /// Swapped in tests: installing is the one step with no undo.
  final ApkInstaller installer;

  DownloadNotifier(this._ref, this.catalogNotifier, this.gameStateManager, {this.installer = const ApkInstaller()}) : super(const DownloadState()) {
    _initialize();
  }

  Future<void> _initialize() async {
    // Updates buffered while the app was dead (a restarted download that
    // finished) replay as soon as we listen. Auto-extract/NSZ decisions read
    // settings and the console list, so both must be loaded first — otherwise
    // the download dir is empty, NSZ reads as off, and it "only downloads".
    await _ref.read(settingsProvider.notifier).loaded;
    await CatalogService().getConsoles();

    final fileDownloader = await downloadService.initialize();

    _updateSubscription = fileDownloader.updates.listen((update) {
      switch (update) {
        case TaskStatusUpdate():
          _handleStatusUpdate(update);
        case TaskProgressUpdate():
          _handleProgressUpdate(update);
      }
    });

    await fileDownloader.resumeFromBackground();

    await _syncWithBackgroundTasks();

    await _cleanupInterruptedNsz();

    await _sweepStagingIfIdle();
  }

  /// Frees the staging files crashed or killed downloads left in internal
  /// storage or next to their destination (see [sweepDownloaderTemps]). Runs at startup and whenever the
  /// last download ends, and only while the downloader has no task at all.
  /// allTasks lists only unfinished work, and a paused task's work has
  /// finished, so the paused records are checked too: they own their file.
  Future<void> _sweepStagingIfIdle() async {
    if (!Platform.isAndroid) return;
    try {
      if ((await FileDownloader().allTasks(allGroups: true)).isNotEmpty) return;
      if ((await FileDownloader().database.allRecordsWithStatus(TaskStatus.paused)).isNotEmpty) return;
      final dirs = {
        (await getApplicationSupportDirectory()).path,
        (await getTemporaryDirectory()).path,
        ...await _consoleDownloadDirs(),
      };
      final freed = await sweepDownloaderTemps(dirs);
      if (freed > 0) debugPrint('Freed $freed bytes of orphaned download staging files');
    } catch (e) {
      debugPrint('Download staging sweep failed: $e');
    }
  }

  /// The downloader holds a finished download just short of 100% while it
  /// copies it out of staging, with no updates. Watch the destination file
  /// grow instead, so the row says it is moving rather than looking stuck.
  Future<void> _pollMoving() async {
    if (_polling) return;
    _polling = true;
    try {
      for (final entry in state.taskStatus.entries) {
        if (entry.value != TaskStatus.running) continue;
        final last = state.taskProgress[entry.key];
        final task = _tasks[entry.key];
        // The last tick before the copy lands within a few % of the end; a
        // lower one means bytes are still arriving.
        if (last == null || task == null || !last.hasExpectedFileSize || last.progress < 0.9) continue;
        try {
          final dest = File(await task.filePath());
          final fraction = movingFraction(expectedSize: last.expectedFileSize, destLength: dest.existsSync() ? dest.lengthSync() : null);
          if (fraction != null) gameStateManager.updateMovingProgress(entry.key, fraction, joining: task is ParallelDownloadTask);
        } catch (_) {}
      }
    } finally {
      _polling = false;
    }
  }

  /// Every console's download, updates and mods folder, once each, and each
  /// game's folder under mods (a mod's partial file sits there).
  Future<Set<String>> _consoleDownloadDirs() async {
    final settings = _ref.read(settingsProvider.notifier);
    final consoles = await CatalogService().getConsoles();
    final dirs = {
      for (final consoleId in consoles.keys) ...[settings.getDownloadDir(consoleId), settings.updatesDir(consoleId), settings.modsDir(consoleId)],
    }..remove('');
    for (final consoleId in consoles.keys) {
      final mods = Directory(settings.modsDir(consoleId));
      if (mods.path.isEmpty || !await mods.exists()) continue;
      await for (final e in mods.list(followLinks: false)) {
        if (e is Directory) dirs.add(e.path);
      }
    }
    return dirs;
  }

  /// On startup, clean up after a decompression a crash/kill interrupted: drop
  /// the incomplete `.nsp` but keep the `.nsz`. Never auto-starts a retry — the
  /// user decides when to decompress again (from the game or the NSZ tool).
  Future<void> _cleanupInterruptedNsz() async {
    try {
      for (final dir in await _consoleDownloadDirs()) {
        final directory = Directory(dir);
        if (!await directory.exists()) continue;

        await for (final entity in directory.list()) {
          if (entity is! File || !entity.path.toLowerCase().endsWith('.nsz')) continue;

          // A finished decompression deletes its own .nsz, so a .nsz sitting
          // next to a .nsp means that .nsp is a partial from an interrupted
          // run. Remove the partial; leave the .nsz for a manual retry.
          final nspPath = p.join(dir, '${p.basenameWithoutExtension(entity.path)}.nsp');
          final nsp = File(nspPath);
          if (await nsp.exists()) {
            debugPrint('Removing incomplete NSZ output from interrupted run: $nspPath');
            try {
              await nsp.delete();
            } catch (e) {
              debugPrint('Could not delete partial nsp: $e');
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Interrupted NSZ cleanup failed: $e');
    }
  }

  void _handleStatusUpdate(TaskStatusUpdate update, [String? error]) {
    final taskStatus = Map<String, TaskStatus>.from(state.taskStatus);
    taskStatus[update.task.taskId] = update.status;

    if (!_tasks.containsKey(update.task.taskId) && update.task is DownloadTask) {
      _registerTask(update.task as DownloadTask);
      debugPrint('Registered background task ${update.task.taskId} with status ${update.status}');
    }

    final queueNotifier = _ref.read(taskQueueProvider.notifier);
    final completedTasks = Set<String>.from(state.completedTasks);
    if (update.status == TaskStatus.complete) {
      completedTasks.add(update.task.taskId);
      catalogNotifier.deselectGame(update.task.taskId);
      debugPrint('Download completed for ${update.task.taskId}');
      queueNotifier.updateTaskStatus(update.task.taskId, TaskQueueStatus.completed);

      final game = gameStateManager.state[update.task.taskId]?.game;
      if (game != null) {
        final dir = _ref.read(settingsProvider.notifier).downloadDirFor(game);
        if (dir.isNotEmpty) {
          _ref.read(librarySnapshotProvider(dir).notifier).markFileAdded(update.task.filename);
        }
      }

      _triggerAutoExtraction(update.task.taskId);
    } else if (update.status == TaskStatus.failed) {
      debugPrint('Download failed for ${update.task.taskId}: ${update.exception?.description ?? error ?? 'unknown'}');
      queueNotifier.updateTaskStatus(update.task.taskId, TaskQueueStatus.failed, error: error ?? update.exception?.description);

      final ex = update.exception;
      final isAuthError = ex is TaskHttpException && (ex.httpResponseCode == 401 || ex.httpResponseCode == 403);
      if (isAuthError && update.task.url.contains('archive.org')) _promptIaLogin();
    } else if (update.status == TaskStatus.canceled) {
      queueNotifier.updateTaskStatus(update.task.taskId, TaskQueueStatus.cancelled);
    }

    state = state.copyWith(
      taskStatus: taskStatus,
      completedTasks: completedTasks,
    );

    gameStateManager.updateDownloadState(
      update.task.taskId,
      update.status,
      state.taskProgress[update.task.taskId],
      update.status == TaskStatus.complete,
      error: error ?? update.exception?.description,
    );

    _updateDownloadingState();
  }

  Future<void> _handleProgressUpdate(TaskProgressUpdate update) async {
    final taskProgress = Map<String, TaskProgressUpdate>.from(state.taskProgress);
    final taskStatus = state.taskStatus[update.task.taskId];

    if (!_tasks.containsKey(update.task.taskId) && update.task is DownloadTask) {
      _registerTask(update.task as DownloadTask);
      debugPrint('Registered background task ${update.task.taskId} from progress update');
    }

    // Only hold the last progress while paused (no progress ticks arrive).
    if (taskStatus == TaskStatus.paused) {
      final lastProgress = state.taskProgress[update.task.taskId];
      if (lastProgress != null && lastProgress.progress > 0.0) {
        update =
            TaskProgressUpdate(lastProgress.task, lastProgress.progress, lastProgress.expectedFileSize, lastProgress.networkSpeed, lastProgress.timeRemaining);
      }
    }

    // When writing to slow storage, the reported progress (based on bytes
    // received) can outrun the actual bytes written to disk — the UI would
    // then show 99% while the file is still being written. Prefer the file
    // size on disk when it lags behind the reported progress.
    if (taskStatus != TaskStatus.paused && update.hasExpectedFileSize) {
      try {
        final path = await update.task.filePath();
        final file = File(path);
        if (file.existsSync()) {
          final fileSize = file.lengthSync();
          final diskProgress = fileSize / update.expectedFileSize;
          if (diskProgress < update.progress && diskProgress >= 0.0) {
            update = TaskProgressUpdate(update.task, diskProgress, update.expectedFileSize, update.networkSpeed, update.timeRemaining);
          }
        }
      } catch (_) {}
    }

    taskProgress[update.task.taskId] = update;

    state = state.copyWith(
      taskProgress: taskProgress,
    );

    gameStateManager.updateDownloadState(
      update.task.taskId,
      taskStatus,
      update,
      false,
    );
  }

  /// Tracks a downloader task and makes sure the task manager has a row for it.
  /// After a crash the OS restarts downloads on its own; their games may not be
  /// in the loaded catalog (other console, or catalog not loaded yet), so the
  /// row is rebuilt from the task. taskId is `consoleId/filename` (Game.gameId).
  void _registerTask(DownloadTask task) {
    _tasks[task.taskId] = task;
    // ponytail: title/size come from the task only (no catalog metadata); the
    // row just needs the same gameId to show progress and cancel.
    final game = Game.fromTaskId(task.taskId, task.filename);
    if (game != null) gameStateManager.registerTransientGame(game);
  }

  void _updateDownloadingState() {
    final hasActiveDownloads = state.taskStatus.values.any((status) => status == TaskStatus.running || status == TaskStatus.enqueued);

    if (state.downloading != hasActiveDownloads) {
      state = state.copyWith(downloading: hasActiveDownloads);
      if (hasActiveDownloads) {
        _movingPoll ??= Timer.periodic(const Duration(seconds: 1), (_) => _pollMoving());
      } else {
        _movingPoll?.cancel();
        _movingPoll = null;
        unawaited(_sweepStagingIfIdle());
      }
    }
  }

  /// Installs a freshly downloaded APK when the console asked for it, and
  /// deletes the file only once the install is confirmed. Handed to Android's
  /// own installer instead (no privileged shell), the answer never comes back,
  /// so the file is kept.
  Future<void> _installApk(Game game, String path) async {
    final outcome = await installer.install(File(path));
    debugPrint('APK install for ${game.filename}: ${outcome.name}');
    if (outcome != InstallOutcome.installed) return;
    try {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
      final dir = _ref.read(settingsProvider.notifier).downloadDirFor(game);
      if (dir.isNotEmpty) _ref.read(librarySnapshotProvider(dir).notifier).markFileRemoved(game.filename);
    } on FileSystemException catch (e) {
      debugPrint('Installed ${game.filename} but could not delete it: $e');
    }
  }

  void _triggerAutoExtraction(String taskId) {
    final gameState = gameStateManager.state[taskId];
    if (gameState == null) return;

    final game = gameState.game;
    final settingsNotifier = _ref.read(settingsProvider.notifier);
    final decompress = settingsNotifier.decompressFor(game);
    // A shortlink download keeps the file host's extension, not the catalog's.
    final file = _tasks[taskId]?.filename ?? game.filename;

    // An APK is installed, not unpacked or converted: that is the end of it.
    if (file.toLowerCase().endsWith('.apk') && settingsNotifier.getInstallApks(game.consoleId)) {
      final path = p.join(settingsNotifier.downloadDirFor(game), file);
      Future.microtask(() => _installApk(game, path));
      return;
    }

    // Decompress first when the catalog asks for it; the handler then runs on
    // the extracted files (see ExtractionNotifier._updateCompleted).
    if (settingsNotifier.shouldUnpack(game) && decompress.matches(file)) {
      debugPrint('Auto-extracting for task: $taskId');
      final queueNotifier = _ref.read(taskQueueProvider.notifier);
      Future.microtask(() => queueNotifier.enqueue(taskId, TaskType.extraction, {'taskId': taskId}));
      return;
    }
    if (decompress != Decompress.none && !decompress.matches(file)) {
      debugPrint('Skipped ${decompress.name}: $file is not that kind of archive');
    }

    final downloadDir = settingsNotifier.downloadDirFor(game);
    final extraction = _ref.read(extractionProvider.notifier);
    Future.microtask(() => extraction.startGameHandler(taskId, game, [p.join(downloadDir, file)]));
  }

  bool isTaskDownloadable(String taskId) {
    if (state.completedTasks.contains(taskId)) return false;
    final taskStatus = state.taskStatus[taskId];
    switch (taskStatus) {
      case null:
      case TaskStatus.canceled:
      case TaskStatus.complete:
      case TaskStatus.failed:
        return true;
      default:
        return false;
    }
  }

  Future<void> startDownloads(List<Game> games, String downloadDir, String? group) async {
    if (games.isEmpty) return;

    final queueNotifier = _ref.read(taskQueueProvider.notifier);

    for (final game in games) {
      final taskId = game.gameId;

      if (!isTaskDownloadable(taskId)) continue;

      queueNotifier.enqueue(taskId, TaskType.download, {
        'game': game.toJson(),
        'downloadDir': downloadDir,
        'group': group ?? 'default',
      });
    }
  }

  Future<void> startSelectedDownloads(String downloadDir, String? group) async {
    final catalogState = _ref.read(catalogProvider);
    if (catalogState.selectedGames.isEmpty) return;

    final games = catalogState.games.where((game) => catalogState.selectedGames.contains(game.gameId)).toList();

    await startDownloads(games, downloadDir, group);
  }

  Future<void> startSingleDownload(Game game) async {
    final settingsNotifier = _ref.read(settingsProvider.notifier);
    final downloadDir = settingsNotifier.downloadDirFor(game);
    final queueNotifier = _ref.read(taskQueueProvider.notifier);

    queueNotifier.enqueue(game.gameId, TaskType.download, {
      'game': game.toJson(),
      'downloadDir': downloadDir,
      'group': game.consoleId,
    });

    catalogNotifier.deselectGame(game.gameId);
  }

  Future<void> pauseTask(String taskId) async {
    final task = _tasks[taskId];
    if (task != null) {
      await downloadService.pauseTask(task);
    }
  }

  Future<void> resumeTask(String taskId) async {
    final task = _tasks[taskId];
    if (task != null) {
      await downloadService.resumeTask(task);
    }
  }

  Future<void> cancelTask(String taskId) async {
    final task = _tasks[taskId];
    if (task != null) {
      await downloadService.cancelTask(task);
    } else {
      await downloadService.cancelTaskById(taskId);
    }

    final taskStatus = Map<String, TaskStatus>.from(state.taskStatus);
    final taskProgress = Map<String, TaskProgressUpdate>.from(state.taskProgress);

    taskStatus.remove(taskId);
    taskProgress.remove(taskId);
    _tasks.remove(taskId);

    catalogNotifier.deselectGame(taskId);

    state = state.copyWith(
      taskStatus: taskStatus,
      taskProgress: taskProgress,
    );

    gameStateManager.updateDownloadState(
      taskId,
      TaskStatus.canceled,
      null,
      false,
    );
  }

  bool hasDownloadableSelectedGames() {
    final catalogState = _ref.read(catalogProvider);
    return catalogState.selectedGames.any((taskId) => isTaskDownloadable(taskId));
  }

  // WARNING: This is tends to be problematic if keeps giving headaches:
  // just use downloadService.cancelTaskById in the allTasks loop instead of this whole control and call it a day
  Future<void> _syncWithBackgroundTasks() async {
    debugPrint('_syncWithBackgroundTasks: Starting sync with background tasks');
    try {
      final allTasks = await FileDownloader().allTasks(allGroups: true);
      debugPrint('_syncWithBackgroundTasks: Found ${allTasks.length} tasks from FileDownloader');

      final taskStatus = Map<String, TaskStatus>.from(state.taskStatus);
      final taskProgress = Map<String, TaskProgressUpdate>.from(state.taskProgress);

      for (final task in allTasks) {
        debugPrint('_syncWithBackgroundTasks: Inspecting task ${task.taskId} of type ${task.runtimeType}');
        if (task is DownloadTask) {
          _registerTask(task);
          debugPrint('_syncWithBackgroundTasks: Registered DownloadTask ${task.taskId}');

          if (!taskStatus.containsKey(task.taskId)) {
            taskStatus[task.taskId] = TaskStatus.running;
            debugPrint('_syncWithBackgroundTasks: Set status to running for ${task.taskId}');
          }
        } else {
          debugPrint('_syncWithBackgroundTasks: Skipped non-DownloadTask ${task.taskId}');
        }
      }

      // Cancel any paused tasks that are still in the database
      try {
        final pausedRecords = await FileDownloader().database.allRecordsWithStatus(TaskStatus.paused);
        debugPrint('_syncWithBackgroundTasks: Found ${pausedRecords.length} paused tasks from FileDownloader');
        for (final record in pausedRecords) {
          if (record.status == TaskStatus.paused) {
            debugPrint('_syncWithBackgroundTasks: Found paused task ${record.taskId} -> cancelling');

            try {
              await downloadService.cancelTaskById(record.taskId);
            } catch (e) {
              debugPrint('_syncWithBackgroundTasks: Error cancelling paused task ${record.taskId}: $e');
            }

            taskStatus.remove(record.taskId);
            taskProgress.remove(record.taskId);
            _tasks.remove(record.taskId);

            debugPrint('_syncWithBackgroundTasks: Paused task ${record.taskId} Cancelled and removed from tracking');
          }
        }
      } catch (e) {
        debugPrint('_syncWithBackgroundTasks: Could not process paused tasks: $e');
      }

      state = state.copyWith(
        taskStatus: taskStatus,
        taskProgress: taskProgress,
      );
      debugPrint('_syncWithBackgroundTasks: State updated with ${taskStatus.length} statuses');

      // Show restored downloads right away instead of waiting for a progress tick.
      for (final entry in taskStatus.entries) {
        gameStateManager.updateDownloadState(entry.key, entry.value, taskProgress[entry.key], false);
      }

      _updateDownloadingState();

      debugPrint('_syncWithBackgroundTasks: Finished updating downloading state');
    } catch (e, stack) {
      debugPrint('Error syncing with background tasks: $e');
      debugPrint('Stack trace: $stack');
    }
  }

  Future<void> executeDownload(Game game, String downloadDir, String group) async {
    final taskId = game.gameId;
    var fileName = game.filename;

    if (!isTaskDownloadable(taskId)) return;

    // Create the target dir first — free-space checks on a missing dir read 0.
    await Directory(downloadDir).create(recursive: true);

    // Check for sufficient disk space before downloading
    final freeSpace = await DirectoryService.getFreeSpace(downloadDir);
    if (freeSpace < game.size) {
      debugPrint('Insufficient disk space for download: available $freeSpace bytes, need ${game.size} bytes');
      return _handleStatusUpdate(
        TaskStatusUpdate(DownloadTask(taskId: taskId, url: game.url), TaskStatus.failed),
        'Insufficient disk space',
      );
    }

    debugPrint('Executing download task for: $taskId -> $downloadDir/$fileName');

    // Same auth as catalog fetches: console token (cookie/bearer) or IA S3 keys.
    final settings = _ref.read(settingsProvider);
    final console = (await CatalogService().getConsoles())[game.consoleId];
    final isIaUrl = game.url.contains('archive.org/download/');
    final headers = <String, String>{
      ...buildConsoleAuthHeaders(console?.auth, tokenOverride: settings.consoleSettings[game.consoleId]?.authToken),
      // Restricted ("loggedin") IA items only accept session cookies; S3 keys
      // are kept as a fallback for older flows.
      if (isIaUrl && (settings.iaCookies?.isNotEmpty ?? false))
        'Cookie': settings.iaCookies!
      else if (isIaUrl && (settings.iaAccessKey?.isNotEmpty ?? false) && (settings.iaSecretKey?.isNotEmpty ?? false))
        'Authorization': 'LOW ${settings.iaAccessKey}:${settings.iaSecretKey}',
    };

    // Buzzheavier links are HTML landing pages, not files; resolve the direct
    // download URL first — the browser opens once when Cloudflare insists.
    final isBuzzheavierUrl = game.url.contains('buzzheavier.com/');
    // Ad-gated shorteners also land on HTML pages; resolve them through the
    // in-app browser before handing the URL to the downloader.
    final shortlink = isBuzzheavierUrl ? null : detectShortlink(game.url);
    // Authenticated downloads: enqueue against the final URL — the downloader
    // drops auth headers on cross-host redirects (archive.org data nodes).
    var url = game.url;
    if (isBuzzheavierUrl) {
      try {
        url = await _resolveBuzzheavier(game.url, taskId, headers);
        debugPrint('Resolved buzzheavier direct URL for $taskId: $url');
      } catch (e) {
        debugPrint('Buzzheavier resolution failed for $taskId: $e');
        final detail = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
        return _handleStatusUpdate(
          TaskStatusUpdate(DownloadTask(taskId: taskId, url: game.url), TaskStatus.failed),
          detail.contains('Cloudflare challenge')
              ? 'Verificação do Buzzheavier pendente (abra o download de novo e confirme na tela que abre) — ou espaço insuficiente. Detalhe: $detail'
              : 'Falha ao resolver o link: $detail',
        );
      }
    } else if (shortlink != null) {
      try {
        url = await _resolveShortlink(game.url);
        debugPrint('Resolved ${shortlink.label} direct URL for $taskId: $url');
        // ShrinkMe chains often end on a Buzzheavier file page, not the file.
        if (RegExp(r'(^|\.)(buzzheavier\.com|bzzhr\.co)$').hasMatch(Uri.tryParse(url)?.host ?? '')) {
          url = await _resolveBuzzheavier(url, taskId, const {});
          debugPrint('Resolved buzzheavier direct URL for $taskId: $url');
        }
        // The catalog guesses the extension (an Android entry says .apk); the
        // file host knows the real one. The base name stays, so the library
        // still pairs the file with this game.
        final served = await probeFileName(url) ?? Uri.tryParse(url)?.pathSegments.lastOrNull;
        final ext = served == null ? '' : p.extension(served);
        if (ext.isNotEmpty) fileName = '${p.basenameWithoutExtension(game.filename)}$ext';
      } catch (e) {
        debugPrint('Shortlink bypass failed for $taskId: $e');
        return _handleStatusUpdate(
          TaskStatusUpdate(DownloadTask(taskId: taskId, url: game.url), TaskStatus.failed),
          'Shortlink bypass failed: $e',
        );
      }
    } else if (headers.isNotEmpty) {
      try {
        url = await resolveRedirects(game.url, headers);
      } catch (e) {
        debugPrint('Redirect resolution failed for $taskId, using original URL: $e');
      }
    }
    if (isBuzzheavierUrl || (shortlink != null && Uri.tryParse(url)?.host != Uri.tryParse(game.url)?.host)) {
      // The resolved host serves plain clients; headers (a cookie bound to the
      // landing host) would only leak onto it.
      headers.clear();
      // Except the Cloudflare clearance earned in the verification WebView: the
      // tokened ts. host sits behind the same zone, and the download task plus
      // its ranged probes replay the cookies to keep that trust alive.
      final jar = BuzzheavierCookies.jar;
      if (jar?.isNotEmpty ?? false) headers['Cookie'] = jar!;
    }

    // Catalogs whose links may be landing pages instead of files (resolve_in_browser).
    // Only when the URL really answers with a page: the user reaches the file in
    // the in-app browser and the app downloads what that page starts. A URL
    // returned by the shortlink bypass already came from a real download start.
    if (!isBuzzheavierUrl && shortlink == null && (console?.resolveInBrowser ?? false) && !await servesAFile(url, headers)) {
      debugPrint('Link is a page, opening the in-app browser for $taskId');
      final direct = await _resolveInBrowser(url, fileName);
      if (direct == null || direct.isEmpty) {
        return _handleStatusUpdate(
          TaskStatusUpdate(DownloadTask(taskId: taskId, url: game.url), TaskStatus.failed),
          direct == null ? 'No in-app browser available, try running the app first' : 'Canceled in the browser',
        );
      }
      url = direct;
      // The page's own host issued that link; console headers don't belong on it.
      headers.clear();
    }

    gameStateManager.setEvaluatingDownload(taskId, true);
    final DownloadTask downloadTask;
    try {
      downloadTask = await downloadService.createDownloadTask(
        taskId: taskId,
        url: url,
        fileName: fileName,
        directory: downloadDir,
        parallelDownloads: _ref.read(settingsProvider.notifier).getMaxParallelDownloads(),
        group: group,
        headers: headers.isEmpty ? null : headers,
      );
    } finally {
      gameStateManager.setEvaluatingDownload(taskId, false);
    }

    _tasks[taskId] = downloadTask;

    final enqueued = await downloadService.enqueuedTask(downloadTask);
    // A parallel task can report running before enqueue returns; enqueued must
    // not overwrite it, or every progress tick is ignored for the whole download.
    if (enqueued && state.taskStatus[taskId] != TaskStatus.running) {
      final taskStatus = Map<String, TaskStatus>.from(state.taskStatus);
      taskStatus[taskId] = TaskStatus.enqueued;
      state = state.copyWith(taskStatus: taskStatus);
    }
  }

  bool _iaLoginDialogOpen = false;

  /// Opens [url] in the in-app browser so the user can get past whatever
  /// stands between them and the file, and returns the URL of the download
  /// that page starts. Null when there is no browser to open; the empty
  /// string when the user backed out.
  Future<String?> _resolveInBrowser(String url, String fileName) async {
    final context = navigatorKey.currentContext;
    if (context == null) return null;
    return await LinkResolveScreen.push(context, url, fileName) ?? '';
  }

  /// Resolves a buzzheavier link to its direct URL. Cloudflare fingerprints
  /// the TLS stack, so plain HTTP never passes the challenge — when it blocks,
  /// the in-app browser runs the htmx call in page context and pops with the
  /// direct (tokened ts.) URL.
  Future<String> _resolveBuzzheavier(String pageUrl, String taskId, Map<String, String> consoleHeaders) async {
    try {
      return await resolveBuzzheavierDirectUrl(pageUrl, cookieHeader: consoleHeaders['Cookie']);
    } catch (e) {
      if (!e.toString().contains('Cloudflare challenge')) rethrow;
    }

    debugPrint('Cloudflare challenge on buzzheavier, opening verification browser for $taskId');
    if (navigatorKey.currentContext == null) {
      throw Exception('No in-app browser available, try running the app first');
    }
    final direct = await BuzzheavierVerifyScreen.push(navigatorKey.currentContext!, pageUrl);
    if (direct == null || direct.isEmpty) {
      throw Exception('Cloudflare verification was canceled');
    }
    return direct;
  }

  /// Resolves an ad-gated shortlink through the in-app browser. The landing
  /// page needs its own scripts (cookies, tokens, sometimes a captcha), so a
  /// plain HTTP client cannot get past it.
  Future<String> _resolveShortlink(String url) async {
    if (navigatorKey.currentContext == null) {
      throw Exception('No in-app browser available, try running the app first');
    }
    final direct = await ShortlinkBypassScreen.push(navigatorKey.currentContext!, url);
    if (direct == null || direct.isEmpty) {
      throw Exception('Shortlink bypass was canceled');
    }
    return direct;
  }

  /// Shown when an archive.org download fails with 401/403 — the item is
  /// restricted and needs the user to sign in to Internet Archive in Settings.
  /// Guarded so a batch of failing tasks raises a single dialog.
  Future<void> _promptIaLogin() async {
    if (_iaLoginDialogOpen) return;
    final context = navigatorKey.currentContext;
    if (context == null) return;
    _iaLoginDialogOpen = true;
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Internet Archive login required'),
        content: const Text(
          'This item is restricted. Sign in to your Internet Archive account in '
          'Settings to download it.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Not now')),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Open Settings')),
        ],
      ),
    );
    _iaLoginDialogOpen = false;
    if (go == true) {
      navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => const SettingsScreen(consoleId: null)));
    }
  }

  @override
  void dispose() {
    _updateSubscription?.cancel();
    _movingPoll?.cancel();
    super.dispose();
  }
}
