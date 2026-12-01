import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:retro_toolbox/models/task_queue_model.dart';
import 'package:retro_toolbox/providers/extraction_provider.dart';
import 'package:retro_toolbox/providers/task_queue_provider.dart';
import 'package:retro_toolbox/services/pick.dart';
import 'package:retro_toolbox/theme/style_tokens.dart';
import 'package:retro_toolbox/widgets/kit/kit.dart';
import 'package:retro_toolbox/widgets/pixel_icon/pixel_icons.dart';
import 'package:retro_toolbox/widgets/tool_description.dart';

enum _Mode { unpack, pack }

/// Unpacks a PS4 fake .pkg into a folder, or packs a game or homebrew folder
/// (one with sce_sys/param.sfo) into a fake .pkg, on the embedded Python
/// worker. The job reports its phase, which the status panel shows beside the
/// percent. Fake PKGs only: retail packages need per-console keys.
class Ps4PkgScreen extends ConsumerStatefulWidget {
  const Ps4PkgScreen({super.key});

  @override
  ConsumerState<Ps4PkgScreen> createState() => _Ps4PkgScreenState();
}

class _Ps4PkgScreenState extends ConsumerState<Ps4PkgScreen> {
  _Mode _mode = _Mode.unpack;
  String? _inputPath;
  String? _outputDir;
  bool _outputPicked = false;
  (String, String)? _error;

  bool get _pack => _mode == _Mode.pack;

  void _fail(String line, Object e) {
    if (mounted) setState(() => _error = (line, '$e'));
  }

  void _setMode(_Mode m) => setState(() {
        _mode = m;
        _inputPath = null;
        if (!_outputPicked) _outputDir = null;
        _error = null;
      });

  Future<void> _pickInput() async {
    try {
      final initial = _outputDir ?? (_inputPath != null ? p.dirname(_inputPath!) : null);
      final path = _pack
          ? await pickDirectory(context, title: 'Select the game folder', initialDir: initial)
          : await pickFile(context, title: 'Select a .pkg file', extensions: const ['pkg'], initialDir: initial);
      if (path == null || !mounted) return;
      setState(() {
        _inputPath = path;
        if (!_outputPicked) _outputDir = p.dirname(path);
        _error = null;
      });
    } catch (e) {
      _fail('Could not open the picker', e);
    }
  }

  Future<void> _pickOutput() async {
    try {
      final dir = await pickDirectory(context, title: 'Select output folder', initialDir: _outputDir);
      if (dir == null || !mounted) return;
      setState(() {
        _outputDir = dir;
        _outputPicked = true;
        _error = null;
      });
    } catch (e) {
      _fail('Could not open the folder picker', e);
    }
  }

  void _enqueue() {
    final input = _inputPath, out = _outputDir;
    if (input == null || out == null) return;
    enqueueToolTask(ref, TaskType.ps4Pkg, input, {
      'mode': _pack ? 'pack' : 'unpack',
      'input': input,
      'outputDir': out,
    });
    setState(() {
      _inputPath = null;
      if (!_outputPicked) _outputDir = null;
    });
  }

  StatusPanel _status() {
    final error = _error;
    if (error != null) return StatusPanel.error(line: error.$1, details: error.$2);
    return toolTaskStatus(
      ref.watch(taskQueueProvider),
      ref.watch(extractionProvider),
      TaskType.ps4Pkg,
      name: (t) => p.basename('${t.params['input']}'),
      saved: (t) => t.params['mode'] == 'pack'
          ? savedIn('${p.basename('${t.params['input']}')}.pkg', '${t.params['outputDir']}')
          : savedIn(p.basenameWithoutExtension('${t.params['input']}'), '${t.params['outputDir']}'),
      failed: 'Could not process',
    );
  }

  @override
  Widget build(BuildContext context) {
    final input = _inputPath;
    final canRun = input != null && _outputDir != null;
    return KitScaffold(
      title: 'PS4 PKG',
      subtitle: 'Unpack a .pkg, or pack a folder into one',
      icon: Icons.inventory_2,
      glyph: PixelIcons.fpkgi,
      area: AppArea.tools,
      info: const InfoButton(
        icon: Icons.inventory_2_outlined,
        title: 'PS4 PKG',
        text: 'Unpacks a PS4 fake .pkg into its files and sce_sys metadata, or packs a game or homebrew '
            'folder (one with sce_sys/param.sfo) back into a fake .pkg for a jailbroken console or shadPS4. '
            'Retail-encrypted packages cannot be unpacked. Packing a full game takes a while: the whole image '
            'is signed and encrypted.\n\n'
            'Only use games from a console you own. We do not support or condone piracy.',
      ),
      body: KitColumns(
        endFirstWhenStacked: true,
        start: [
          const KitLabel('Mode'),
          OptionList(children: [
            OptionChoice(
              title: 'Unpack',
              subtitle: 'A .pkg into a folder',
              value: _Mode.unpack,
              groupValue: _mode,
              onSelected: _setMode,
              autofocus: true,
            ),
            OptionChoice(
              title: 'Pack',
              subtitle: 'A game or homebrew folder into a .pkg',
              value: _Mode.pack,
              groupValue: _mode,
              onSelected: _setMode,
            ),
          ]),
          const KitLabel('Input'),
          KitPanel(children: [
            Slot(
              label: _pack ? 'Game folder' : 'PKG file',
              folder: _pack,
              path: input,
              emptyText: _pack ? 'Choose a folder with sce_sys/param.sfo' : 'Choose a .pkg',
              onPick: _pickInput,
            ),
            Slot(label: 'Save to', folder: true, path: _outputDir, emptyText: 'Same folder as the input', onPick: _pickOutput),
          ]),
        ],
        end: [_status()],
      ),
      actionBar: ActionBar(
        primary: KitAction(_pack ? 'Pack to PKG' : 'Unpack PKG', canRun ? _enqueue : null,
            icon: _pack ? Icons.archive_outlined : Icons.unarchive_outlined),
        hints: const [KitHint(PadButton.a, 'Choose'), KitHint(PadButton.b, 'Back')],
        summary: input == null
            ? (_pack ? 'Pick a folder' : 'Pick a .pkg')
            : (_pack ? '${p.basename(input)} → .pkg' : '${p.basename(input)} → folder'),
      ),
    );
  }
}
