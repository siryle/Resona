import 'dart:math' as math;
import 'package:flutter/material.dart';

class VinylArtwork extends StatelessWidget {
  final bool playing;
  final double side;
  final Widget child;

  const VinylArtwork({super.key, required this.playing, required this.side, required this.child});

  @override
  Widget build(BuildContext context) => SizedBox(
    width: side,
    height: side * 1.22,
    child: Stack(
      children: [
        Positioned(
          left: side * .015, top: side * .235,
          width: side * .97, height: side * .97,
          child: DecoratedBox(decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0x06ffffff),
            border: Border.all(color: const Color(0x14ffffff)),
          )),
        ),
        Positioned(
          left: side * .04, top: side * .26,
          width: side * .92, height: side * .92,
          child: DecoratedBox(
            decoration: const BoxDecoration(shape: BoxShape.circle, boxShadow: [
              BoxShadow(color: Color(0x4d000000), blurRadius: 10, offset: Offset(0, 6)),
            ]),
            child: PlaybackArtwork(
              playing: playing,
              child: CustomPaint(
                painter: _RecordGrooves(),
                child: Center(child: SizedBox.square(
                  dimension: side * .6072,
                  child: ClipOval(child: child),
                )),
              ),
            ),
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(child: AnimatedRotation(
            turns: playing ? 0 : -25 / 360,
            alignment: const Alignment(0, 2 * .055 / 1.22 - 1),
            duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 250),
            curve: Curves.easeInOut,
            child: CustomPaint(painter: _RecordNeedle()),
          )),
        ),
      ],
    ),
  );
}

class _RecordGrooves extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final bounds = Offset.zero & size;
    canvas.drawOval(bounds, Paint()..shader = const LinearGradient(
      colors: [Color(0xff222222), Color(0xff050505), Color(0xff141414)],
      begin: Alignment.topLeft, end: Alignment.bottomRight,
    ).createShader(bounds));
    for (var i = 0; i < 32; i++) {
      canvas.drawCircle(center, size.width * (.488 - i * .0049), Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = .7
        ..color = i % 3 == 0 ? const Color(0x0bffffff) : const Color(0x05ffffff));
    }
  }
  @override
  bool shouldRepaint(_RecordGrooves oldDelegate) => false;
}

class _RecordNeedle extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width);
    const pivot = Offset(.5, .055);
    canvas.drawCircle(pivot, .045, Paint()..color = const Color(0x29000000));
    canvas.drawCircle(pivot, .045, Paint()
      ..color = const Color(0x14ffffff)..style = PaintingStyle.stroke..strokeWidth = .002);
    final arm = Path()..moveTo(.5, .055)..lineTo(.545, .28)
      ..quadraticBezierTo(.555, .33, .625, .375)..lineTo(.745, .465);
    canvas.drawPath(arm, Paint()..color = const Color(0x38000000)
      ..style = PaintingStyle.stroke..strokeCap = StrokeCap.round..strokeWidth = .023);
    canvas.drawPath(arm, Paint()..color = const Color(0xffefefef)
      ..style = PaintingStyle.stroke..strokeCap = StrokeCap.round..strokeWidth = .017);
    canvas.drawCircle(pivot, .025, Paint()..color = Colors.white);
    canvas.drawCircle(pivot, .01, Paint()..color = const Color(0xffcccccc));
    canvas.translate(.746, .464);
    canvas.rotate(38 * math.pi / 180);
    final cartridge = RRect.fromRectAndRadius(const Rect.fromLTWH(-.055, -.029, .11, .058), const Radius.circular(.009));
    canvas.drawRRect(cartridge, Paint()..color = Colors.white);
    canvas.drawRRect(cartridge, Paint()..color = const Color(0x38000000)..style = PaintingStyle.stroke..strokeWidth = .002);
    for (final y in [-.012, .012]) {
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(.003, y - .002, .035, .004), const Radius.circular(.002)), Paint()..color = const Color(0x99808080));
    }
  }
  @override
  bool shouldRepaint(_RecordNeedle oldDelegate) => false;
}

class PlaybackArtwork extends StatefulWidget {
  final bool playing;
  final Widget child;

  const PlaybackArtwork({
    super.key,
    required this.playing,
    required this.child,
  });

  @override
  State<PlaybackArtwork> createState() => _PlaybackArtworkState();
}

class _PlaybackArtworkState extends State<PlaybackArtwork>
    with SingleTickerProviderStateMixin {
  late final _rotation = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 32),
  );

  void _syncRotation() {
    final rotating = widget.playing &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (rotating) {
      if (!_rotation.isAnimating) _rotation.repeat();
    } else {
      _rotation.stop(canceled: false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncRotation();
  }

  @override
  void didUpdateWidget(PlaybackArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncRotation();
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(
    turns: _rotation,
    child: widget.child,
  );
}
