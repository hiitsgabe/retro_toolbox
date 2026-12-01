import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:retro_toolbox/models/game_model.dart';
import 'package:retro_toolbox/models/game_handler.dart';
import 'package:retro_toolbox/models/extraction_model.dart';
import 'package:retro_toolbox/models/task_queue_model.dart';
import 'package:retro_toolbox/providers/game_state_provider.dart';
import 'package:retro_toolbox/providers/library_snapshot_provider.dart';
import 'package:retro_toolbox/providers/settings_provider.dart';
import 'package:retro_toolbox/providers/task_queue_provider.dart';
import 'package:retro_toolbox/services/archive_extract_service.dart';
import 'package:retro_toolbox/services/directory_service.dart';
import 'package:retro_toolbox/services/file_ops.dart';
import 'package:retro_toolbox/services/extraction_service.dart';
import 'package:retro_toolbox/services/nsz_service.dart';
import 'package:retro_toolbox/services/chd_service.dart';
import 'package:retro_toolbox/services/catalog_service.dart';

final extractionProvider = StateNotifierProvider<ExtractionNotifier, ExtractionState>((ref) {
  final gameStateManager = ref.read(gameStateManagerProvider.notifier);
  return ExtractionNotifier(ref, gameStateManager);
});

class ExtractionNotifier extends StateNotifier<ExtractionState> {
  final Ref _ref;
  final GameStateManager gameStateManager;

  ExtractionNotifier(this._ref, this.gameStateManager) : super(const ExtractionState());

  /// Running file-browser jobs (fileTask, archiveExtract) by task id; completed
  /// by [cancel].
  final _cancels = <String, Completer<void>>{};

  /// Stops a running file-browser job: it leaves the queue at once, and the
  /// job stops (deleting its partial output) as soon as it can. Copies and
  /// downloads stop at their next progress report, zips and desktop ZIP
  /// extraction right away, Android ZIP extraction at its next entry.
  void cancel(String taskId) {
    final c = _cancels.remove(taskId);
    if (c == null) return;
    c.complete();
    removeTask(taskId);
    // The notification ends with the job itself (it may still be stopping).
    final queue = _ref.read(taskQueueProvider.notifier);
    queue.updateTaskStatus(taskId, TaskQueueStatus.cancelled); // frees the slot
    queue.cancelQueuedTask(taskId);
  }

  Future<void> extractFile(String taskId) async {
    final gameState = gameStateManager.state[taskId];
    if (gameState == null) {
      debugPrint('Game state not found for taskId: $taskId');
      return;
    }

    final game = gameState.game;
    final settingsNotifier = _ref.read(settingsProvider.notifier);
    final downloadDir = settingsNotifier.downloadDirFor(game);
    // The archive may be under a real name a FAT card could not hold; what it
    // unpacks to is the catalog game's, as a download would have made it.
    final catalogPath = path.join(downloadDir, game.filename);
    final filePath = _ref.read(librarySnapshotProvider(downloadDir).notifier).pathFor(game.filename);
    final extractionDir = settingsNotifier.getExtractToFolder(game.consoleId)
        ? path.join(path.dirname(catalogPath), path.basenameWithoutExtension(catalogPath))
        : path.dirname(catalogPath);

    if (!DirectoryService.isCompressedFile(filePath) && ArchiveExtractService.archiveKind(filePath) != ArchiveKind.rar) {
      debugPrint('File is not compressed: $filePath');
      return;
    }

    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(
      taskId: taskId,
      status: ExtractionStatus.extracting,
      progress: 0.0,
    );

    state = state.copyWith(
      tasks: tasks,
      isExtracting: _hasActiveExtractions(tasks),
    );

    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);

    // Check for sufficient disk space before extraction
    final freeSpace = await DirectoryService.getFreeSpace(downloadDir);
    if (freeSpace < game.size) {
      debugPrint('Insufficient disk space for extraction: available $freeSpace bytes, need ${game.size} bytes');
      return Future.delayed(const Duration(milliseconds: 100), () => _updateError(taskId, 'Insufficient disk space', extractionDir));
    }

    debugPrint('Starting extraction for: $filePath');

    // Keep only the console's game_files_format payload (e.g. .bin/.cue);
    // drop bundled junk during extraction.
    final allowed = CatalogService.consoleByIdSync(game.consoleId)?.gameFilesFormat?.map((e) => e.toLowerCase()).toList() ?? const [];

    try {
      ExtractionService.startExtraction(
        taskId: taskId,
        filePath: filePath,
        extractionDir: extractionDir,
        allowedExtensions: allowed,
        onProgress: _updateProgress,
        onError: _updateError,
        onComplete: _updateCompleted,
      );
    } catch (e) {
      debugPrint('Extraction error: $e');
      _updateError(taskId, e.toString(), extractionDir);
    }
  }

  Future<void> nszDecompress({
    required String taskId,
    required String nszFilePath,
    required String outputDir,
    required String keysPath,
    bool deleteOriginals = false,
  }) async {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(
      taskId: taskId,
      status: ExtractionStatus.extracting,
      progress: 0.0,
    );
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);

    final fileName = path.basename(nszFilePath);
    await ExtractionService.startNotification(taskId, 'Decompressing', 'Decompressing $fileName...');

    try {
      await NszService.decompressNsz(
        nszFilePath: nszFilePath,
        outputDir: outputDir,
        keysPath: keysPath.isNotEmpty ? keysPath : null,
        onProgress: (progress) {
          _updateProgress(taskId, progress);
          ExtractionService.updateNotification('Decompressing $fileName... ${(progress * 100).round()}%');
        },
      );
      _onNszCompleted(taskId, nszFilePath, deleteOriginals: deleteOriginals);
    } catch (e) {
      debugPrint('NSZ decompression error: $e');
      _onNszError(taskId, e.toString());
    } finally {
      ExtractionService.endNotification(taskId);
    }
  }

  Future<void> chdConvert({
    required String taskId,
    required String inputPath,
    required String outputDir,
    String? chdmanPath,
    bool deleteOriginals = false,
    bool isoAsCd = false,
  }) async {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(taskId: taskId, status: ExtractionStatus.extracting, progress: 0.0);
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);

    final fileName = path.basename(inputPath);
    final verb = ChdService.modeForInput(inputPath) == ChdMode.extract ? 'Extracting' : 'Compressing';
    await ExtractionService.startNotification(taskId, verb, '$verb $fileName...');

    try {
      await ChdService().convert(
        inputPath: inputPath,
        outputDir: outputDir,
        chdmanPath: chdmanPath,
        deleteOriginals: deleteOriginals,
        isoAsCd: isoAsCd,
        onProgress: (progress) {
          _updateProgress(taskId, progress);
          ExtractionService.updateNotification('$verb $fileName... ${(progress * 100).round()}%');
        },
      );
      _onConversionCompleted(taskId);
    } catch (e) {
      debugPrint('CHD conversion error: $e');
      _onNszError(taskId, e.toString());
    } finally {
      ExtractionService.endNotification(taskId);
    }
  }

  Future<void> cia3dsConvert({
    required String taskId,
    required String inputPath,
    required String outputDir,
    String? boot9Path,
    bool ignoreEncryption = false,
    bool deleteOriginals = false,
  }) async {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(taskId: taskId, status: ExtractionStatus.extracting, progress: 0.0);
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);

    final fileName = path.basename(inputPath);
    await ExtractionService.startNotification(taskId, 'Converting', 'Converting $fileName to CIA...');

    try {
      await NszService.convert3dsToCia(
        inputFile: inputPath,
        outputDir: outputDir,
        boot9Path: boot9Path,
        ignoreEncryption: ignoreEncryption,
        onProgress: (progress) {
          _updateProgress(taskId, progress);
          ExtractionService.updateNotification('Converting $fileName... ${(progress * 100).round()}%');
        },
      );
      if (deleteOriginals) _deleteOriginals([inputPath]);
      _onConversionCompleted(taskId);
    } catch (e) {
      debugPrint('3DS→CIA conversion error: $e');
      _onNszError(taskId, e.toString());
    } finally {
      ExtractionService.endNotification(taskId);
    }
  }

  /// Queues [game]'s handler (an update's may differ) for the [files] it
  /// accepts, if any.
  void startGameHandler(String taskId, Game game, List<String> files) {
    final settings = _ref.read(settingsProvider.notifier);
    final handler = settings.activeHandlerFor(game);
    if (handler == null) return;
    final inputs = files.where(handler.accepts).toList();
    if (inputs.isEmpty) return;
    _ref.read(taskQueueProvider.notifier).enqueue(taskId, TaskType.gameHandler, {
      'taskId': taskId,
      'handler': handler.id,
      'inputs': inputs,
      'files': files,
      'chdmanPath': _ref.read(settingsProvider).chdmanPath,
      'isoAsCd': settings.chdIsoAsCd(game.consoleId),
      'keysPath': settings.getNszKeysPath(),
      'boot9Path': settings.getBoot9Path(),
    });
  }

  /// Runs [handler] on each of [inputs] in turn (a game's files after its
  /// download or extraction). Each input's files are deleted only once its
  /// output exists; a failure or a missing tool keeps them and stops.
  Future<void> runGameHandler({
    required String taskId,
    required GameHandler handler,
    required List<String> inputs,
    List<String>? files,
    String? chdmanPath,
    String? keysPath,
    String? boot9Path,
    bool isoAsCd = false,
  }) async {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(taskId: taskId, status: ExtractionStatus.extracting, progress: 0.0);
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);

    if (handler == GameHandler.chdCompress && !await ChdService.isAvailable(chdmanPath)) {
      return _onHandlerEnded(taskId, error: 'Skipped ${handler.label}: chdman not found. Files kept.');
    }

    final game = gameStateManager.state[taskId]?.game;
    final downloadDir = game == null ? '' : _ref.read(settingsProvider.notifier).downloadDirFor(game);
    final verb = handler.label;
    await ExtractionService.startNotification(taskId, verb, '$verb...');
    try {
      for (var i = 0; i < inputs.length; i++) {
        final input = inputs[i];
        final outputDir = path.dirname(input);
        final fileName = path.basename(input);
        void onProgress(double v) {
          _updateProgress(taskId, (i + v) / inputs.length);
          ExtractionService.updateNotification('$verb $fileName... ${(v * 100).round()}%');
        }

        final consumed = handler == GameHandler.chdCompress ? ChdService.consumedFiles(input, within: files?.toSet()) : [input];
        switch (handler) {
          case GameHandler.chdCompress:
            await ChdService().convert(
                inputPath: input, outputDir: outputDir, chdmanPath: chdmanPath, onProgress: onProgress, isoAsCd: isoAsCd);
          case GameHandler.cia3ds:
            await NszService.convert3dsToCia(inputFile: input, outputDir: outputDir, boot9Path: boot9Path, onProgress: onProgress);
          case GameHandler.nszDecompress:
            await NszService.decompressNsz(nszFilePath: input, outputDir: outputDir, keysPath: keysPath, onProgress: onProgress);
        }

        for (final f in consumed) {
          try {
            await File(f).delete();
          } catch (e) {
            debugPrint('Could not delete $f: $e');
          }
        }
        if (downloadDir.isNotEmpty && path.equals(outputDir, downloadDir)) {
          final snap = _ref.read(librarySnapshotProvider(downloadDir).notifier);
          for (final f in consumed) {
            snap.markFileRemoved(path.basename(f));
          }
          snap.markFileAdded('${path.basenameWithoutExtension(input)}${handler.output}');
        }
      }
      _onHandlerEnded(taskId);
    } catch (e) {
      debugPrint('${handler.id} failed: $e');
      _onHandlerEnded(taskId, error: e.toString());
    } finally {
      ExtractionService.endNotification(taskId);
    }
  }

  /// Ends a handler task: the queue row shows the error, if any, but the game
  /// stays "extracted" — its files are usable, and a failed extraction would
  /// offer to re-extract an archive that is already gone.
  void _onHandlerEnded(String taskId, {String? error}) {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    final currentTask = tasks[taskId];
    if (currentTask != null) {
      tasks[taskId] = currentTask.copyWith(status: ExtractionStatus.completed, progress: 1.0, error: error);
      state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    }
    _ref.read(taskQueueProvider.notifier).updateTaskStatus(taskId, error == null ? TaskQueueStatus.completed : TaskQueueStatus.failed, error: error);
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.completed, 1.0, error: error);
  }

  /// The archive tool's extraction (.zip or .rar to any folder), run as a
  /// background task with progress in the task manager and notification.
  /// Unlike a downloaded game's auto-extract, the archive is kept unless
  /// [deleteOriginals] (then every part of a multi-part set goes too).
  Future<void> archiveExtract({
    required String taskId,
    required String archivePath,
    required String outputDir,
    bool deleteOriginals = false,
  }) async {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(taskId: taskId, status: ExtractionStatus.extracting, progress: 0.0);
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);
    final cancel = _cancels[taskId] = Completer<void>();
    // A cancel removes only what this task wrote: a fresh folder goes whole,
    // but Rar Decompress extracts into a folder the user picked (by default
    // the archive's own), where only the entries added since the start go.
    final out = Directory(outputDir);
    final existed = await out.exists();
    final before = existed ? await out.list().map((e) => path.basename(e.path)).toSet() : const <String>{};
    Future<void> discard() async {
      try {
        if (!existed) {
          await out.delete(recursive: true);
          return;
        }
        final added = await out.list().where((e) => !before.contains(path.basename(e.path))).toList();
        for (final e in added) {
          try {
            await e.delete(recursive: true);
          } catch (_) {}
        }
      } catch (_) {}
    }

    // Every path ends with done/failed even after a cancel (a killed isolate
    // and the Android service report an error, RAR runs to the end): then
    // nothing is kept.
    void done() {
      if (cancel.isCompleted) {
        discard();
        return;
      }
      _cancels.remove(taskId);
      if (deleteOriginals) _deleteOriginals(ArchiveExtractService.volumes(archivePath));
      _onConversionCompleted(taskId);
    }

    void failed(String error) {
      if (cancel.isCompleted) {
        discard();
        return;
      }
      _cancels.remove(taskId);
      _onNszError(taskId, error);
    }

    final fileName = path.basename(archivePath);
    if (ArchiveExtractService.archiveKind(archivePath) == ArchiveKind.zip) {
      // Same background path as game auto-extract (foreground service on
      // Android, an isolate elsewhere), which already reports progress.
      await ExtractionService.startExtraction(
        taskId: taskId,
        filePath: archivePath,
        extractionDir: outputDir,
        onProgress: (id, progress) {
          if (!cancel.isCompleted) _updateProgress(id, progress);
        },
        onComplete: (_, __, ___) => done(),
        onError: (_, error, __) => failed(error),
        cancelled: cancel.future,
      );
      return;
    }

    await ExtractionService.startNotification(taskId, 'Extracting', 'Extracting $fileName...');
    try {
      // ponytail: the RAR plugin can't be stopped, so a cancelled RAR runs to
      // the end in the background and its output is deleted then.
      await ArchiveExtractService().extract(archivePath, outputDir, onProgress: (progress) {
        if (cancel.isCompleted) return;
        _updateProgress(taskId, progress);
        ExtractionService.updateNotification('Extracting $fileName... ${(progress * 100).round()}%');
      });
      done();
    } catch (e) {
      debugPrint('Archive extraction error: $e');
      failed(e.toString());
    } finally {
      ExtractionService.endNotification(taskId);
    }
  }

  /// A file explorer job (copy, move, zip) as a background task: progress in
  /// the task manager and the notification, like the conversions.
  Future<void> fileTask({
    required String taskId,
    required String verb,
    required String label,
    required Future<void> Function(FileOpsProgress onProgress) run,
  }) async {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(taskId: taskId, status: ExtractionStatus.extracting, progress: 0.0);
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);
    final cancel = _cancels[taskId] = Completer<void>();

    await ExtractionService.startNotification(taskId, verb, '$verb $label...');
    var lastPct = -1;
    try {
      await run((done, total) {
        // Jobs stop (and clean up) when their progress callback throws.
        if (cancel.isCompleted) throw const TaskCancelledException();
        final progress = total > 0 ? done / total : 0.0;
        final pct = (progress * 100).floor();
        if (pct == lastPct) return; // byte-level callbacks; repaint per percent
        lastPct = pct;
        _updateProgress(taskId, progress);
        ExtractionService.updateNotification('$verb $label... $pct%');
      });
      if (cancel.isCompleted) return; // finished before it saw the cancel
      _onConversionCompleted(taskId);
    } catch (e) {
      if (cancel.isCompleted) return;
      debugPrint('$verb failed: $e');
      _onNszError(taskId, e is StateError ? e.message : e.toString());
    } finally {
      _cancels.remove(taskId);
      ExtractionService.endNotification(taskId);
    }
  }

  Future<void> ps4Pkg({
    required String taskId,
    required String mode,
    required String input,
    required String outputDir,
  }) async {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    tasks[taskId] = ExtractionTaskState(taskId: taskId, status: ExtractionStatus.extracting, progress: 0.0);
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, 0.0);

    final verb = mode == 'pack' ? 'Packing' : 'Unpacking';
    final name = path.basename(input);
    var status = '';
    await ExtractionService.startNotification(taskId, verb, '$verb $name...');

    try {
      await NszService.ps4Pkg(
        mode: mode,
        input: input,
        outputDir: outputDir,
        onProgress: (progress) {
          _updateProgress(taskId, progress);
          ExtractionService.updateNotification('$verb $name: $status ${(progress * 100).round()}%');
        },
        onStatus: (s) {
          status = s;
          _updateNote(taskId, s);
        },
      );
      _onConversionCompleted(taskId);
    } catch (e) {
      debugPrint('PS4 PKG $mode error: $e');
      _onNszError(taskId, e.toString());
    } finally {
      ExtractionService.endNotification(taskId);
    }
  }

  /// Forgets a task's progress entry (a cancelled failed task).
  void removeTask(String taskId) {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks)..remove(taskId);
    state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
  }

  void _onConversionCompleted(String taskId) {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    final currentTask = tasks[taskId];
    if (currentTask != null) {
      tasks[taskId] = currentTask.copyWith(status: ExtractionStatus.completed, progress: 1.0);
      state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    }
    _ref.read(taskQueueProvider.notifier).updateTaskStatus(taskId, TaskQueueStatus.completed);
    gameStateManager.updateExtractionState(taskId, ExtractionStatus.completed, 1.0);
  }

  /// A tool's "Delete original when done", run only after its job succeeded.
  /// A file that won't go is left; the job itself still succeeded.
  void _deleteOriginals(List<String> files) {
    for (final f in files) {
      try {
        File(f).deleteSync();
      } catch (e) {
        debugPrint('Could not delete $f: $e');
      }
    }
  }

  /// The .nsz goes before the task reads completed, so nothing sees it done
  /// with the source still there.
  void _onNszCompleted(String taskId, String nszFilePath, {required bool deleteOriginals}) {
    if (deleteOriginals) {
      _deleteOriginals([nszFilePath]);
      final game = gameStateManager.state[taskId]?.game;
      if (game != null) {
        final dir = _ref.read(settingsProvider.notifier).downloadDirFor(game);
        if (dir.isNotEmpty) {
          _ref.read(librarySnapshotProvider(dir).notifier).markFileRemoved(game.filename);
        }
      }
    }
    _onConversionCompleted(taskId);
  }

  void _onNszError(String taskId, String error) {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    final currentTask = tasks[taskId];
    if (currentTask != null) {
      tasks[taskId] = currentTask.copyWith(status: ExtractionStatus.failed, error: error);
      state = state.copyWith(tasks: tasks, isExtracting: _hasActiveExtractions(tasks));
    }

    final queueNotifier = _ref.read(taskQueueProvider.notifier);
    queueNotifier.updateTaskStatus(taskId, TaskQueueStatus.failed, error: error);

    gameStateManager.updateExtractionState(taskId, ExtractionStatus.failed, 0.0, error: error);
  }

  void retryExtraction(String taskId) {
    final taskState = state.getTaskState(taskId);
    if (taskState?.status == ExtractionStatus.failed) {
      final queueNotifier = _ref.read(taskQueueProvider.notifier);
      queueNotifier.enqueue(taskId, TaskType.extraction, {'taskId': taskId});
    }
  }

  void _updateNote(String taskId, String note) {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    final currentTask = tasks[taskId];
    if (currentTask == null) return;
    tasks[taskId] = currentTask.copyWith(note: note);
    state = state.copyWith(tasks: tasks);
  }

  void _updateProgress(String taskId, double progress) {
    debugPrint('Updating progress for task $taskId: $progress');
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    final currentTask = tasks[taskId];
    if (currentTask != null) {
      tasks[taskId] = currentTask.copyWith(progress: progress);
      state = state.copyWith(tasks: tasks);
    }

    gameStateManager.updateExtractionState(taskId, ExtractionStatus.extracting, progress);
  }

  void _updateCompleted(String taskId, String extractionDir, List<String> files) async {
    debugPrint('Marking task $taskId as completed');
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    final currentTask = tasks[taskId];
    if (currentTask != null) {
      tasks[taskId] = currentTask.copyWith(
        status: ExtractionStatus.completed,
        progress: 1.0,
      );
      state = state.copyWith(
        tasks: tasks,
        isExtracting: _hasActiveExtractions(tasks),
      );
    }

    final queueNotifier = _ref.read(taskQueueProvider.notifier);
    queueNotifier.updateTaskStatus(taskId, TaskQueueStatus.completed);

    try {
      await _deleteOriginalFile(taskId);
    } catch (e) {
      debugPrint('Error deleting original file for task $taskId: $e');
    }

    final game = gameStateManager.state[taskId]?.game;
    if (game != null) {
      final dir = _ref.read(settingsProvider.notifier).downloadDirFor(game);
      if (dir.isNotEmpty) {
        final snap = _ref.read(librarySnapshotProvider(dir).notifier);
        snap.markFileRemoved(game.filename);
        final baseNoExt = path.basenameWithoutExtension(game.filename);
        if (_ref.read(settingsProvider.notifier).getExtractToFolder(game.consoleId)) {
          snap.markDirAdded(baseNoExt);
        } else {
          // Root extraction: register the extracted sibling files.
          try {
            await for (final entity in Directory(dir).list(followLinks: false)) {
              if (entity is File && path.basenameWithoutExtension(entity.path) == baseNoExt) {
                snap.markFileAdded(path.basename(entity.path));
              }
            }
          } catch (e) {
            debugPrint('Error indexing extracted files: $e');
          }
        }
      }
    }

    gameStateManager.updateExtractionState(taskId, ExtractionStatus.completed, 1.0);
    if (game != null) startGameHandler(taskId, game, files);
  }

  Future<void> _deleteOriginalFile(String taskId) async {
    final gameState = gameStateManager.state[taskId];
    if (gameState == null) return;

    final game = gameState.game;
    final settingsNotifier = _ref.read(settingsProvider.notifier);
    final downloadDir = settingsNotifier.downloadDirFor(game);
    final filePath = _ref.read(librarySnapshotProvider(downloadDir).notifier).pathFor(game.filename);

    if (await DirectoryService.deleteFile(filePath)) {
      debugPrint('Deleted original file: $filePath');
    } else {
      debugPrint('Failed to delete original file: $filePath');
    }
  }

  void _updateError(String taskId, String error, String extractionDir) {
    final tasks = Map<String, ExtractionTaskState>.from(state.tasks);
    final currentTask = tasks[taskId];
    if (currentTask != null) {
      tasks[taskId] = currentTask.copyWith(
        status: ExtractionStatus.failed,
        error: error,
      );
      state = state.copyWith(
        tasks: tasks,
        isExtracting: _hasActiveExtractions(tasks),
      );
    }

    final queueNotifier = _ref.read(taskQueueProvider.notifier);
    queueNotifier.updateTaskStatus(taskId, TaskQueueStatus.failed, error: error);

    try {
      // Only clean up per-game subfolders. In root-extraction mode the
      // extraction dir IS the console download folder — never delete it.
      final game = gameStateManager.state[taskId]?.game;
      final downloadDir = game != null ? _ref.read(settingsProvider.notifier).downloadDirFor(game) : '';
      final isSubfolder = downloadDir.isNotEmpty && path.normalize(extractionDir) != path.normalize(downloadDir);
      final dir = Directory(extractionDir);
      if (isSubfolder && dir.existsSync()) {
        dir.deleteSync(recursive: true);
        final snap = _ref.read(librarySnapshotProvider(downloadDir).notifier);
        snap.markDirRemoved(path.basename(extractionDir));
      }
    } catch (_) {}

    gameStateManager.updateExtractionState(taskId, ExtractionStatus.failed, 0.0, error: error);
  }

  bool _hasActiveExtractions(Map<String, ExtractionTaskState> tasks) {
    return tasks.values.any((task) => task.status == ExtractionStatus.extracting);
  }
}

/// Thrown from a cancelled job's progress callback to stop it.
class TaskCancelledException implements Exception {
  const TaskCancelledException();
  @override
  String toString() => 'Cancelled';
}
