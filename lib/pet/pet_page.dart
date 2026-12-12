import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../painter/image_loader.dart';
import '../painter/models.dart';
import '../painter/painting_view.dart';
import '../painter/stroke_render.dart';
import '../painter/svg_export.dart';
import '../save/save.dart';
import 'pet_engine.dart';

PetAnalysis _analyseJob((SourceImage, PetGuide, int) job) =>
    analysePet(job.$1, job.$2, job.$3);
String _svgJob(Painting p) => paintingToSvg(p);

enum _Step { pick, lasso, nose, eyes, done }

/// Pet caricature: upload a photo, point out the pet, get a ballpoint
/// cartoon of it.
class PetPage extends StatefulWidget {
  const PetPage({super.key});

  @override
  State<PetPage> createState() => _PetPageState();
}

class _PetPageState extends State<PetPage> {
  PetSettings _s = const PetSettings();
  SourceImage? _src;
  ui.Image? _photo;
  _Step _step = _Step.pick;
  final List<Offset> _lasso = [];
  Offset? _nose;
  final List<Offset> _eyes = [];
  PetAnalysis? _analysis;
  Painting? _drawing;
  bool _animateNext = true;
  bool _busy = false;
  bool _exporting = false;
  bool _showPhoto = false;
  int _generation = 0;

  static const _inks = <int, String>{
    0x1F2A8C: 'Balpen blauw',
    0x1B1B1F: 'Zwart',
    0xB3261E: 'Rood',
    0x2E6B3F: 'Groen',
  };
  static const _papers = <int, String>{
    0xF2ECDF: 'Crème',
    0xFFFFFF: 'Wit',
    0xF6D9D0: 'Roze',
    0xD8E6EF: 'Lichtblauw',
  };

  @override
  void dispose() {
    _photo?.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- actions

  Future<void> _pickImage() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.image,
      withData: true,
    );
    final bytes = result?.files.single.bytes;
    if (bytes == null) return;
    try {
      final (src, photo) = await loadSourceImage(bytes, maxSide: _s.workSize);
      if (!mounted) return;
      _photo?.dispose();
      setState(() {
        _src = src;
        _photo = photo;
        _analysis = null;
        _drawing = null;
        _showPhoto = false;
        _restartGuide();
      });
    } catch (e) {
      _toast('Kon de foto niet openen: $e');
    }
  }

  void _restartGuide() {
    _lasso.clear();
    _eyes.clear();
    _nose = null;
    _step = _Step.lasso;
  }

  Future<void> _analyse() async {
    final src = _src;
    final nose = _nose;
    if (src == null || nose == null || _lasso.length < 3) return;
    final guide = PetGuide(
      lasso: [for (final p in _lasso) ...[p.dx, p.dy]],
      noseX: nose.dx,
      noseY: nose.dy,
      eyes: [for (final e in _eyes) ...[e.dx, e.dy]],
    );
    final gen = ++_generation;
    setState(() {
      _busy = true;
      _step = _Step.done;
    });
    if (kIsWeb) await Future<void>.delayed(const Duration(milliseconds: 60));
    if (!mounted || gen != _generation) return;
    try {
      final a = await compute(_analyseJob, (src, guide, _s.seed));
      if (!mounted || gen != _generation) return;
      setState(() {
        _analysis = a;
        _animateNext = true;
        _drawing = renderPet(a, _s);
        _busy = false;
        _showPhoto = false;
      });
    } catch (e) {
      if (!mounted || gen != _generation) return;
      setState(() => _busy = false);
      _toast('Tekenen mislukt: $e');
    }
  }

  /// Drawing settings only need a new set of lines, no new analysis.
  void _update(PetSettings s, {bool animate = false}) {
    final a = _analysis;
    setState(() {
      _s = s;
      if (a != null) {
        _animateNext = animate;
        _drawing = renderPet(a, s);
      }
    });
  }

  void _onPanStart(DragStartDetails d, Size size) {
    if (_step != _Step.lasso) return;
    setState(() {
      _lasso
        ..clear()
        ..add(_rel(d.localPosition, size));
    });
  }

  void _onPanUpdate(DragUpdateDetails d, Size size) {
    if (_step != _Step.lasso) return;
    final p = _rel(d.localPosition, size);
    if (_lasso.isNotEmpty && (_lasso.last - p).distance < 0.006) return;
    setState(() => _lasso.add(p));
  }

  void _onPanEnd() {
    if (_step != _Step.lasso) return;
    setState(() {
      if (_lasso.length >= 8) {
        _step = _Step.nose;
      } else {
        _lasso.clear();
        _toast('Trek met je vinger een lus om je huisdier heen');
      }
    });
  }

  void _onTap(TapUpDetails d, Size size) {
    final p = _rel(d.localPosition, size);
    if (_step == _Step.nose) {
      setState(() {
        _nose = p;
        _step = _Step.eyes;
      });
    } else if (_step == _Step.eyes) {
      setState(() => _eyes.add(p));
      if (_eyes.length >= 2) _analyse();
    }
  }

  Offset _rel(Offset p, Size size) => Offset(
        (p.dx / size.width).clamp(0.0, 1.0),
        (p.dy / size.height).clamp(0.0, 1.0),
      );

  Future<void> _exportSvg() async {
    final p = _drawing;
    if (p == null) return;
    setState(() => _exporting = true);
    try {
      final svg = await compute(_svgJob, p);
      await _save(Uint8List.fromList(utf8.encode(svg)), 'svg', 'image/svg+xml');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _exportPng() async {
    final p = _drawing;
    if (p == null) return;
    setState(() => _exporting = true);
    try {
      final png = await renderPng(p, longSide: kIsWeb ? 3000 : 4000);
      await _save(png, 'png', 'image/png');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _save(Uint8List bytes, String ext, String mime) async {
    final name = 'huisdier_${DateTime.now().millisecondsSinceEpoch}.$ext';
    try {
      final saved = await saveBytes(bytes, name, mime);
      if (saved != null) _toast('Opgeslagen als $saved');
    } catch (e) {
      _toast('Opslaan mislukt: $e');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  // --------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text('Huisdier-tekening',
            style: TextStyle(fontWeight: FontWeight.w600, letterSpacing: 0.3)),
        actions: [
          if (_drawing != null && _step == _Step.done) ...[
            IconButton(
              tooltip: 'Exporteer SVG (vector)',
              onPressed: _exporting ? null : _exportSvg,
              icon: const Icon(Icons.timeline),
            ),
            IconButton(
              tooltip: 'Exporteer PNG',
              onPressed: _exporting ? null : _exportPng,
              icon: const Icon(Icons.image_outlined),
            ),
          ],
          const SizedBox(width: 8),
        ],
      ),
      body: LayoutBuilder(builder: (context, c) {
        final wide = c.maxWidth >= 900;
        if (wide) {
          return Row(children: [
            Expanded(child: _buildCanvasArea()),
            SizedBox(width: 340, child: _buildPanel()),
          ]);
        }
        // Phone: while pointing things out the photo gets most of the room.
        final guiding = _step != _Step.done && _src != null;
        final d = _drawing;
        final aspect = !guiding && d != null && !_showPhoto
            ? d.width / d.height
            : (_src == null ? null : _src!.width / _src!.height);
        final maxH = c.maxHeight * (guiding ? 0.68 : 0.5);
        final h = aspect == null
            ? c.maxHeight * 0.45
            : math.min(maxH, (c.maxWidth - 32) / aspect + 32);
        return Column(children: [
          SizedBox(height: h, child: _buildCanvasArea()),
          Expanded(child: _buildPanel()),
        ]);
      }),
    );
  }

  Widget _buildCanvasArea() {
    final photo = _photo;
    final drawing = _drawing;
    Widget content;
    if (_src == null || photo == null) {
      content = _EmptyState(onPick: _pickImage);
    } else if (_step != _Step.done) {
      content = AspectRatio(
        aspectRatio: photo.width / photo.height,
        child: LayoutBuilder(builder: (context, c) {
          final size = Size(c.maxWidth, c.maxHeight);
          return GestureDetector(
            onPanStart: (d) => _onPanStart(d, size),
            onPanUpdate: (d) => _onPanUpdate(d, size),
            onPanEnd: (_) => _onPanEnd(),
            onTapUp: (d) => _onTap(d, size),
            child: Stack(fit: StackFit.expand, children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: RawImage(image: photo, fit: BoxFit.fill),
              ),
              CustomPaint(
                painter: _GuidePainter(
                  lasso: List.of(_lasso),
                  closed: _step != _Step.lasso,
                  nose: _nose,
                  eyes: List.of(_eyes),
                ),
              ),
            ]),
          );
        }),
      );
    } else if (_showPhoto) {
      content = AspectRatio(
        aspectRatio: photo.width / photo.height,
        child: RawImage(image: photo, fit: BoxFit.fill),
      );
    } else if (drawing != null) {
      content = DecoratedBox(
        decoration: BoxDecoration(boxShadow: [
          BoxShadow(
            color: Colors.black.withAlpha(35),
            blurRadius: 20,
            offset: const Offset(0, 6),
          ),
        ]),
        child: PaintingView(
          painting: drawing,
          animate: _animateNext,
          duration: const Duration(milliseconds: 3500),
        ),
      );
    } else {
      content = const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Stack(alignment: Alignment.center, children: [
        Center(child: content),
        if (_busy)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
            decoration: BoxDecoration(
              color: Colors.black.withAlpha(170),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Row(mainAxisSize: MainAxisSize.min, children: [
              SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
              SizedBox(width: 12),
              Text('Pen wordt gepakt…', style: TextStyle(color: Colors.white)),
            ]),
          ),
      ]),
    );
  }

  Widget _buildPanel() {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface,
      elevation: 2,
      child: ListView(
        padding: EdgeInsets.fromLTRB(
            20, 12, 20, 24 + MediaQuery.paddingOf(context).bottom),
        children: switch (_step) {
          _Step.pick => _pickPanel(),
          _Step.lasso || _Step.nose || _Step.eyes => _guidePanel(),
          _Step.done => _donePanel(),
        },
      ),
    );
  }

  List<Widget> _pickPanel() => [
        FilledButton.icon(
          onPressed: _pickImage,
          icon: const Icon(Icons.pets),
          label: const Text('Kies een foto van je huisdier'),
        ),
        const SizedBox(height: 12),
        Text(
          'Daarna wijs je in drie tikken aan waar je huisdier zit, en de app '
          'maakt er een karikatuur van in balpen.',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      ];

  List<Widget> _guidePanel() {
    final theme = Theme.of(context);
    final (nr, title, text) = switch (_step) {
      _Step.lasso => (
          1,
          'Omcirkel je huisdier',
          'Trek met je vinger een lus om het hele dier heen. Ruim mag, '
              'net ernaast is prima.'
        ),
      _Step.nose => (2, 'Tik op de neus', 'Precies op het puntje.'),
      _ => (
          3,
          'Tik op de ogen',
          _eyes.isEmpty
              ? 'Tik op het ene oog en daarna op het andere. Dichte ogen '
                  'mag ook.'
              : 'En nu het andere oog.'
        ),
    };
    return [
      Row(children: [
        CircleAvatar(
          radius: 15,
          backgroundColor: theme.colorScheme.primary,
          child: Text('$nr',
              style: TextStyle(color: theme.colorScheme.onPrimary)),
        ),
        const SizedBox(width: 12),
        Expanded(child: Text(title, style: theme.textTheme.titleMedium)),
        Text('$nr / 3', style: theme.textTheme.labelMedium),
      ]),
      const SizedBox(height: 8),
      Text(text, style: theme.textTheme.bodyMedium),
      const SizedBox(height: 16),
      Wrap(spacing: 8, runSpacing: 8, children: [
        OutlinedButton.icon(
          onPressed: () => setState(_restartGuide),
          icon: const Icon(Icons.restart_alt),
          label: const Text('Opnieuw'),
        ),
        if (_step == _Step.eyes)
          FilledButton.tonal(
            onPressed: _analyse,
            child: Text(_eyes.isEmpty ? 'Ogen niet zichtbaar' : 'Klaar, één oog'),
          ),
        TextButton.icon(
          onPressed: _pickImage,
          icon: const Icon(Icons.add_photo_alternate_outlined),
          label: const Text('Andere foto'),
        ),
      ]),
    ];
  }

  List<Widget> _donePanel() {
    final theme = Theme.of(context);
    final s = _s;
    return [
      Row(children: [
        Expanded(
          child: FilledButton.icon(
            onPressed: _pickImage,
            icon: const Icon(Icons.add_photo_alternate_outlined),
            label: const Text('Andere foto'),
          ),
        ),
        const SizedBox(width: 8),
        IconButton.filledTonal(
          tooltip: 'Opnieuw aanwijzen',
          onPressed: _busy ? null : () => setState(_restartGuide),
          icon: const Icon(Icons.ads_click),
        ),
        IconButton.filledTonal(
          tooltip: 'Nog een keer tekenen (andere lijnen)',
          onPressed: _busy
              ? null
              : () => _update(s.copyWith(seed: s.seed + 1), animate: true),
          icon: const Icon(Icons.casino_outlined),
        ),
      ]),
      const SizedBox(height: 4),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Toon de foto'),
        value: _showPhoto,
        onChanged: (v) => setState(() => _showPhoto = v),
      ),
      _slider('Karikatuur', s.exaggerate, 0.0, 2.0,
          (v) => s.copyWith(exaggerate: v)),
      _slider('Neus', s.noseSize, 0.4, 2.0, (v) => s.copyWith(noseSize: v)),
      _slider('Lijndikte', s.lineWidth, 0.5, 2.5,
          (v) => s.copyWith(lineWidth: v)),
      const SizedBox(height: 4),
      Row(children: [
        SizedBox(width: 116, child: Text('Ogen', style: theme.textTheme.labelLarge)),
        Expanded(
          child: SegmentedButton<EyeStyle>(
            showSelectedIcon: false,
            segments: [
              for (final e in EyeStyle.values)
                ButtonSegment(value: e, label: Text(e.label)),
            ],
            selected: {s.eyeStyle},
            onSelectionChanged: (v) => _update(s.copyWith(eyeStyle: v.first)),
          ),
        ),
      ]),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Tong of glimlach'),
        value: s.mouth,
        onChanged: (v) => _update(s.copyWith(mouth: v)),
      ),
      Text('Pen', style: theme.textTheme.labelLarge),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 4, children: [
        for (final e in _inks.entries)
          ChoiceChip(
            avatar: CircleAvatar(backgroundColor: Color(0xFF000000 | e.key)),
            label: Text(e.value),
            selected: s.ink == e.key,
            onSelected: (_) => _update(s.copyWith(ink: e.key)),
          ),
      ]),
      const SizedBox(height: 12),
      Text('Papier', style: theme.textTheme.labelLarge),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 4, children: [
        for (final e in _papers.entries)
          ChoiceChip(
            avatar: CircleAvatar(
              backgroundColor: Color(0xFF000000 | e.key),
              child: Container(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: theme.colorScheme.outlineVariant),
                ),
              ),
            ),
            label: Text(e.value),
            selected: s.paper == e.key,
            onSelected: (_) => _update(s.copyWith(paper: e.key)),
          ),
      ]),
      const Divider(height: 28),
      Row(children: [
        Expanded(
          child: FilledButton.tonalIcon(
            onPressed: _exporting || _drawing == null ? null : _exportSvg,
            icon: const Icon(Icons.timeline),
            label: const Text('SVG'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: OutlinedButton.icon(
            onPressed: _exporting || _drawing == null ? null : _exportPng,
            icon: const Icon(Icons.image_outlined),
            label: const Text('PNG'),
          ),
        ),
      ]),
      if (_exporting)
        const Padding(
          padding: EdgeInsets.only(top: 12),
          child: LinearProgressIndicator(),
        ),
    ];
  }

  Widget _slider(String label, double value, double min, double max,
      PetSettings Function(double) apply) {
    final theme = Theme.of(context);
    return SizedBox(
      height: 44,
      child: Row(children: [
        SizedBox(width: 116, child: Text(label, style: theme.textTheme.labelLarge)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            onChanged: (v) => _update(apply(v)),
          ),
        ),
        SizedBox(
          width: 34,
          child: Text(value.toStringAsFixed(1),
              textAlign: TextAlign.right, style: theme.textTheme.labelSmall),
        ),
      ]),
    );
  }
}

/// Lasso, nose and eye markers on top of the photo.
class _GuidePainter extends CustomPainter {
  _GuidePainter({
    required this.lasso,
    required this.closed,
    required this.nose,
    required this.eyes,
  });

  final List<Offset> lasso;
  final bool closed;
  final Offset? nose;
  final List<Offset> eyes;

  @override
  void paint(Canvas canvas, Size size) {
    Offset at(Offset p) => Offset(p.dx * size.width, p.dy * size.height);
    if (lasso.length > 1) {
      final path = Path()..moveTo(at(lasso.first).dx, at(lasso.first).dy);
      for (final p in lasso.skip(1)) {
        path.lineTo(at(p).dx, at(p).dy);
      }
      if (closed) path.close();
      if (closed) {
        // dim everything outside the loop
        final outside = Path()
          ..fillType = PathFillType.evenOdd
          ..addRect(Offset.zero & size)
          ..addPath(path, Offset.zero);
        canvas.drawPath(outside, Paint()..color = Colors.black.withAlpha(90));
      }
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 5
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round
            ..color = Colors.black.withAlpha(80));
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.5
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round
            ..color = const Color(0xFFFFD54F));
    }
    void marker(Offset p, Color c, String label) {
      final o = at(p);
      canvas.drawCircle(o, 11, Paint()..color = Colors.black.withAlpha(90));
      canvas.drawCircle(
          o,
          9,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 3
            ..color = c);
      canvas.drawCircle(o, 2.5, Paint()..color = c);
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            shadows: [Shadow(color: Colors.black.withAlpha(200), blurRadius: 3)],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, o + const Offset(13, -8));
    }

    if (nose != null) marker(nose!, const Color(0xFFFF7043), 'neus');
    for (final e in eyes) {
      marker(e, const Color(0xFF4FC3F7), 'oog');
    }
  }

  @override
  bool shouldRepaint(_GuidePainter old) => true;
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onPick});
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onPick,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 420),
        padding: const EdgeInsets.all(36),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: theme.colorScheme.outlineVariant, width: 2),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.pets, size: 56, color: theme.colorScheme.primary),
          const SizedBox(height: 16),
          Text('Kies een foto van je huisdier', style: theme.textTheme.titleLarge,
              textAlign: TextAlign.center),
          const SizedBox(height: 8),
          Text(
            'Er komt een grappige balpentekening uit: één lijn voor het lijf, '
            'een dikke neus en een paar stipjes.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium,
          ),
        ]),
      ),
    );
  }
}
