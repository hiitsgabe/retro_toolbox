import 'package:retro_toolbox/models/game_model.dart';

enum GameStatus {
  init,
  loading,
  ready,
  downloadQueued,
  downloading,
  downloadPaused,
  downloaded,
  extractionQueued,
  extracting,
  extracted,
  downloadFailed,
  extractionFailed,
  processing,
  error,
}

enum GameAction {
  download,
  pause,
  resume,
  cancel,
  extract,
  retryDownload,
  retryExtraction,
  loading,
  none,
}

class GameState {
  final Game game;
  final GameStatus status;
  final double downloadProgress;
  final double extractionProgress;
  final double networkSpeed;
  final Duration timeRemaining;

  /// Total the downloader reported for this transfer; 0 when the server sends
  /// no Content-Length. [totalBytes] falls back to the catalog's size.
  final int expectedBytes;
  final bool isInteractable;
  final Set<GameAction> availableActions;
  final bool showProgressBar;
  final double currentProgress;
  final String? errorMessage;
  final bool hasJustCompleted;

  /// A network transfer (SMB/FTP download or zip) run as a file task. It
  /// reports through the extraction states but reads and files as a download.
  final bool isTransfer;

  /// Where a transfer writes its file, when known (lets a finished archive offer Extract).
  final String? outputPath;

  /// A finished download being copied from the downloader's staging file to
  /// the download dir; [currentProgress] is then the copy progress.
  final bool movingToDestination;

  /// The copy above is a parallel download's chunks being joined into one file.
  final bool joiningFiles;

  /// Before a download starts: timing connections to choose single or chunked.
  final bool evaluatingDownload;

  const GameState({
    required this.game,
    this.status = GameStatus.init,
    this.downloadProgress = 0.0,
    this.extractionProgress = 0.0,
    this.networkSpeed = 0.0,
    this.timeRemaining = Duration.zero,
    this.expectedBytes = 0,
    this.isInteractable = true,
    this.availableActions = const {GameAction.loading},
    this.showProgressBar = false,
    this.currentProgress = 0.0,
    this.errorMessage,
    this.hasJustCompleted = false,
    this.isTransfer = false,
    this.outputPath,
    this.movingToDestination = false,
    this.joiningFiles = false,
    this.evaluatingDownload = false,
  });

  GameState copyWith({
    GameStatus? status,
    double? downloadProgress,
    double? extractionProgress,
    double? networkSpeed,
    Duration? timeRemaining,
    int? expectedBytes,
    bool? isSelected,
    bool? isInteractable,
    Set<GameAction>? availableActions,
    bool? showProgressBar,
    double? currentProgress,
    String? errorMessage,
    bool? hasJustCompleted,
    bool? movingToDestination,
    bool? joiningFiles,
    bool? evaluatingDownload,
  }) {
    return GameState(
      game: game,
      status: status ?? this.status,
      downloadProgress: downloadProgress ?? this.downloadProgress,
      extractionProgress: extractionProgress ?? this.extractionProgress,
      networkSpeed: networkSpeed ?? this.networkSpeed,
      timeRemaining: timeRemaining ?? this.timeRemaining,
      expectedBytes: expectedBytes ?? this.expectedBytes,
      isInteractable: isInteractable ?? this.isInteractable,
      availableActions: availableActions ?? this.availableActions,
      showProgressBar: showProgressBar ?? this.showProgressBar,
      currentProgress: currentProgress ?? this.currentProgress,
      // A move to any non-failed status (retry queued, running, done) drops the old error.
      errorMessage: errorMessage ?? (status == null || status == GameStatus.downloadFailed || status == GameStatus.extractionFailed ? this.errorMessage : null),
      hasJustCompleted: hasJustCompleted ?? this.hasJustCompleted,
      isTransfer: isTransfer,
      outputPath: outputPath,
      movingToDestination: movingToDestination ?? this.movingToDestination,
      joiningFiles: joiningFiles ?? this.joiningFiles,
      evaluatingDownload: evaluatingDownload ?? this.evaluatingDownload,
    );
  }

  /// The size to show: what the transfer reports, or the catalog's value when the
  /// server sends no Content-Length.
  int get totalBytes => expectedBytes > 0 ? expectedBytes : game.size;

  /// Bytes of the transfer already on the way, from [currentProgress].
  int get downloadedBytes => (currentProgress.clamp(0.0, 1.0) * totalBytes).round();

  String get statusText {
    switch (status) {
      case GameStatus.init:
      case GameStatus.loading:
        return 'Loading';
      case GameStatus.ready:
        return 'Ready';
      case GameStatus.downloadQueued:
        return 'Dl. Queued';
      case GameStatus.downloading:
        return 'Downloading';
      case GameStatus.downloadPaused:
        return 'Paused';
      case GameStatus.downloaded:
        return 'Downloaded';
      case GameStatus.extractionQueued:
        return isTransfer ? 'Dl. Queued' : 'Ex. Queued';
      case GameStatus.extracting:
        return isTransfer ? 'Downloading' : 'Extracting';
      case GameStatus.extracted:
        return 'Extracted';
      case GameStatus.downloadFailed:
        return 'Download Failed';
      case GameStatus.extractionFailed:
        return 'Extraction Failed';
      case GameStatus.processing:
        return 'Processing';
      case GameStatus.error:
        return 'Error';
    }
  }

  bool get isActive {
    return status == GameStatus.downloadQueued ||
        status == GameStatus.downloading ||
        status == GameStatus.downloadPaused ||
        status == GameStatus.extractionQueued ||
        status == GameStatus.extracting ||
        status == GameStatus.processing;
  }

  bool get hasError {
    return status == GameStatus.downloadFailed || status == GameStatus.extractionFailed;
  }
}
