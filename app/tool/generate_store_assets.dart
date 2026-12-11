import 'dart:io';
import 'package:image/image.dart' as img;

void main() {
  final logoFile = File('assets/punch-force-logo.png');
  if (!logoFile.existsSync()) {
    print('Logo file assets/punch-force-logo.png not found');
    return;
  }
  final logoBytes = logoFile.readAsBytesSync();
  final logo = img.decodeImage(logoBytes);
  if (logo == null) {
    print('Could not decode logo image');
    return;
  }

  // 1. App Icon 512x512 PNG
  final iconCanvas = img.Image(width: 512, height: 512);
  img.fill(iconCanvas, color: img.ColorRgb8(7, 59, 58)); // Dark teal theme background
  final resizedLogo512 = img.copyResize(logo, width: 380, height: 380);
  img.compositeImage(
    iconCanvas,
    resizedLogo512,
    dstX: (512 - resizedLogo512.width) ~/ 2,
    dstY: (512 - resizedLogo512.height) ~/ 2,
  );
  final iconOut = File('assets/app-icon-512.png');
  iconOut.writeAsBytesSync(img.encodePng(iconCanvas));
  print('Saved: ${iconOut.path} (512x512)');

  // 2. Feature Graphic 1024x500 PNG
  final featureCanvas = img.Image(width: 1024, height: 500);
  img.fill(featureCanvas, color: img.ColorRgb8(7, 59, 58));
  final resizedLogoFeature = img.copyResize(logo, width: 360, height: 360);
  img.compositeImage(
    featureCanvas,
    resizedLogoFeature,
    dstX: (1024 - resizedLogoFeature.width) ~/ 2,
    dstY: (500 - resizedLogoFeature.height) ~/ 2,
  );
  final featureOut = File('assets/feature-graphic-1024x500.png');
  featureOut.writeAsBytesSync(img.encodePng(featureCanvas));
  print('Saved: ${featureOut.path} (1024x500)');
}
