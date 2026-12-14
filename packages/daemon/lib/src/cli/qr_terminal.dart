/// Compact UTF-8 terminal QR code renderer using Unicode half-blocks (`▀▄█ `).
library;

import 'package:qr/qr.dart';

/// Renders [data] as a scannable QR code using Unicode half-block characters
/// so two vertical modules fit in every terminal line.
///
/// When [ansi] is true (interactive ANSI terminal), wraps each line in black
/// foreground on white background (`\x1b[30;47m...\x1b[0m`) so scanners read
/// dark modules on a bright quiet zone reliably in both dark and light
/// terminals. When [ansi] is false, emits inverted half-blocks (white filled
/// cells for light modules, spaces for dark modules) for dark-background logs
/// and tests.
String renderTerminalQrCode(
  String data, {
  bool ansi = false,
  int quietZone = 2,
  QrErrorCorrectLevel errorCorrectLevel = QrErrorCorrectLevel.medium,
}) {
  final QrCode qrCode = QrCode(
    payload: QrPayload.fromString(data),
    errorCorrectLevel: errorCorrectLevel,
  );
  final QrImage image = QrImage(qrCode);
  final int size = image.moduleCount;
  final int total = size + quietZone * 2;

  bool isDarkAt(int row, int col) {
    final int r = row - quietZone;
    final int c = col - quietZone;
    if (r < 0 || r >= size || c < 0 || c >= size) return false;
    return image.isDark(r, c);
  }

  final StringBuffer out = StringBuffer();
  for (int row = 0; row < total; row += 2) {
    if (ansi) out.write('\x1b[30;47m');
    for (int col = 0; col < total; col++) {
      final bool topDark = isDarkAt(row, col);
      final bool bottomDark = (row + 1 < total) ? isDarkAt(row + 1, col) : false;
      if (ansi) {
        // Foreground = black (dark module), background = white (light module).
        out.write(switch ((topDark, bottomDark)) {
          (true, true) => '█',
          (true, false) => '▀',
          (false, true) => '▄',
          (false, false) => ' ',
        });
      } else {
        // Plain dark-terminal friendly: filled block = light/quiet zone,
        // space = dark module.
        out.write(switch ((topDark, bottomDark)) {
          (false, false) => '█',
          (false, true) => '▀',
          (true, false) => '▄',
          (true, true) => ' ',
        });
      }
    }
    if (ansi) out.write('\x1b[0m');
    if (row + 2 < total) out.writeln();
  }
  return out.toString();
}
