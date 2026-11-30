import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:retro_toolbox/utils/network.dart';

class DownloadService {
  Future<FileDownloader> initialize() async {
    FileDownloader().configure(
      globalConfig: [
        // Disable this queue, use our queue system instead. `null` matched no case and left the
        // desktop cap of 10 tasks, which counts every chunk of a parallel download.
        (Config.holdingQueue, Config.never),
        (Config.requestTimeout, 60),
        (Config.resourceTimeout, 3600),
      ],
      androidConfig: [
        (Config.useCacheDir, Config.never),
        // Write the partial file in the destination folder, so a finished
        // download is a rename instead of a copy out of internal storage
        (Config.useDestinationDir, Config.always),
        (Config.runInForeground, Config.always),
      ],
    );

    FileDownloader().configureNotification(
      running: const TaskNotification(
        'Downloading: {filename}',
        'Progress: {progress} • {networkSpeed} • {timeRemaining}',
      ),
      complete: const TaskNotification(
        'Download Complete',
        '{filename} downloaded successfully',
      ),
      error: const TaskNotification(
        'Download Failed',
        '{filename} failed to download',
      ),
      paused: const TaskNotification(
        'Download Paused',
        '{filename} is paused',
      ),
      progressBar: true,
      tapOpensFile: false,
    );

    await FileDownloader().start(
      doTrackTasks: true,
      markDownloadedComplete: true,
      doRescheduleKilledTasks: false,
    );

    return FileDownloader();
  }

  static const _minChunkedSize = 256 << 20;

  /// Connections for one file. Hosts like archive.org cap each connection at ~1-2 MB/s, so a
  /// big file goes in chunks. Every chunk is a task of its own, and Android's WorkManager runs
  /// at most 20 at once: a parent waiting on chunks that cannot start would never finish.
  static int chunksFor(int? fileSize, int parallelDownloads) {
    if (fileSize == null || fileSize < _minChunkedSize) return 1;
    return (20 ~/ parallelDownloads - 1).clamp(1, 8);
  }

  /// Whether [chunks] connections plus the stitch beat one connection, from measured
  /// rates in bytes/s. The stitch copies the whole file, or all but the first chunk when
  /// that one is renamed into place. Chunks must win by 15% to be worth the extra work.
  static bool chunksPayOff({
    required int fileSize,
    required double single,
    required double parallel,
    required int chunks,
    required double stitchRate,
    required bool renamesFirstChunk,
  }) {
    final copied = renamesFirstChunk ? fileSize * (chunks - 1) / chunks : fileSize.toDouble();
    final split = fileSize / parallel + copied / stitchRate;
    return split < fileSize / single * 0.85;
  }

  /// Bytes/s a stitch can copy into [dir]: a 32 MB write timed there, halved because a
  /// stitch reads and writes the same storage. Null when the folder cannot be written.
  static Future<double?> measureStitchRate(String dir) async {
    final file = File(p.join(dir, '.retro_toolbox_speedtest'));
    try {
      final block = Uint8List(8 << 20);
      final watch = Stopwatch()..start();
      final raf = await file.open(mode: FileMode.write);
      try {
        for (var i = 0; i < 4; i++) {
          await raf.writeFrom(block);
        }
        await raf.flush();
      } finally {
        await raf.close();
      }
      final seconds = watch.elapsedMilliseconds / 1000;
      return seconds > 0 ? (32 << 20) / seconds / 2 : null;
    } catch (_) {
      return null;
    } finally {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  /// Chunks for this download, decided by measuring: one connection against [chunks]
  /// for a few seconds each, and the destination's write speed for the stitch.
  static Future<int> measuredChunks(String url, Map<String, String> headers, String dir, int fileSize, int chunks) async {
    final single = await measureThroughput(url, headers, fileSize, 1);
    final parallel = await measureThroughput(url, headers, fileSize, chunks);
    final stitch = await measureStitchRate(dir);
    if (single == null || parallel == null || stitch == null) return 1;
    final pays = chunksPayOff(
      fileSize: fileSize,
      single: single,
      parallel: parallel,
      chunks: chunks,
      stitchRate: stitch,
      renamesFirstChunk: Platform.isAndroid,
    );
    debugPrint('Chunk probe: 1 conn ${(single / 1e6).toStringAsFixed(1)} MB/s, $chunks conns '
        '${(parallel / 1e6).toStringAsFixed(1)} MB/s, stitch ${(stitch / 1e6).toStringAsFixed(1)} MB/s -> '
        '${pays ? chunks : 1} connection(s)');
    return pays ? chunks : 1;
  }

  Future<DownloadTask> createDownloadTask({
    required String taskId,
    required String url,
    required String fileName,
    required String directory,
    required int parallelDownloads,
    String group = 'default',
    Map<String, String>? headers,
  }) async {
    final requestHeaders = buildDownloadHeaders(url, headers);
    final size = await rangedFileSize(url, requestHeaders);
    var chunks = chunksFor(size, parallelDownloads);
    if (chunks > 1) chunks = await measuredChunks(url, requestHeaders, p.join('/', directory), size!, chunks);
    if (chunks > 1) {
      return ParallelDownloadTask(
        taskId: taskId,
        url: url,
        chunks: chunks,
        filename: fileName,
        baseDirectory: BaseDirectory.root,
        directory: directory,
        group: group,
        updates: Updates.statusAndProgress,
        allowPause: true,
        priority: 5,
        retries: 3,
        headers: requestHeaders,
      );
    }
    return DownloadTask(
      taskId: taskId,
      url: url,
      filename: fileName,
      baseDirectory: BaseDirectory.root,
      directory: directory,
      group: group,
      updates: Updates.statusAndProgress,
      allowPause: true,
      priority: 5,
      retries: 3,
      headers: requestHeaders,
    );
  }

  Future<bool> enqueuedTask(DownloadTask task) async {
    return FileDownloader().enqueue(task);
  }

  Future<bool> pauseTask(DownloadTask task) async {
    return await FileDownloader().pause(task);
  }

  Future<bool> resumeTask(DownloadTask task) async {
    return await FileDownloader().resume(task);
  }

  Future<bool> cancelTask(DownloadTask task) async {
    return await FileDownloader().cancel(task);
  }

  Future<bool> cancelTaskById(String taskId) async {
    return await FileDownloader().cancelTaskWithId(taskId);
  }
}
