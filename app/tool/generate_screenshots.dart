import 'dart:io';
import 'package:image/image.dart' as img;

void main() {
  final logoFile = File('assets/punch-force-logo.png');
  final logoBytes = logoFile.readAsBytesSync();
  final logo = img.decodeImage(logoBytes)!;

  // Screenshot 1: Login Screen mockup (1080x1920)
  final shot1 = img.Image(width: 1080, height: 1920);
  img.fill(shot1, color: img.ColorRgb8(7, 59, 58)); // Dark teal
  // Draw inner white card
  img.fillRect(shot1, x1: 90, y1: 300, x2: 990, y2: 1620, color: img.ColorRgb8(255, 255, 255), radius: 40);
  final resizedLogo1 = img.copyResize(logo, width: 240, height: 240);
  img.compositeImage(shot1, resizedLogo1, dstX: 420, dstY: 400);
  File('assets/screenshot1.png').writeAsBytesSync(img.encodePng(shot1));

  // Screenshot 2: Scanner Screen mockup (1080x1920)
  final shot2 = img.Image(width: 1080, height: 1920);
  img.fill(shot2, color: img.ColorRgb8(15, 32, 39));
  // Draw header card
  img.fillRect(shot2, x1: 60, y1: 100, x2: 1020, y2: 240, color: img.ColorRgb8(32, 58, 67), radius: 30);
  // Camera view box
  img.fillRect(shot2, x1: 60, y1: 500, x2: 1020, y2: 1600, color: img.ColorRgb8(0, 0, 0), radius: 40);
  File('assets/screenshot2.png').writeAsBytesSync(img.encodePng(shot2));

  print('Generated assets/screenshot1.png and assets/screenshot2.png');
}
