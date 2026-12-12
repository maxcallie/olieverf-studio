import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:olieverf_studio/painter/models.dart';
import 'package:olieverf_studio/painter/svg_export.dart';
import 'package:olieverf_studio/pet/pet_engine.dart';

/// Brown "dog" (ellipse) on grass, black nose, two dark eyes, pink tongue.
SourceImage _fakePet(int w, int h) {
  final rgba = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      double d(double cx, double cy, double rx, double ry) =>
          ((x - cx * w) / (rx * w)) * ((x - cx * w) / (rx * w)) +
          ((y - cy * h) / (ry * h)) * ((y - cy * h) / (ry * h));
      var c = [70, 140, 60]; // grass
      if (d(0.5, 0.55, 0.3, 0.35) < 1) c = [170, 115, 70]; // body
      if (d(0.5, 0.62, 0.06, 0.06) < 1) c = [230, 120, 150]; // tongue
      if (d(0.5, 0.52, 0.07, 0.05) < 1) c = [25, 20, 20]; // nose
      if (d(0.4, 0.4, 0.025, 0.025) < 1) c = [15, 15, 15]; // eyes
      if (d(0.6, 0.4, 0.025, 0.025) < 1) c = [15, 15, 15];
      rgba[o] = c[0];
      rgba[o + 1] = c[1];
      rgba[o + 2] = c[2];
      rgba[o + 3] = 255;
    }
  }
  return SourceImage(w, h, rgba);
}

const _guide = PetGuide(
  lasso: [0.15, 0.15, 0.85, 0.15, 0.85, 0.95, 0.15, 0.95],
  noseX: 0.5,
  noseY: 0.52,
  eyes: [0.4, 0.4, 0.6, 0.4],
);

SourceImage _load(String path, int maxSide) {
  var im = img.decodeImage(File(path).readAsBytesSync())!;
  if (im.width > maxSide || im.height > maxSide) {
    im = im.width >= im.height
        ? img.copyResize(im, width: maxSide)
        : img.copyResize(im, height: maxSide);
  }
  final rgba = Uint8List(im.width * im.height * 4);
  var o = 0;
  for (var y = 0; y < im.height; y++) {
    for (var x = 0; x < im.width; x++) {
      final p = im.getPixel(x, y);
      rgba[o++] = p.r.toInt();
      rgba[o++] = p.g.toInt();
      rgba[o++] = p.b.toInt();
      rgba[o++] = 255;
    }
  }
  return SourceImage(im.width, im.height, rgba);
}

void main() {
  test('polygon fill and outline tracing', () {
    final m = fillPolygon([2, 2, 18, 2, 18, 12, 2, 12], 20, 15);
    var count = 0;
    for (final v in m) {
      count += v;
    }
    expect(count, 16 * 10);
    final o = traceOutline(m, 20, 15, 5 * 20 + 5);
    // perimeter of a 16 x 10 block of pixels
    expect(o.length ~/ 2, 2 * (16 + 10) - 4);
  });

  test('finds the pet, its nose, eyes and tongue', () {
    final a = analysePet(_fakePet(240, 200), _guide, 7);
    expect(a.outline.length, greaterThan(100));
    // outline stays around the body, not the lasso box
    var minX = 1e9, maxX = -1e9;
    for (var i = 0; i < a.outline.length; i += 2) {
      if (a.outline[i] < minX) minX = a.outline[i];
      if (a.outline[i] > maxX) maxX = a.outline[i];
    }
    expect(minX, closeTo(0.2 * 240, 12));
    expect(maxX, closeTo(0.8 * 240, 12));
    expect(a.noseX, closeTo(120, 6));
    expect(a.noseRx, closeTo(0.07 * 240, 8));
    expect(a.eyeOpen, isTrue);
    expect(a.tongue, isNotNull);
  });

  test('drawing is finite, deterministic and exports', () {
    final src = _fakePet(200, 160);
    final p1 = drawPet(src, _guide, const PetSettings());
    final p2 = drawPet(src, _guide, const PetSettings());
    expect(p1.strokes, isNotEmpty);
    expect(p1.strokes.length, p2.strokes.length);
    for (final s in p1.strokes) {
      expect(s.pointCount, greaterThanOrEqualTo(2));
      for (final v in s.points) {
        expect(v.isFinite, isTrue);
      }
    }
    final svg = paintingToSvg(p1);
    expect(svg.trim(), endsWith('</svg>'));
    for (final es in EyeStyle.values) {
      for (final ex in [0.0, 1.0, 2.0]) {
        final p = drawPet(src, _guide,
            PetSettings(eyeStyle: es, exaggerate: ex, mouth: ex != 2));
        expect(p.strokes, isNotEmpty);
      }
    }
  });

  test('works without eyes and with a sloppy loop', () {
    final p = drawPet(
      _fakePet(160, 160),
      const PetGuide(lasso: [0.0, 0.0, 1.0, 0.0, 1.0, 1.0], noseX: 0.5, noseY: 0.52),
      const PetSettings(),
    );
    expect(p.strokes, isNotEmpty);
    final q = drawPet(
      _fakePet(160, 160),
      const PetGuide(lasso: [0.5, 0.5], noseX: 0.5, noseY: 0.52),
      const PetSettings(),
    );
    expect(q.strokes, isNotEmpty);
  });

  test('pet gallery', () {
    final out = Platform.environment['GALLERY_OUT'];
    if (out == null) return;
    Directory(out).createSync(recursive: true);
    final dog = _load('ci/test_dog.jpg', 600);
    const g = PetGuide(
      lasso: [
        0.311, 0.389, 0.37, 0.361, 0.489, 0.367, 0.533, 0.422, 0.563, 0.489, //
        0.563, 0.556, 0.533, 0.622, 0.533, 0.767, 0.474, 0.778, 0.4, 0.794,
        0.348, 0.778, 0.341, 0.622, 0.319, 0.556, 0.319, 0.467,
      ],
      noseX: 0.422,
      noseY: 0.433,
      eyes: [0.376, 0.413, 0.447, 0.402],
    );
    for (final ex in [0.0, 1.0, 2.0]) {
      final p = drawPet(dog, g, PetSettings(exaggerate: ex));
      File('$out/huisdier_karikatuur_${ex.toStringAsFixed(0)}.svg')
          .writeAsStringSync(paintingToSvg(p, outputScale: 1));
    }
    final fake = drawPet(_fakePet(300, 240), _guide, const PetSettings());
    File('$out/huisdier_test.svg')
        .writeAsStringSync(paintingToSvg(fake, outputScale: 1));
  });
}
