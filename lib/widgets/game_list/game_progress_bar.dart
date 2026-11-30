import 'package:flutter/material.dart';
import 'package:retro_toolbox/theme/device_class.dart';
import 'package:retro_toolbox/models/game_state_model.dart';
import 'package:retro_toolbox/utils/formatters.dart';

class GameProgressBar extends StatelessWidget {
  final GameState gameState;

  const GameProgressBar({
    super.key,
    required this.gameState,
  });

  @override
  Widget build(BuildContext context) {
    if (!gameState.showProgressBar) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: gameState.currentProgress,
              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              color: Theme.of(context).colorScheme.primary,
              minHeight: 4,
            ),
          ),
          if (gameState.currentProgress > 0 || gameState.totalBytes > 0)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '${(gameState.currentProgress * 100).toStringAsFixed(1)}%',
                    style: TextStyle(
                      fontSize: DeviceClass.of(context).textFloor,
                      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                  Flexible(
                    child: Text(
                      _getProgressText(gameState),
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: DeviceClass.of(context).textFloor,
                        color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  String _getProgressText(GameState gameState) {
    switch (gameState.status) {
      case GameStatus.downloading:
        if (gameState.evaluatingDownload) return 'Evaluating download strategy...';
        if (gameState.movingToDestination) return gameState.joiningFiles ? 'Joining files...' : 'Moving to destination...';
        final total = gameState.totalBytes;
        final received = gameState.downloadedBytes;
        final size = total > 0 ? '${formatBytes(received)} / ${formatBytes(total)}' : '';
        final speed = formatNetworkSpeed(gameState.networkSpeed);
        var eta = gameState.timeRemaining;
        if (eta <= Duration.zero && total > 0 && gameState.networkSpeed > 0) {
          final remaining = (total - received).clamp(0, total);
          eta = Duration(seconds: (remaining / (gameState.networkSpeed * 1024 * 1024)).round());
        }
        final timeLeft = formatTimeRemaining(eta);
        return [if (size.isNotEmpty) size, speed, if (timeLeft.isNotEmpty) '$timeLeft left'].join(' · ');
      case GameStatus.extracting:
        return gameState.isTransfer ? 'Downloading...' : 'Extracting...';
      case GameStatus.downloadQueued:
        return gameState.evaluatingDownload ? 'Evaluating download strategy...' : 'Queued for download';
      case GameStatus.extractionQueued:
        return gameState.isTransfer ? 'Queued for download' : 'Queued for extraction';
      case GameStatus.downloadPaused:
        return 'Download paused';
      case GameStatus.processing:
        return 'Processing...';
      default:
        return '';
    }
  }
}
