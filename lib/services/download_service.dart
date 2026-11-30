import 'package:background_downloader/background_downloader.dart';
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

  /// archive.org serves ~1-2 MB/s per connection; buzzheavier gave 37 MB/s on one.
  static bool capsEachConnection(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host == 'archive.org' || host.endsWith('.archive.org');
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
    // Only hosts that cap each connection gain from chunks; elsewhere the stitch is pure cost.
    final chunks = capsEachConnection(url) ? chunksFor(await rangedFileSize(url, requestHeaders), parallelDownloads) : 1;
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
