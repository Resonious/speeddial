import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme.dart';

/// Height of one model row; shared by the list's `itemExtent` and the
/// keyboard-navigation scroll math.
const double _rowHeight = 44;

/// Sentinel entry representing the default/cleared choice inside
/// [_ModelPickerDialog] when `defaultLabel` is supplied.
const String _kDefaultModelSentinel = '\u0000default-model';

Future<void> showModelPicker(
  BuildContext context, {
  required List<String> models,
  required String? model,
  required ValueChanged<String> onChanged,
  bool providerQualified = false,
  String? defaultLabel,
  VoidCallback? onSelectDefault,
}) => showDialog<void>(
  context: context,
  builder: (_) => _ModelPickerDialog(
    models: models,
    model: model,
    onChanged: onChanged,
    providerQualified: providerQualified,
    defaultLabel: defaultLabel,
    onSelectDefault: onSelectDefault,
  ),
);

/// Compact model selector for the composer's controls row.
///
/// Renders like the row's other dropdowns (monospace 11px, chevron, no
/// underline) but opens a searchable picker dialog instead of a flat menu:
/// providers fronting openrouter advertise hundreds of ids, well past what a
/// plain `DropdownButton` can browse. Raw ids as labels: they are the agent's
/// config values, not display names.
class ModelPickerButton extends StatelessWidget {
  const ModelPickerButton({
    super.key,
    required this.models,
    required this.model,
    required this.onChanged,
    this.providerQualified = false,
  });

  /// Selectable model ids advertised by the agent (ACP config option).
  final List<String> models;

  /// Current model id; the button's label, and the picker's initial
  /// highlight when contained in [models].
  final String? model;

  /// Fires with the newly selected model id.
  final ValueChanged<String>? onChanged;
  final bool providerQualified;

  Future<void> _open(BuildContext context) => showModelPicker(
    context,
    models: models,
    model: model,
    onChanged: onChanged!,
    providerQualified: providerQualified,
  );

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return TextButton(
      key: const Key('composer-model'),
      onPressed: onChanged == null ? null : () => _open(context),
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const WidgetStatePropertyAll<Size>(Size.zero),
        padding: const WidgetStatePropertyAll<EdgeInsets>(
          EdgeInsets.symmetric(horizontal: 8),
        ),
        foregroundColor: WidgetStatePropertyAll<Color>(
          theme.colorScheme.onSurfaceVariant,
        ),
        textStyle: WidgetStatePropertyAll<TextStyle?>(
          context.speedDialColors.mono.copyWith(fontSize: 11),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Flexible(
            child: Text(
              model ?? 'Model',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const Icon(Icons.arrow_drop_down, size: 16),
        ],
      ),
    );
  }
}

/// Searchable model list. Typing filters (case-insensitive substring over the
/// advertised ids, advertised order preserved), arrow keys move the active
/// row, Enter picks it, Escape closes without a pick; the current model
/// starts active and carries the check mark.
class _ModelPickerDialog extends StatefulWidget {
  const _ModelPickerDialog({
    required this.models,
    required this.model,
    required this.onChanged,
    this.providerQualified = false,
    this.defaultLabel,
    this.onSelectDefault,
  });

  final List<String> models;
  final String? model;
  final ValueChanged<String> onChanged;
  final bool providerQualified;
  final String? defaultLabel;
  final VoidCallback? onSelectDefault;

  @override
  State<_ModelPickerDialog> createState() => _ModelPickerDialogState();
}

class _ModelPickerDialogState extends State<_ModelPickerDialog> {
  final TextEditingController _query = TextEditingController();

  /// Owns the search field's focus so arrow keys and Escape are intercepted
  /// at the primary focus node, before the text field's own editing
  /// shortcuts can claim them.
  late final FocusNode _queryFocus = FocusNode(onKeyEvent: _onKeyEvent);
  final ScrollController _scroll = ScrollController();
  late List<String> _matches;
  int _active = 0;
  String? _provider;
  late final List<String> _providers = widget.providerQualified
      ? (widget.models
            .where((String id) => id.contains('/'))
            .map((String id) => id.substring(0, id.indexOf('/')))
            .toSet()
            .toList()
          ..sort())
      : const <String>[];
  double get _itemHeight =>
      widget.providerQualified && _providers.isNotEmpty ? 56 : _rowHeight;

  @override
  void initState() {
    super.initState();
    _matches = _filteredMatches('');
    _active = _activeFor(widget.model);
    _query.addListener(_refilter);
  }

  @override
  void dispose() {
    _query.dispose();
    _queryFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<String> _filteredMatches(String needle) {
    final String? defaultLabel = widget.defaultLabel;
    final bool includeDefault =
        defaultLabel != null &&
        _provider == null &&
        (needle.isEmpty || defaultLabel.toLowerCase().contains(needle));
    return <String>[
      if (includeDefault) _kDefaultModelSentinel,
      for (final String id in widget.models)
        if ((_provider == null || id.startsWith('$_provider/')) &&
            id.toLowerCase().contains(needle))
          id,
    ];
  }

  /// Where [id] sits in the current matches — the row to highlight (or the
  /// top when absent, e.g. after a query narrowed the list).
  int _activeFor(String? id) {
    if (id == null) {
      final int defaultIndex = _matches.indexOf(_kDefaultModelSentinel);
      return defaultIndex < 0 ? 0 : defaultIndex;
    }
    final int index = _matches.indexOf(id);
    return index < 0 ? 0 : index;
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
        _move(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        _move(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.escape:
        Navigator.of(context).pop();
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  void _refilter() {
    final String needle = _query.text.toLowerCase().trim();
    setState(() {
      _matches = _filteredMatches(needle);
      _active = _activeFor(widget.model);
    });
  }

  void _move(int delta) {
    if (_matches.isEmpty) return;
    setState(() {
      _active = (_active + delta).clamp(0, _matches.length - 1);
    });
    // Keep the active row on screen. With the fixed row height the target
    // offset is direct arithmetic — no measuring needed.
    if (!_scroll.hasClients) return;
    final double target = _active * _itemHeight;
    final double lowestVisible =
        _scroll.offset + _scroll.position.viewportDimension - _itemHeight;
    if (target < _scroll.offset) {
      _scroll.jumpTo(target);
    } else if (target > lowestVisible) {
      _scroll.jumpTo(target - _scroll.position.viewportDimension + _itemHeight);
    }
  }

  void _select(String id) {
    Navigator.of(context).pop();
    if (id == _kDefaultModelSentinel) {
      widget.onSelectDefault?.call();
      return;
    }
    widget.onChanged(id);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Dialog(
      child: SizedBox(
        width: 480,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 480),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: TextField(
                  key: const Key('model-picker-query'),
                  controller: _query,
                  focusNode: _queryFocus,
                  autofocus: true,
                  decoration: InputDecoration(
                    hintText: widget.providerQualified
                        ? 'Search providers and models'
                        : 'Search models',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    prefixIconConstraints: const BoxConstraints(minWidth: 36),
                  ),
                  onSubmitted: (String _) {
                    if (_matches.isNotEmpty) _select(_matches[_active]);
                  },
                ),
              ),
              if (_providers.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final provider in <String?>[null, ..._providers])
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              label: Text(provider ?? 'All providers'),
                              selected: _provider == provider,
                              onSelected: (_) {
                                _provider = provider;
                                _refilter();
                              },
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              Flexible(
                child: _matches.isEmpty
                    ? const SizedBox(
                        height: 88,
                        child: Center(child: Text('No matching models')),
                      )
                    : ListView.builder(
                        controller: _scroll,
                        itemExtent: _itemHeight,
                        itemCount: _matches.length,
                        padding: const EdgeInsets.only(bottom: 8),
                        itemBuilder: (BuildContext context, int index) =>
                            _row(theme, index),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// One model row: check mark on the session's current model, highlight on
  /// the active (keyboard/hover) row.
  Widget _row(ThemeData theme, int index) {
    final String id = _matches[index];
    final bool isDefault = id == _kDefaultModelSentinel;
    final bool selected = isDefault ? widget.model == null : id == widget.model;
    final bool active = index == _active;
    return InkWell(
      onTap: () => _select(id),
      onHover: (bool hovered) {
        if (hovered && !active) setState(() => _active = index);
      },
      child: ColoredBox(
        color: active ? theme.hoverColor : Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: 20,
                  child: selected
                      ? Icon(
                          Icons.check,
                          size: 16,
                          color: theme.colorScheme.onSurface,
                        )
                      : null,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: isDefault
                      ? Text(
                          widget.defaultLabel!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontStyle: FontStyle.italic,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        )
                      : widget.providerQualified && id.contains('/')
                      ? Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              id.substring(id.indexOf('/') + 1),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium,
                            ),
                            Text(
                              id.substring(0, id.indexOf('/')),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        )
                      : Text(
                          id,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.speedDialColors.mono.copyWith(
                            fontSize: 13,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
