import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:retro_toolbox/providers/app_state_provider.dart';
import 'package:retro_toolbox/providers/settings_provider.dart';
import 'package:retro_toolbox/services/catalog_service.dart';
import 'package:retro_toolbox/services/pick.dart';
import 'package:retro_toolbox/widgets/settings/rows/value_row.dart';
import 'package:retro_toolbox/widgets/settings/settings_sheet.dart';
import 'package:retro_toolbox/theme/style_tokens.dart';

/// Whether the user imported a catalog of their own (file or URL).
final hasUserCatalogProvider = FutureProvider<bool>((ref) => CatalogService().hasUserCatalog());

/// Settings > Library: where the catalog comes from; opens the source form
/// in a sheet.
class CatalogSourceRow extends ConsumerWidget {
  const CatalogSourceRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final url = ref.watch(settingsProvider.select((s) => s.catalogSourceUrl));
    final mine = ref.watch(hasUserCatalogProvider).valueOrNull;
    return SettingsValueRow(
      title: 'Catalog source',
      subtitle: url != null && url.isNotEmpty
          ? url
          : mine == false
              ? 'The bundled catalog'
              : 'Your imported catalog',
      value: 'Change',
      onTap: () async {
        await showSettingsSheet<void>(
          context,
          title: 'Catalog source',
          subtitle: 'Import a catalog JSON file or load one from a URL.',
          closeLabel: 'Done',
          builder: (_) => const CatalogSourceSetting(startOpen: true),
        );
        ref.invalidate(hasUserCatalogProvider);
      },
    );
  }
}

class CatalogSourceSetting extends ConsumerStatefulWidget {
  const CatalogSourceSetting({super.key, this.startOpen = false});

  /// Show the URL and file choices at once, not the one-line summary.
  final bool startOpen;

  @override
  ConsumerState<CatalogSourceSetting> createState() => _CatalogSourceSettingState();
}

class _CatalogSourceSettingState extends ConsumerState<CatalogSourceSetting> {
  final _catalogService = CatalogService();
  final _urlController = TextEditingController();
  bool _busy = false;
  bool _hasUserCatalog = false;

  /// What the last load did, kept on screen: a snack bar is gone in four
  /// seconds and this is the answer to "did anything happen?".
  CatalogChange? _lastChange;
  late bool _showOptions = widget.startOpen;

  @override
  void initState() {
    super.initState();
    final saved = ref.read(settingsProvider).catalogSourceUrl;
    if (saved != null) _urlController.text = saved;
    _refreshState();
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _refreshState() async {
    final has = await _catalogService.hasUserCatalog();
    if (mounted) setState(() => _hasUserCatalog = has);
  }

  /// [action] reports what the new catalog changed, when there is a catalog
  /// to compare against; [fallbackMsg] covers the cases with nothing to say
  /// (a reset). The report is what the user sees, so a load that changed
  /// nothing says so instead of looking like it worked.
  Future<void> _run(Future<CatalogChange?> Function() action, String fallbackMsg) async {
    setState(() => _busy = true);
    try {
      final change = await action();
      await ref.read(appStateProvider.notifier).reloadConsoles();
      await _refreshState();
      if (mounted) {
        setState(() {
          _showOptions = widget.startOpen;
          _lastChange = change;
        });
      }
      _snack(change?.summary ?? fallbackMsg);
    } catch (e) {
      _snack('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 4)),
    );
  }

  Future<void> _importFile() async {
    final path = await pickFile(context, title: 'Select a catalog JSON file', extensions: ['json']);
    if (path == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setCatalogSourceUrl(null);
    await _run(() => _catalogService.setCatalogFromJson(File(path).readAsStringSync()), 'Catalog imported.');
  }

  Future<void> _loadUrl() async {
    final url = _urlController.text.trim();
    if (url.isEmpty) return;
    await ref.read(settingsProvider.notifier).setCatalogSourceUrl(url);
    await _run(() => _catalogService.setCatalogFromUrl(url), 'Catalog loaded from URL.');
  }

  Future<void> _reset() async {
    await ref.read(settingsProvider.notifier).setCatalogSourceUrl(null);
    _urlController.clear();
    await _run(() async {
      await _catalogService.resetCatalog();
      return null;
    }, 'Catalog reset to the bundled default. Saved games cleared.');
  }

  /// What the last load changed, kept under the row so the answer to "did
  /// anything happen?" is still there after the snack bar has gone.
  Widget _changeNote() {
    final change = _lastChange;
    if (change == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            change.isEmpty ? Icons.info_outline : Icons.cached,
            size: 14,
            color: change.isEmpty ? scheme.onSurfaceVariant : StyleTokens.of(context).success,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              change.summary,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Collapsed state once a catalog is set: one tidy row, options on demand.
    if (_hasUserCatalog && !_showOptions) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.check_circle, size: 18, color: StyleTokens.of(context).success),
              const SizedBox(width: 8),
              const Expanded(child: Text('Using your imported catalog', style: TextStyle(fontWeight: FontWeight.w500))),
              TextButton.icon(
                onPressed: _busy ? null : () => setState(() => _showOptions = true),
                icon: const Icon(Icons.sync, size: 16),
                label: const Text('Load new source'),
              ),
            ],
          ),
          _changeNote(),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _changeNote(),
        Row(
          children: [
            Icon(
              _hasUserCatalog ? Icons.check_circle : Icons.info_outline,
              size: 16,
              color: _hasUserCatalog ? StyleTokens.of(context).success : Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _hasUserCatalog ? 'Using your imported catalog.' : 'Using the bundled catalog (if any).',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        ...[
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _urlController,
                  enabled: !_busy,
                  decoration: const InputDecoration(
                    labelText: 'Catalog URL',
                    hintText: 'https://…/consoles.json',
                    isDense: true,
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.link),
                  ),
                  onSubmitted: (_) => _loadUrl(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _busy ? null : _loadUrl,
                child: _busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Text('Load'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: _busy ? null : _importFile,
                icon: const Icon(Icons.upload_file, size: 16),
                label: const Text('Import file'),
              ),
              const Spacer(),
              if (_hasUserCatalog)
                TextButton.icon(
                  onPressed: _busy ? null : _reset,
                  icon: const Icon(Icons.restore, size: 16),
                  label: const Text('Reset'),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
