import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../theme.dart';

/// Displays a native bottom sheet (constrained on desktop) for an intercepted
/// HTML `<select>` dropdown menu.
///
/// Returns the chosen option index/indices, or `null` when dismissed without
/// changing the selection.
Future<List<int>?> showBrowserSelectSheet(
  BuildContext context,
  BrowserSelectMenu menu,
) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<List<int>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    backgroundColor: cs.surfaceContainerHigh,
    constraints: const BoxConstraints(maxWidth: 480),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (BuildContext ctx) => _BrowserSelectSheetBody(menu: menu),
  );
}

class _BrowserSelectSheetBody extends StatefulWidget {
  const _BrowserSelectSheetBody({required this.menu});

  final BrowserSelectMenu menu;

  @override
  State<_BrowserSelectSheetBody> createState() =>
      _BrowserSelectSheetBodyState();
}

class _BrowserSelectSheetBodyState extends State<_BrowserSelectSheetBody> {
  final TextEditingController _searchController = TextEditingController();
  late final Set<int> _selectedIndices = <int>{
    for (final BrowserSelectOption opt in widget.menu.options)
      if (opt.selected) opt.index,
  };
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<BrowserSelectOption> get _filteredOptions {
    if (_query.isEmpty) return widget.menu.options;
    final String needle = _query.toLowerCase();
    return widget.menu.options
        .where(
          (BrowserSelectOption o) =>
              o.label.toLowerCase().contains(needle) ||
              (o.group?.toLowerCase().contains(needle) ?? false),
        )
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final SpeedDialColors sd = theme.speedDialColors;
    final String heading = (widget.menu.label?.trim().isNotEmpty ?? false)
        ? widget.menu.label!.trim()
        : (widget.menu.multiple ? 'Select options' : 'Select option');
    final bool showSearch = widget.menu.options.length >= 12;
    final List<BrowserSelectOption> options = _filteredOptions;
    final double maxHeight = MediaQuery.sizeOf(context).height * 0.65;
    final double bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 12, 10),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      heading,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (widget.menu.multiple)
                    FilledButton(
                      onPressed: () {
                        final List<int> sorted = _selectedIndices.toList()
                          ..sort();
                        Navigator.of(context).pop(sorted);
                      },
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                      ),
                      child: Text(
                        _selectedIndices.isEmpty
                            ? 'Apply'
                            : 'Apply (${_selectedIndices.length})',
                      ),
                    )
                  else
                    IconButton(
                      tooltip: 'Close',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                ],
              ),
            ),
            if (showSearch)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: TextField(
                  key: const Key('browser-select-filter'),
                  controller: _searchController,
                  onChanged: (String value) =>
                      setState(() => _query = value.trim()),
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: 'Filter options…',
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear filter',
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                            icon: const Icon(Icons.close_rounded, size: 16),
                          ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: sd.border),
                    ),
                  ),
                ),
              ),
            Divider(height: 1, thickness: 1, color: sd.border),
            Flexible(
              child: options.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: 28,
                        horizontal: 16,
                      ),
                      child: Text(
                        'No matching options',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    )
                  : ListView.builder(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      itemCount: options.length,
                      itemBuilder: (BuildContext ctx, int idx) {
                        final BrowserSelectOption opt = options[idx];
                        final String? prevGroup = idx > 0
                            ? options[idx - 1].group
                            : null;
                        final bool showGroupHeader =
                            opt.group != null && opt.group != prevGroup;
                        final bool selected = _selectedIndices.contains(
                          opt.index,
                        );
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            if (showGroupHeader)
                              Padding(
                                padding: EdgeInsets.fromLTRB(
                                  18,
                                  idx == 0 ? 6 : 12,
                                  18,
                                  4,
                                ),
                                child: Text(
                                  opt.group!,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 0.4,
                                  ),
                                ),
                              ),
                            InkWell(
                              onTap: opt.disabled
                                  ? null
                                  : () {
                                      if (widget.menu.multiple) {
                                        setState(() {
                                          if (selected) {
                                            _selectedIndices.remove(opt.index);
                                          } else {
                                            _selectedIndices.add(opt.index);
                                          }
                                        });
                                      } else {
                                        Navigator.of(
                                          context,
                                        ).pop(<int>[opt.index]);
                                      }
                                    },
                              child: Container(
                                color: selected && !widget.menu.multiple
                                    ? cs.primary.withValues(alpha: 0.10)
                                    : null,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 18,
                                  vertical: 12,
                                ),
                                child: Row(
                                  children: <Widget>[
                                    if (widget.menu.multiple) ...<Widget>[
                                      Icon(
                                        selected
                                            ? Icons.check_box_rounded
                                            : Icons
                                                  .check_box_outline_blank_rounded,
                                        size: 20,
                                        color: opt.disabled
                                            ? cs.onSurface.withValues(
                                                alpha: 0.35,
                                              )
                                            : (selected
                                                  ? cs.primary
                                                  : cs.onSurfaceVariant),
                                      ),
                                      const SizedBox(width: 12),
                                    ],
                                    Expanded(
                                      child: Text(
                                        opt.label.isEmpty
                                            ? opt.value
                                            : opt.label,
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                              color: opt.disabled
                                                  ? cs.onSurface.withValues(
                                                      alpha: 0.38,
                                                    )
                                                  : (selected
                                                        ? cs.primary
                                                        : cs.onSurface),
                                              fontWeight: selected
                                                  ? FontWeight.w600
                                                  : FontWeight.w400,
                                            ),
                                      ),
                                    ),
                                    if (!widget.menu.multiple && selected)
                                      Icon(
                                        Icons.check_rounded,
                                        size: 20,
                                        color: cs.primary,
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
