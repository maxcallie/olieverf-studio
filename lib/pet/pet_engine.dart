import 'dart:math' as math;
import 'dart:typed_data';

import '../painter/color_map.dart' show clamp01;
import '../painter/image_ops.dart';
import '../painter/models.dart';
import '../painter/sketch_engine.dart'
    show chamferDistance, components, fitColorModel;

/// Pet caricature in ballpoint pen: one loose outline of the animal, a big
/// scribbled nose, dot (or dash) eyes and a tongue or a little smile.
///
/// The user helps once: a rough loop around the pet, a tap on the nose and
/// (optionally) taps on the eyes. Everything else is measured from the photo.
///
/// Pure Dart, no Flutter imports, so it runs in a background isolate.

/// What the user pointed out. All coordinates are relative (0..1).
class PetGuide {
  const PetGuide({
    required this.lasso,
    required this.noseX,
    required this.noseY,
    this.eyes = const [],
  });

  /// Rough loop around the pet: x0, y0, x1, y1, ...
  final List<double> lasso;
  final double noseX, noseY;

  /// Zero, one or two eyes: x0, y0, x1, y1.
  final List<double> eyes;

  int get eyeCount => eyes.length ~/ 2;
}

enum EyeStyle {
  auto('Auto'),
  open('Open'),
  closed('Dicht');

  const EyeStyle(this.label);
  final String label;
}

class PetSettings {
  const PetSettings({
    this.workSize = 600,
    this.exaggerate = 1.0,
    this.noseSize = 1.0,
    this.lineWidth = 1.0,
    this.ink = 0x1F2A8C,
    this.paper = 0xF2ECDF,
    this.eyeStyle = EyeStyle.auto,
    this.mouth = true,
    this.seed = 7,
  });

  final int workSize;

  /// 0 = true to the photo, 1 = default caricature, 2 = wild.
  final double exaggerate;

  /// Extra multiplier on the (already enlarged) nose.
  final double noseSize;
  final double lineWidth;

  /// 0xRRGGBB
  final int ink;
  final int paper;
  final EyeStyle eyeStyle;

  /// Draw a tongue / smile.
  final bool mouth;
  final int seed;

  PetSettings copyWith({
    int? workSize,
    double? exaggerate,
    double? noseSize,
    double? lineWidth,
    int? ink,
    int? paper,
    EyeStyle? eyeStyle,
    bool? mouth,
    int? seed,
  }) {
    return PetSettings(
      workSize: workSize ?? this.workSize,
      exaggerate: exaggerate ?? this.exaggerate,
      noseSize: noseSize ?? this.noseSize,
      lineWidth: lineWidth ?? this.lineWidth,
      ink: ink ?? this.ink,
      paper: paper ?? this.paper,
      eyeStyle: eyeStyle ?? this.eyeStyle,
      mouth: mouth ?? this.mouth,
      seed: seed ?? this.seed,
    );
  }
}

/// Everything measured from the photo. Expensive (segmentation), so it is
/// computed once per guide and reused when only the drawing settings change.
class PetAnalysis {
  const PetAnalysis({
    required this.width,
    required this.height,
    required this.outline,
    required this.noseX,
    required this.noseY,
    required this.noseRx,
    required this.noseRy,
    required this.eyes,
    required this.eyeOpen,
    this.tongue,
  });

  final int width, height;

  /// Closed outline of the pet (x, y interleaved, ~1 px apart).
  final Float32List outline;
  final double noseX, noseY, noseRx, noseRy;

  /// Eye positions in px (x, y interleaved).
  final List<double> eyes;
  final bool eyeOpen;

  /// Tongue box: left, top, right, bottom (px) or null.
  final List<double>? tongue;
}

Painting drawPet(SourceImage src, PetGuide guide, PetSettings s) =>
    renderPet(analysePet(src, guide, s.seed), s);

// ------------------------------------------------------------------ analyse

PetAnalysis analysePet(SourceImage src, PetGuide guide, int seed) {
  final w = src.width, h = src.height, n = w * h;
  final longSide = math.max(w, h).toDouble();
  final rng = math.Random(seed);
  final r = Float32List(n), g = Float32List(n), b = Float32List(n);
  for (var i = 0; i < n; i++) {
    final o = i * 4;
    final al = src.rgba[o + 3] / 255.0;
    r[i] = src.rgba[o] / 255.0 * al + (1 - al);
    g[i] = src.rgba[o + 1] / 255.0 * al + (1 - al);
    b[i] = src.rgba[o + 2] / 255.0 * al + (1 - al);
  }
  final lasso = <double>[
    for (var i = 0; i + 1 < guide.lasso.length; i += 2) ...[
      guide.lasso[i] * w,
      guide.lasso[i + 1] * h,
    ]
  ];
  final nx = guide.noseX * w, ny = guide.noseY * h;
  final eyes = <double>[
    for (var i = 0; i + 1 < guide.eyes.length; i += 2) ...[
      guide.eyes[i] * w,
      guide.eyes[i + 1] * h,
    ]
  ];

  final mask = _segment(r, g, b, w, h, lasso, nx, ny, rng);
  var outline = traceOutline(mask, w, h, _idx(nx, ny, w, h));
  if (outline.length < 16) {
    // segmentation found nothing usable: fall back to the user's loop
    outline = Float32List.fromList(_resampleClosed(lasso, 1.0));
  }

  final lum = Float32List(n);
  for (var i = 0; i < n; i++) {
    lum[i] = 0.299 * r[i] + 0.587 * g[i] + 0.114 * b[i];
  }
  var (cx, cy, rx, ry) = _noseShape(lum, w, h, nx, ny, longSide);
  if (eyes.length == 4) {
    final cap = 0.4 *
        math.sqrt(math.pow(eyes[0] - eyes[2], 2) + math.pow(eyes[1] - eyes[3], 2));
    final f = math.min(1.0, cap / math.max(rx, ry));
    rx *= f;
    ry *= f;
  }

  var open = true;
  if (eyes.isNotEmpty) {
    var score = 0.0;
    for (var i = 0; i < eyes.length; i += 2) {
      score += _eyeScore(lum, w, h, eyes[i], eyes[i + 1], longSide);
    }
    open = score / (eyes.length / 2) > 0.13;
  }

  final tongue = _tongue(r, g, b, mask, w, h, cx, cy, math.max(rx, ry), longSide);

  return PetAnalysis(
    width: w,
    height: h,
    outline: outline,
    noseX: cx,
    noseY: cy,
    noseRx: rx,
    noseRy: ry,
    eyes: eyes,
    eyeOpen: open,
    tongue: tongue,
  );
}

/// Subject inside the user's loop: colour models for pet (deep inside the
/// loop) vs. background (outside), refined three times.
Uint8List _segment(Float32List r0, Float32List g0, Float32List b0, int w,
    int h, List<double> lasso, double nx, double ny, math.Random rng) {
  final n = w * h;
  final longSide = math.max(w, h).toDouble();
  final inside = fillPolygon(lasso, w, h);
  var any = false;
  for (var i = 0; i < n && !any; i++) {
    any = inside[i] != 0;
  }
  if (!any) {
    // no usable loop: everything is a candidate
    inside.fillRange(0, n, 1);
  }
  final (r, g, b) =
      kuwahara(r0, g0, b0, w, h, math.max(1, (longSide * 0.004).round()));
  final cl = Float32List(n), ca = Float32List(n), cb = Float32List(n);
  for (var i = 0; i < n; i++) {
    cl[i] = 0.299 * r[i] + 0.587 * g[i] + 0.114 * b[i];
    ca[i] = (r[i] - g[i]) * 1.6;
    cb[i] = (0.5 * (r[i] + g[i]) - b[i]) * 1.6;
  }
  final din = chamferDistance(inside, w, h);
  final outsideM = Uint8List(n);
  for (var i = 0; i < n; i++) {
    outsideM[i] = inside[i] != 0 ? 0 : 1;
  }
  final dout = chamferDistance(outsideM, w, h);
  var dinMax = 1e-6;
  for (var i = 0; i < n; i++) {
    if (din[i] > dinMax) dinMax = din[i];
  }
  var fg = Uint8List(n), bg = Uint8List(n);
  for (var i = 0; i < n; i++) {
    fg[i] = din[i] > 0.3 * dinMax ? 1 : 0;
    bg[i] = dout[i] > 0.01 * longSide ? 1 : 0;
  }
  final er = math.max(2.0, longSide * 0.004);
  final ni = _idx(nx, ny, w, h);

  Float32List blurMask(Uint8List m, double sig) {
    final f = Float32List(n);
    for (var i = 0; i < n; i++) {
      f[i] = m[i].toDouble();
    }
    return gaussianBlur(f, w, h, sig);
  }

  final insideSoft = blurMask(inside, er);
  var m = Uint8List.fromList(inside);
  for (var it = 0; it < 3; it++) {
    final fs = <List<double>>[], bs = <List<double>>[];
    for (var y = 0; y < h; y += 2) {
      for (var x = 0; x < w; x += 2) {
        final i = y * w + x;
        if (fg[i] != 0) fs.add([cl[i], ca[i], cb[i]]);
        if (bg[i] != 0) bs.add([cl[i], ca[i], cb[i]]);
      }
    }
    if (fs.length < 8 || bs.length < 12) break;
    final mf = fitColorModel(fs, 5, rng), mb = fitColorModel(bs, 6, rng);
    final e = Float32List(n);
    for (var i = 0; i < n; i++) {
      if (inside[i] == 0) {
        e[i] = 50;
        continue;
      }
      final prior = clamp01(din[i] / (0.15 * dinMax));
      e[i] = mf(cl[i], ca[i], cb[i]) - mb(cl[i], ca[i], cb[i]) - 1.5 * prior + 0.4;
    }
    final es = gaussianBlur(e, w, h, 1.5);
    final mm = Uint8List(n);
    for (var i = 0; i < n; i++) {
      mm[i] = es[i] < 0 ? 1 : 0;
    }
    // erode: cut thin bridges to the background
    final eroded = blurMask(mm, er);
    for (var i = 0; i < n; i++) {
      mm[i] = eroded[i] > 0.6 ? 1 : 0;
    }
    final (lab, sizes) = components(mm, w, h);
    if (sizes.length < 2) break;
    var keepId = lab[ni];
    if (keepId == 0) {
      // nearest component to the nose
      var best = double.infinity;
      for (var i = 0; i < n; i++) {
        if (lab[i] == 0) continue;
        final y = i ~/ w, x = i - y * w;
        final d = (x - nx) * (x - nx) + (y - ny) * (y - ny);
        if (d < best) {
          best = d;
          keepId = lab[i];
        }
      }
    }
    final keep = List<bool>.filled(sizes.length, false);
    keep[keepId] = true;
    for (var id = 1; id < sizes.length; id++) {
      if (sizes[id] > 0.15 * sizes[keepId]) keep[id] = true;
    }
    for (var i = 0; i < n; i++) {
      mm[i] = keep[lab[i]] ? 1 : 0;
    }
    // dilate back, bridge gaps, smooth, stay inside the loop
    var f = blurMask(mm, er * 2.5);
    for (var i = 0; i < n; i++) {
      mm[i] = f[i] > 0.3 ? 1 : 0;
    }
    f = blurMask(mm, er * 1.5);
    for (var i = 0; i < n; i++) {
      mm[i] = (f[i] > 0.5 && insideSoft[i] > 0.5) ? 1 : 0;
    }
    m = mm;
    final core = blurMask(m, er * 2), halo = blurMask(m, er * 3);
    fg = Uint8List(n);
    bg = Uint8List(n);
    for (var i = 0; i < n; i++) {
      fg[i] = (m[i] != 0 && core[i] > 0.95) ? 1 : 0;
      bg[i] = (halo[i] <= 0.02 || inside[i] == 0) ? 1 : 0;
    }
  }
  // fill holes (eyes, nose and dark patches belong to the pet)
  final holes = Uint8List(n);
  for (var i = 0; i < n; i++) {
    holes[i] = m[i] == 0 ? 1 : 0;
  }
  final (hl, hs) = components(holes, w, h);
  final border = List<bool>.filled(hs.length, false);
  for (var x = 0; x < w; x++) {
    border[hl[x]] = true;
    border[hl[(h - 1) * w + x]] = true;
  }
  for (var y = 0; y < h; y++) {
    border[hl[y * w]] = true;
    border[hl[y * w + w - 1]] = true;
  }
  for (var i = 0; i < n; i++) {
    if (hl[i] != 0 && !border[hl[i]]) m[i] = 1;
  }
  return m;
}

/// Scanline polygon fill (even-odd).
Uint8List fillPolygon(List<double> poly, int w, int h) {
  final m = Uint8List(w * h);
  final k = poly.length ~/ 2;
  if (k < 3) return m;
  final xs = <double>[];
  for (var y = 0; y < h; y++) {
    final yc = y + 0.5;
    xs.clear();
    for (var i = 0; i < k; i++) {
      final j = (i + 1) % k;
      final x0 = poly[2 * i], y0 = poly[2 * i + 1];
      final x1 = poly[2 * j], y1 = poly[2 * j + 1];
      if ((y0 <= yc && y1 > yc) || (y1 <= yc && y0 > yc)) {
        xs.add(x0 + (yc - y0) / (y1 - y0) * (x1 - x0));
      }
    }
    xs.sort();
    for (var i = 0; i + 1 < xs.length; i += 2) {
      final a = math.max(0, (xs[i] - 0.5).ceil());
      final bb = math.min(w - 1, (xs[i + 1] - 0.5).floor());
      for (var x = a; x <= bb; x++) {
        m[y * w + x] = 1;
      }
    }
  }
  return m;
}

const _moore = [
  [1, 0], [1, 1], [0, 1], [-1, 1], [-1, 0], [-1, -1], [0, -1], [1, -1], //
];

/// Outer boundary (Moore-neighbour tracing) of the component that contains
/// pixel [seed] (or of the largest component). Returns x, y interleaved.
Float32List traceOutline(Uint8List mask, int w, int h, int seed) {
  final (lab, sizes) = components(mask, w, h);
  if (sizes.length < 2) return Float32List(0);
  var id = lab[seed];
  if (id == 0) {
    var best = 0;
    for (var k = 1; k < sizes.length; k++) {
      if (sizes[k] > best) {
        best = sizes[k];
        id = k;
      }
    }
  }
  bool inside(int x, int y) =>
      x >= 0 && y >= 0 && x < w && y < h && lab[y * w + x] == id;
  // start: first pixel in raster order (its west neighbour is outside)
  var start = -1;
  for (var i = 0; i < w * h; i++) {
    if (lab[i] == id) {
      start = i;
      break;
    }
  }
  final sy = start ~/ w, sx = start - sy * w;
  final out = <double>[sx + 0.5, sy + 0.5];
  var cx = sx, cy = sy;
  var dir = 4; // west of the start pixel is outside
  var first = -1;
  final maxSteps = 4 * w * h;
  for (var step = 0; step < maxSteps; step++) {
    // search clockwise, starting next to the pixel we came from
    var found = -1;
    for (var k = 0; k < 8; k++) {
      final d = (dir + k) % 8;
      if (inside(cx + _moore[d][0], cy + _moore[d][1])) {
        found = d;
        break;
      }
    }
    if (found < 0) break; // single pixel
    // back at the start, about to repeat the first move: done
    if (cx == sx && cy == sy && found == first) break;
    if (first < 0) first = found;
    cx += _moore[found][0];
    cy += _moore[found][1];
    dir = (found + 5) % 8;
    if (!(cx == sx && cy == sy)) {
      out
        ..add(cx + 0.5)
        ..add(cy + 0.5);
    }
  }
  return Float32List.fromList(out);
}

/// Ray casting from the tap: on each ray the nose rim is the first clear
/// dark -> light step.
(double, double, double, double) _noseShape(
    Float32List lum0, int w, int h, double x0, double y0, double longSide) {
  final lum = gaussianBlur(lum0, w, h, math.max(1.0, 0.003 * longSide));
  final c = lum[_idx(x0, y0, w, h)];
  final maxR = 0.3 * longSide, step = math.max(1.0, 0.003 * longSide);
  const rays = 32;
  final radii = List<double>.filled(rays, double.nan);
  for (var k = 0; k < rays; k++) {
    final a = k / rays * 2 * math.pi;
    final ca = math.cos(a), sa = math.sin(a);
    final v = <double>[], rr = <double>[];
    for (var t = step * 2; t < maxR; t += step) {
      final x = x0 + ca * t, y = y0 + sa * t;
      if (x < 0 || y < 0 || x >= w - 1 || y >= h - 1) break;
      v.add(lum[y.toInt() * w + x.toInt()]);
      rr.add(t);
    }
    if (v.length < 4) continue;
    final sc = List<double>.filled(v.length - 1, 0);
    var runMax = v[0];
    for (var i = 1; i < v.length; i++) {
      runMax = math.max(runMax, v[i]);
      sc[i - 1] = runMax > c + 0.05 ? v[i] - v[i - 1] : 0;
    }
    final sm = List<double>.filled(sc.length, 0);
    for (var i = 0; i < sc.length; i++) {
      final a0 = i > 0 ? sc[i - 1] : 0.0;
      final a2 = i < sc.length - 1 ? sc[i + 1] : 0.0;
      sm[i] = 0.25 * a0 + 0.5 * sc[i] + 0.25 * a2;
    }
    var mx = 0.0, mi = 0;
    for (var i = 0; i < sm.length; i++) {
      if (sm[i] > mx) {
        mx = sm[i];
        mi = i;
      }
    }
    if (mx < 0.004) continue;
    var pick = mi;
    for (var i = 1; i < sm.length - 1; i++) {
      if (sm[i] >= sm[i - 1] && sm[i] >= sm[i + 1] && sm[i] >= 0.4 * mx) {
        pick = i;
        break;
      }
    }
    radii[k] = rr[pick + 1];
  }
  final valid = radii.where((v) => !v.isNaN).toList()..sort();
  if (valid.isEmpty) {
    return (x0, y0, 0.025 * longSide, 0.02 * longSide);
  }
  final med = valid[valid.length ~/ 2];
  final px = <double>[], py = <double>[];
  for (var k = 0; k < rays; k++) {
    var rad = radii[k];
    if (rad.isNaN || rad > 1.8 * med || rad < 0.45 * med) rad = med;
    final a = k / rays * 2 * math.pi;
    px.add(x0 + math.cos(a) * rad);
    py.add(y0 + math.sin(a) * rad);
  }
  double mean(List<double> v) => v.reduce((a, b) => a + b) / v.length;
  double pct(List<double> v, double p) {
    final s = [...v]..sort();
    return s[((s.length - 1) * p).round()];
  }

  final cx = 0.5 * (px.reduce(math.max) + px.reduce(math.min)) / 2 + 0.5 * mean(px);
  final cy = 0.5 * (py.reduce(math.max) + py.reduce(math.min)) / 2 + 0.5 * mean(py);
  final rx = (pct(px, 0.9) - pct(px, 0.1)) / 2;
  final ry = (pct(py, 0.9) - pct(py, 0.1)) / 2;
  return (
    cx,
    cy,
    rx.clamp(0.01 * longSide, 0.3 * longSide).toDouble(),
    ry.clamp(0.008 * longSide, 0.3 * longSide).toDouble(),
  );
}

/// How much an eye looks "open": a dark pupil or a bright catch-light.
double _eyeScore(
    Float32List lum, int w, int h, double ex, double ey, double longSide) {
  final r = math.max(2, (0.008 * longSide).round());
  final rr = math.max(3 * r, (0.035 * longSide).round());
  var coreMin = 1.0, coreMax = 0.0;
  final ring = <double>[];
  final x0 = ex.round(), y0 = ey.round();
  for (var dy = -rr; dy <= rr; dy++) {
    for (var dx = -rr; dx <= rr; dx++) {
      final x = x0 + dx, y = y0 + dy;
      if (x < 0 || y < 0 || x >= w || y >= h) continue;
      final v = lum[y * w + x];
      ring.add(v);
      if (dx.abs() <= r && dy.abs() <= r) {
        coreMin = math.min(coreMin, v);
        coreMax = math.max(coreMax, v);
      }
    }
  }
  if (ring.isEmpty) return 0;
  ring.sort();
  final med = ring[ring.length ~/ 2];
  return math.max(med - coreMin, (coreMax - med) * 0.52);
}

/// Pink area just below the nose = tongue. Returns its box or null.
List<double>? _tongue(Float32List r, Float32List g, Float32List b,
    Uint8List mask, int w, int h, double nx, double ny, double nr, double longSide) {
  final n = w * h;
  final reach = 3.5 * nr + 0.05 * longSide;
  final near = Float32List(n);
  for (var i = 0; i < n; i++) {
    near[i] = mask[i].toDouble();
  }
  final ms = gaussianBlur(near, w, h, 0.01 * longSide);
  final pink = Float32List(n);
  for (var i = 0; i < n; i++) {
    final y = i ~/ w, x = i - y * w;
    if (y <= ny || ms[i] < 0.2) continue;
    if ((x - nx) * (x - nx) + (y - ny) * (y - ny) > reach * reach) continue;
    final mx = math.max(r[i], math.max(g[i], b[i]));
    final mn = math.min(r[i], math.min(g[i], b[i]));
    final sat = (mx - mn) / (mx + 1e-6);
    if (r[i] > 0.45 && r[i] > g[i] + 0.12 && b[i] > g[i] - 0.02 && sat > 0.2 &&
        r[i] - b[i] < 0.5) {
      pink[i] = 1;
    }
  }
  final pb = gaussianBlur(pink, w, h, 1.5);
  final pm = Uint8List(n);
  for (var i = 0; i < n; i++) {
    pm[i] = pb[i] > 0.5 ? 1 : 0;
  }
  final (lab, sizes) = components(pm, w, h);
  if (sizes.length < 2) return null;
  var id = 1;
  for (var k = 2; k < sizes.length; k++) {
    if (sizes[k] > sizes[id]) id = k;
  }
  final minArea = 0.012 * longSide * 0.012 * longSide;
  if (sizes[id] < minArea) return null;
  final xs = <double>[], ys = <double>[];
  for (var i = 0; i < n; i++) {
    if (lab[i] != id) continue;
    final y = i ~/ w;
    xs.add((i - y * w).toDouble());
    ys.add(y.toDouble());
  }
  xs.sort();
  ys.sort();
  double at(List<double> v, double p) => v[((v.length - 1) * p).round()];
  return [at(xs, 0.04), at(ys, 0.03), at(xs, 0.96), at(ys, 0.97)];
}

// ------------------------------------------------------------------- render

/// Turns the measurements into pen lines. Cheap: runs on every slider move.
Painting renderPet(PetAnalysis a, PetSettings s) {
  final w = a.width, h = a.height;
  final longSide = math.max(w, h).toDouble();
  final rng = math.Random(s.seed * 31 + 5);
  final ex = s.exaggerate;
  final cx = a.noseX, cy = a.noseY, rx = a.noseRx, ry = a.noseRy;
  final nr = math.max(rx, ry);
  final strokes = <BrushStroke>[];

  // crop origin, set once the outline is known
  var ox = 0.0, oy = 0.0;

  // Lines are cut into short pieces (sharing their end points) so the view
  // can animate the pen moving along them.
  void line(List<double> pts, double width, int layer) {
    final m = pts.length ~/ 2;
    if (m < 2) return;
    const piece = 24;
    for (var i0 = 0; i0 < m - 1; i0 += piece) {
      final i1 = math.min(m - 1, i0 + piece);
      final seg = Float32List(2 * (i1 - i0 + 1));
      for (var j = 0; j < seg.length; j += 2) {
        seg[j] = pts[2 * i0 + j] - ox;
        seg[j + 1] = pts[2 * i0 + j + 1] - oy;
      }
      strokes.add(BrushStroke(
        kind: StrokeKind.line,
        points: seg,
        width: width,
        color: s.ink,
        opacity: 1,
        layer: layer,
      ));
    }
  }

  // head bulge: everything near the face grows a bit (classic caricature)
  var hcx = cx, hcy = cy;
  var spread = 0.0;
  for (var i = 0; i < a.eyes.length; i += 2) {
    spread = math.max(spread,
        math.sqrt(math.pow(a.eyes[i] - cx, 2) + math.pow(a.eyes[i + 1] - cy, 2)));
  }
  if (a.eyes.length == 4) {
    hcx = (cx + a.eyes[0] + a.eyes[2]) / 3;
    hcy = (cy + a.eyes[1] + a.eyes[3]) / 3;
  }
  final head = math.max(0.12 * longSide, math.max(2.2 * spread, 3 * nr));
  final bulge = 0.35 * ex;
  (double, double) warp(double x, double y) {
    final dx = x - hcx, dy = y - hcy;
    final f = 1 + bulge * math.exp(-(dx * dx + dy * dy) / (2 * head * head));
    return (hcx + dx * f, hcy + dy * f);
  }

  // 1. outline
  final base0 = _resampleClosed(a.outline, 1.0);
  final base = _smoothClosed(base0, longSide * 0.005);
  final coarse = _smoothClosed(base0, longSide * 0.035);
  final exag = List<double>.filled(base.length, 0);
  for (var i = 0; i < base.length; i++) {
    exag[i] = base[i] + (base[i] - coarse[i]) * 0.5 * ex;
  }
  final p = _resampleClosed(exag, longSide * 0.005);
  final m = p.length ~/ 2;
  final margin = longSide * 0.01;
  final onBorder = List<bool>.generate(m, (i) {
    final x = p[2 * i], y = p[2 * i + 1];
    return x < margin || y < margin || x > w - margin || y > h - margin;
  });
  final wp = List<double>.filled(p.length, 0);
  for (var i = 0; i < m; i++) {
    final (x, y) = warp(p[2 * i], p[2 * i + 1]);
    wp[2 * i] = x;
    wp[2 * i + 1] = y;
  }
  final k = (1.0 + 0.7 * ex * math.max(0.0, 1 - nr / (0.14 * longSide))) * s.noseSize;
  final (ncx, ncy) = warp(cx, cy);

  // Crop the paper to the pet: some air around it, except where the pet
  // runs off the photo – there the line runs off the paper too.
  var x0 = ncx - rx * k, x1 = ncx + rx * k;
  var y0 = ncy - ry * k, y1 = ncy + ry * k;
  var offL = false, offR = false, offT = false, offB = false;
  for (var i = 0; i < m; i++) {
    final x = wp[2 * i], y = wp[2 * i + 1];
    x0 = math.min(x0, x);
    x1 = math.max(x1, x);
    y0 = math.min(y0, y);
    y1 = math.max(y1, y);
    if (onBorder[i]) {
      final px = p[2 * i], py = p[2 * i + 1];
      if (px < margin) offL = true;
      if (px > w - margin) offR = true;
      if (py < margin) offT = true;
      if (py > h - margin) offB = true;
    }
  }
  if (m < 8) {
    x0 = 0;
    y0 = 0;
    x1 = w.toDouble();
    y1 = h.toDouble();
  }
  final air = 0.14 * math.max(x1 - x0, y1 - y0);
  final cut = 0.01 * math.max(x1 - x0, y1 - y0);
  x0 = offL ? x0 + cut : x0 - air;
  x1 = offR ? x1 - cut : x1 + air;
  y0 = offT ? y0 + cut : y0 - air;
  y1 = offB ? y1 - cut : y1 + air;
  ox = x0;
  oy = y0;
  final pw = math.max(8, (x1 - x0).round()), ph = math.max(8, (y1 - y0).round());
  final paperSide = math.max(pw, ph).toDouble();
  final pen = paperSide * 0.0055 * s.lineWidth;

  // 1. outline
  if (m >= 8) {
    final wob = _wobble(m, paperSide * 0.002, rng, 7);
    final q = List<double>.filled(p.length, 0);
    for (var i = 0; i < m; i++) {
      final a0 = (i - 1 + m) % m, a1 = (i + 1) % m;
      var tx = wp[2 * a1] - wp[2 * a0], ty = wp[2 * a1 + 1] - wp[2 * a0 + 1];
      final tl = math.sqrt(tx * tx + ty * ty) + 1e-9;
      tx /= tl;
      ty /= tl;
      q[2 * i] = wp[2 * i] - ty * wob[i];
      q[2 * i + 1] = wp[2 * i + 1] + tx * wob[i];
    }
    final allBorder = onBorder.every((v) => v);
    if (allBorder || !onBorder.contains(true)) {
      line([...q, q[0], q[1], q[2], q[3]], pen, 0);
    } else {
      // leave the line open where the pet runs off the picture
      final st = onBorder.indexOf(true);
      var seg = <double>[];
      for (var j = 0; j <= m; j++) {
        final i = (st + j) % m;
        if (onBorder[i]) {
          if (seg.length > 6) line(seg, pen, 0);
          seg = <double>[];
        } else {
          seg
            ..add(q[2 * i])
            ..add(q[2 * i + 1]);
        }
      }
      if (seg.length > 6) line(seg, pen, 0);
    }
  }

  // 2. nose: big ballpoint scribble
  line(_scribble(ncx, ncy, rx * k, ry * k, rng, pen), pen * 0.5, 1);
  final noseBottom = ncy + ry * k;

  // 3. eyes
  final open = switch (s.eyeStyle) {
    EyeStyle.open => true,
    EyeStyle.closed => false,
    EyeStyle.auto => a.eyeOpen,
  };
  var eyeAng = 0.0;
  if (a.eyes.length == 4) {
    eyeAng = math.atan2(a.eyes[3] - a.eyes[1], a.eyes[2] - a.eyes[0]);
    if (eyeAng.abs() > math.pi / 2) eyeAng += math.pi;
  }
  for (var i = 0; i < a.eyes.length; i += 2) {
    final (ex0, ey0) = warp(a.eyes[i], a.eyes[i + 1]);
    if (open) {
      final pts = <double>[];
      final er = pen * 1.4;
      for (var t = 0.0; t <= 6 * math.pi; t += 0.45) {
        final rr = er * (0.25 + 0.75 * t / (6 * math.pi));
        pts
          ..add(ex0 + rr * math.cos(t))
          ..add(ey0 + rr * math.sin(t));
      }
      line(pts, pen * 0.9, 1);
    } else {
      final dl = math.max(pen * 5, nr * 0.9);
      final dx = math.cos(eyeAng) * dl / 2, dy = math.sin(eyeAng) * dl / 2;
      line([
        ex0 - dx, ey0 - dy, //
        ex0 + dx * 0.1, ey0 + dy * 0.1 + pen * 0.15,
        ex0 + dx, ey0 + dy,
      ], pen, 1);
    }
  }

  // 4. tongue or a little smile
  if (s.mouth) {
    final t = a.tongue;
    if (t != null) {
      final tcx = (t[0] + t[2]) / 2;
      final top = math.max(cy + ry * 0.9, t[1]);
      final (tx, ty0) = warp(tcx, top);
      final ty = math.max(ty0, noseBottom - pen);
      final grow = 1 + bulge * 0.5;
      final tw = (t[2] - t[0]) / 2 * (1 + 0.3 * ex) * grow;
      final tl = math.max(pen * 4, (t[3] - top) * (1 + 0.4 * ex) * grow);
      final pts = <double>[tx - tw, ty - pen];
      for (var i = 0; i <= 24; i++) {
        final u = i / 24 * math.pi;
        pts
          ..add(tx - tw * math.cos(u))
          ..add(ty + tl * math.pow(math.sin(u), 0.8).toDouble());
      }
      pts
        ..add(tx + tw)
        ..add(ty - pen);
      line(pts, pen, 1);
      line([tx, ty + tl * 0.1, tx + pen * 0.2, ty + tl * 0.55], pen * 0.8, 1);
    } else {
      final sy = cy + ry + math.max(0.4 * ry, 0.02 * longSide);
      final sw = math.max(rx * 0.8, 0.03 * longSide);
      final pts = <double>[];
      for (var i = 0; i <= 20; i++) {
        final tt = -1 + 2 * i / 20;
        final (x, y) = warp(cx + tt * sw, sy + (1 - tt * tt) * 0.3 * sw);
        pts
          ..add(x)
          ..add(y);
      }
      line(pts, pen, 1);
    }
  }

  return Painting(
    width: pw,
    height: ph,
    paperColor: s.paper,
    strokes: strokes,
    focusX: (ncx - ox) / pw,
    focusY: (ncy - oy) / ph,
  );
}

/// Ballpoint scribble that fills an ellipse: many small drifting loops,
/// finished with a loose rim.
List<double> _scribble(
    double cx, double cy, double rx, double ry, math.Random rng, double pen) {
  final pts = <double>[];
  final n = math.min(4000, math.max(300, (900 * math.max(rx, ry) / (pen * 12)).round()));
  final ph = rng.nextDouble() * 6.28;
  for (var i = 0; i < n; i++) {
    final t = i * 0.55;
    final u = math.sin(i * 0.0735 + ph) * 0.72 + 0.12 * math.sin(i * 0.31);
    final v = math.sin(i * 0.0355 + ph * 0.7) * 0.72 + 0.12 * math.cos(i * 0.23);
    final lr = 0.3 + 0.08 * math.sin(i * 0.037);
    var x = u + lr * math.cos(t), y = v + lr * math.sin(t);
    final rr = math.sqrt(x * x + y * y);
    if (rr > 1) {
      final f = (0.97 + 0.03 * rng.nextDouble()) / rr;
      x *= f;
      y *= f;
    }
    pts
      ..add(cx + x * rx)
      ..add(cy + y * ry);
  }
  for (var i = 0; i < 80; i++) {
    final t = i / 72 * 2 * math.pi;
    pts
      ..add(cx + math.cos(t) * rx)
      ..add(cy + math.sin(t) * ry);
  }
  return pts;
}

// ------------------------------------------------------------------ helpers

int _idx(double x, double y, int w, int h) {
  var xi = x.toInt(), yi = y.toInt();
  if (xi < 0) xi = 0;
  if (xi >= w) xi = w - 1;
  if (yi < 0) yi = 0;
  if (yi >= h) yi = h - 1;
  return yi * w + xi;
}

/// Evenly spaced points along a closed polyline.
List<double> _resampleClosed(List<double> p, double step) {
  final m = p.length ~/ 2;
  if (m < 3) return List<double>.of(p);
  final cum = List<double>.filled(m + 1, 0);
  for (var i = 0; i < m; i++) {
    final j = (i + 1) % m;
    final dx = p[2 * j] - p[2 * i], dy = p[2 * j + 1] - p[2 * i + 1];
    cum[i + 1] = cum[i] + math.sqrt(dx * dx + dy * dy);
  }
  final total = cum[m];
  final cnt = math.max(8, (total / step).floor());
  final out = <double>[];
  var seg = 0;
  for (var k = 0; k < cnt; k++) {
    final t = total * k / cnt;
    while (seg < m - 1 && cum[seg + 1] < t) {
      seg++;
    }
    final i = seg, j = (seg + 1) % m;
    final len = cum[seg + 1] - cum[seg];
    final f = len > 0 ? (t - cum[seg]) / len : 0.0;
    out
      ..add(p[2 * i] + (p[2 * j] - p[2 * i]) * f)
      ..add(p[2 * i + 1] + (p[2 * j + 1] - p[2 * i + 1]) * f);
  }
  return out;
}

/// Circular Gaussian smoothing of a closed polyline (points ~1 px apart).
List<double> _smoothClosed(List<double> p, double sigma) {
  final m = p.length ~/ 2;
  final rad = (sigma * 3).ceil();
  if (m < 3 || rad < 1) return List<double>.of(p);
  final k = List<double>.generate(
      2 * rad + 1, (i) => math.exp(-((i - rad) * (i - rad)) / (2 * sigma * sigma)));
  final ks = k.reduce((a, b) => a + b);
  final out = List<double>.filled(p.length, 0);
  for (var i = 0; i < m; i++) {
    var sx = 0.0, sy = 0.0;
    for (var j = -rad; j <= rad; j++) {
      final q = ((i + j) % m + m) % m;
      final kk = k[j + rad];
      sx += kk * p[2 * q];
      sy += kk * p[2 * q + 1];
    }
    out[2 * i] = sx / ks;
    out[2 * i + 1] = sy / ks;
  }
  return out;
}

/// Smooth random offsets: Gaussian knots every [period] samples, linearly
/// interpolated.
List<double> _wobble(int n, double amp, math.Random rng, int period) {
  final k = math.max(2, n ~/ period);
  final knots = List<double>.generate(k + 3, (_) => _gauss(rng) * amp);
  return List<double>.generate(n, (i) {
    final t = n > 1 ? i * k / (n - 1) : 0.0;
    final j = math.min(k + 1, math.max(0, t.floor()));
    final f = t - j;
    return knots[j] * (1 - f) + knots[j + 1] * f;
  });
}

double _gauss(math.Random r) {
  final u = 1 - r.nextDouble(), v = r.nextDouble();
  return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v);
}
