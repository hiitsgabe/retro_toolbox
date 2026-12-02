import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/models/extraction_model.dart';
import 'package:retro_toolbox/models/task_queue_model.dart';
import 'package:retro_toolbox/widgets/kit/status_panel.dart';
import 'package:retro_toolbox/widgets/kit/tool_tasks.dart';

void main() {
  final queue = TaskQueueState(tasks: [
    QueuedTask(id: 't1', type: TaskType.ps4Pkg, status: TaskQueueStatus.running, params: const {'input': '/ps4/CUSA00001.pkg'}, createdAt: DateTime(2026)),
  ]);
  StatusPanel panel(ExtractionTaskState task) => toolTaskStatus(queue, ExtractionState(tasks: {'t1': task}), TaskType.ps4Pkg, name: (t) => 'x', saved: (t) => 'y');

  test('a running task shows its phase beside the percent', () {
    final p = panel(const ExtractionTaskState(taskId: 't1', status: ExtractionStatus.extracting, progress: 0.42, note: 'Encrypting'));
    expect(p.items.single.note, 'Encrypting · 42%');
    expect(p.items.single.progress, 0.42);
  });

  test('a phase with no progress yet shows the phase alone', () {
    final p = panel(const ExtractionTaskState(taskId: 't1', status: ExtractionStatus.extracting, note: 'Reading package'));
    expect(p.items.single.note, 'Reading package');
  });

  test('without a phase the item has no note', () {
    final p = panel(const ExtractionTaskState(taskId: 't1', status: ExtractionStatus.extracting, progress: 0.5));
    expect(p.items.single.note, isNull);
  });
}
