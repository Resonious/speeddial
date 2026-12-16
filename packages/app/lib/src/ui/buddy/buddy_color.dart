import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../theme.dart';
import 'buddy_status_glyph.dart';

/// A curated flame color swatch for Buddy sprites and push notifications.
@immutable
class BuddyColorPreset {
  const BuddyColorPreset({required this.name, required this.hex});

  final String name;

  /// Uppercase `#RRGGBB` hex string, or `null` for SpeedDial's default ember.
  final String? hex;
}

/// Curated flame-friendly Buddy sprite colors that stay vivid on both dark
/// ("Graphite") and light ("Paper") themes and in Android notifications.
const List<BuddyColorPreset> kBuddyColorPresets = <BuddyColorPreset>[
  BuddyColorPreset(name: 'Ember', hex: null),
  BuddyColorPreset(name: 'Coral', hex: '#F25C54'),
  BuddyColorPreset(name: 'Rose', hex: '#E84A8A'),
  BuddyColorPreset(name: 'Amber', hex: '#E89B1C'),
  BuddyColorPreset(name: 'Emerald', hex: '#22B573'),
  BuddyColorPreset(name: 'Teal', hex: '#14B8A6'),
  BuddyColorPreset(name: 'Cobalt', hex: '#3B82F6'),
  BuddyColorPreset(name: 'Indigo', hex: '#6366F1'),
  BuddyColorPreset(name: 'Violet', hex: '#9B6BFF'),
  BuddyColorPreset(name: 'Magenta', hex: '#D946EF'),
];

/// Parses a `#RRGGBB` Buddy color string into a Flutter [Color], or returns
/// `null` when [hex] is absent or invalid (meaning default theme ember).
Color? parseBuddyColor(String? hex) {
  final String? normalized = normalizeBuddyColor(hex);
  if (normalized == null) return null;
  final int rgb = int.parse(normalized.substring(1), radix: 16);
  return Color(0xFF000000 | rgb);
}

/// Formats a Flutter [Color] as an uppercase `#RRGGBB` wire string.
String formatBuddyColorHex(Color color) {
  final int r = (color.r * 255).round().clamp(0, 255);
  final int g = (color.g * 255).round().clamp(0, 255);
  final int b = (color.b * 255).round().clamp(0, 255);
  return '#${r.toRadixString(16).padLeft(2, '0')}'
          '${g.toRadixString(16).padLeft(2, '0')}'
          '${b.toRadixString(16).padLeft(2, '0')}'
      .toUpperCase();
}

/// Returns true when [hex] matches one of [kBuddyColorPresets] (including `null`
/// for the default Ember).
bool isPresetBuddyColor(String? hex) {
  final String? normalized = normalizeBuddyColor(hex);
  for (final BuddyColorPreset preset in kBuddyColorPresets) {
    if (preset.hex == normalized) return true;
  }
  return false;
}

/// Human-readable label for a Buddy's configured color.
String buddyColorLabel(String? hex) {
  final String? normalized = normalizeBuddyColor(hex);
  if (normalized == null) return 'Ember (default)';
  for (final BuddyColorPreset preset in kBuddyColorPresets) {
    if (preset.hex == normalized) return preset.name;
  }
  return normalized;
}

/// Interactive sprite color selector with a live [BuddyStatusGlyph] preview,
/// curated flame swatches, and an expandable custom hex + hue picker.
class BuddyColorPicker extends StatefulWidget {
  const BuddyColorPicker({
    super.key,
    required this.value,
    required this.onChanged,
  });

  /// Selected `#RRGGBB` hex string, or `null` for SpeedDial's default ember.
  final String? value;
  final ValueChanged<String?> onChanged;

  @override
  State<BuddyColorPicker> createState() => _BuddyColorPickerState();
}

class _BuddyColorPickerState extends State<BuddyColorPicker> {
  late final TextEditingController _hexController;
  bool _customOpen = false;
  double _hue = 210;

  @override
  void initState() {
    super.initState();
    final String? normalized = normalizeBuddyColor(widget.value);
    _customOpen = normalized != null && !isPresetBuddyColor(normalized);
    _hexController = TextEditingController(text: normalized ?? '#3B82F6');
    final Color? parsed = parseBuddyColor(normalized);
    if (parsed != null) {
      _hue = HSLColor.fromColor(parsed).hue;
    }
  }

  @override
  void didUpdateWidget(BuddyColorPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != oldWidget.value) {
      final String? normalized = normalizeBuddyColor(widget.value);
      if (normalized != null &&
          _hexController.text.trim().toUpperCase() != normalized) {
        _hexController.text = normalized;
        final Color? parsed = parseBuddyColor(normalized);
        if (parsed != null) {
          _hue = HSLColor.fromColor(parsed).hue;
        }
      }
    }
  }

  @override
  void dispose() {
    _hexController.dispose();
    super.dispose();
  }

  void _selectPreset(String? hex) {
    setState(() {
      _customOpen = false;
      if (hex != null) {
        _hexController.text = hex;
        final Color? parsed = parseBuddyColor(hex);
        if (parsed != null) _hue = HSLColor.fromColor(parsed).hue;
      }
    });
    widget.onChanged(hex);
  }

  void _toggleCustom() {
    setState(() {
      _customOpen = !_customOpen;
      if (_customOpen) {
        final String current =
            normalizeBuddyColor(widget.value) ??
            normalizeBuddyColor(_hexController.text) ??
            formatBuddyColorHex(
              HSLColor.fromAHSL(1, _hue, 0.80, 0.54).toColor(),
            );
        _hexController.text = current;
        final Color? parsed = parseBuddyColor(current);
        if (parsed != null) _hue = HSLColor.fromColor(parsed).hue;
        widget.onChanged(current);
      }
    });
  }

  void _onHueChanged(double hue) {
    final Color picked = HSLColor.fromAHSL(1, hue, 0.80, 0.54).toColor();
    final String hex = formatBuddyColorHex(picked);
    setState(() {
      _hue = hue;
      _hexController.value = TextEditingValue(
        text: hex,
        selection: TextSelection.collapsed(offset: hex.length),
      );
    });
    widget.onChanged(hex);
  }

  void _onHexInputChanged(String raw) {
    final String? normalized = normalizeBuddyColor(raw);
    if (normalized == null) return;
    final Color? parsed = parseBuddyColor(normalized);
    if (parsed != null) {
      setState(() => _hue = HSLColor.fromColor(parsed).hue);
    }
    widget.onChanged(normalized);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final SpeedDialColors colors = theme.speedDialColors;
    final bool reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final String? selectedHex = normalizeBuddyColor(widget.value);
    final bool isCustomSelected =
        selectedHex != null && !isPresetBuddyColor(selectedHex);
    final Color? previewColor = parseBuddyColor(selectedHex);

    final Widget customPanel = _customOpen
        ? Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _HueSlider(hue: _hue, onChanged: _onHueChanged),
                const SizedBox(height: 8),
                TextFormField(
                  key: const Key('buddy-color-hex-input'),
                  controller: _hexController,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.allow(RegExp(r'[#0-9a-fA-F]')),
                    LengthLimitingTextInputFormatter(7),
                  ],
                  style: colors.mono,
                  decoration: const InputDecoration(
                    labelText: 'Custom hex (#RRGGBB)',
                    hintText: '#3B82F6',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onChanged: _onHexInputChanged,
                  validator: (String? value) {
                    if (!_customOpen) return null;
                    final String trimmed = (value ?? '').trim();
                    if (!isValidBuddyColor(trimmed)) {
                      return 'Enter a 6-digit hex color like #3B82F6';
                    }
                    return null;
                  },
                ),
              ],
            ),
          )
        : const SizedBox.shrink();

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Container(
                key: const Key('buddy-color-preview'),
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLowest,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: colors.border),
                ),
                child: Center(
                  child: BuddyStatusGlyph(
                    status: BuddyStatus.idle,
                    size: 46,
                    glow: true,
                    color: previewColor,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Text('Sprite color', style: theme.textTheme.titleSmall),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            buddyColorLabel(selectedHex),
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontFamily: isCustomSelected
                                  ? colors.mono.fontFamily
                                  : null,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Used for this Buddy\'s sprite and push notifications.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final BuddyColorPreset preset
                            in kBuddyColorPresets)
                          _ColorSwatch(
                            key: Key(
                              'buddy-color-preset-${preset.hex ?? 'default'}',
                            ),
                            label: preset.hex == null
                                ? 'Ember (default)'
                                : preset.name,
                            fill: preset.hex == null
                                ? scheme.primary
                                : parseBuddyColor(preset.hex)!,
                            selected: selectedHex == preset.hex && !_customOpen,
                            onTap: () => _selectPreset(preset.hex),
                          ),
                        _CustomColorSwatch(
                          key: const Key('buddy-color-custom'),
                          fill: isCustomSelected ? previewColor : null,
                          selected: _customOpen || isCustomSelected,
                          onTap: _toggleCustom,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (reduceMotion)
            customPanel
          else
            AnimatedSize(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: customPanel,
            ),
        ],
      ),
    );
  }
}

class _ColorSwatch extends StatelessWidget {
  const _ColorSwatch({
    super.key,
    required this.label,
    required this.fill,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color fill;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color checkColor = fill.computeLuminance() > 0.45
        ? const Color(0xFF141312)
        : const Color(0xFFFFFFFF);
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: Container(
            width: 30,
            height: 30,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? scheme.onSurface : Colors.transparent,
                width: 2,
              ),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: fill,
                shape: BoxShape.circle,
                border: Border.all(
                  color: scheme.onSurface.withValues(alpha: 0.14),
                  width: 0.75,
                ),
              ),
              child: selected
                  ? Icon(Icons.check, size: 14, color: checkColor)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

class _CustomColorSwatch extends StatelessWidget {
  const _CustomColorSwatch({
    super.key,
    required this.fill,
    required this.selected,
    required this.onTap,
  });

  final Color? fill;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color iconColor = fill == null
        ? scheme.onSurfaceVariant
        : (fill!.computeLuminance() > 0.45
              ? const Color(0xFF141312)
              : const Color(0xFFFFFFFF));
    return Tooltip(
      message: 'Custom color',
      child: Semantics(
        button: true,
        selected: selected,
        label: 'Custom color',
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: Container(
            width: 30,
            height: 30,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? scheme.onSurface : Colors.transparent,
                width: 2,
              ),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: fill ?? scheme.surfaceContainerHighest,
                shape: BoxShape.circle,
                border: Border.all(color: scheme.outline, width: 1),
              ),
              child: Icon(Icons.colorize_outlined, size: 14, color: iconColor),
            ),
          ),
        ),
      ),
    );
  }
}

class _HueSlider extends StatelessWidget {
  const _HueSlider({required this.hue, required this.onChanged});

  final double hue;
  final ValueChanged<double> onChanged;

  static const List<Color> _spectrum = <Color>[
    Color(0xFFE84A4A),
    Color(0xFFE89B1C),
    Color(0xFF84CC16),
    Color(0xFF22B573),
    Color(0xFF14B8A6),
    Color(0xFF3B82F6),
    Color(0xFF8B5CF6),
    Color(0xFFEC4899),
    Color(0xFFE84A4A),
  ];

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color thumbColor = HSLColor.fromAHSL(1, hue, 0.80, 0.54).toColor();
    return SizedBox(
      height: 28,
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Container(
              height: 8,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                gradient: const LinearGradient(colors: _spectrum),
                border: Border.all(
                  color: scheme.onSurface.withValues(alpha: 0.14),
                  width: 0.75,
                ),
              ),
            ),
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 8,
              activeTrackColor: Colors.transparent,
              inactiveTrackColor: Colors.transparent,
              thumbColor: thumbColor,
              overlayColor: thumbColor.withValues(alpha: 0.18),
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            ),
            child: Slider(
              key: const Key('buddy-color-hue-slider'),
              min: 0,
              max: 359,
              value: hue.clamp(0, 359),
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }
}
