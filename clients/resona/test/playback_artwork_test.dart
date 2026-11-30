import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:resona_client/playback_artwork.dart';

void main() {
  testWidgets('vinyl artwork keeps its disc and needle within the record stage', (tester) async {
    await tester.pumpWidget(const MediaQuery(
      data: MediaQueryData(),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: VinylArtwork(
          playing: true,
          side: 200,
          child: ColoredBox(color: Colors.orange),
        )),
      ),
    ));
    expect(tester.getSize(find.byType(VinylArtwork)), const Size(200, 244));
    expect(find.byType(PlaybackArtwork), findsOneWidget);
    await tester.pump(const Duration(seconds: 8));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('artwork rotates, holds its angle on pause and respects reduced motion', (
    tester,
  ) async {
    Future<void> show({
      required bool playing,
      bool reducedMotion = false,
      bool visible = true,
    }) => tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(disableAnimations: reducedMotion),
        child: TickerMode(
          enabled: visible,
          child: PlaybackArtwork(
            playing: playing,
            child: const SizedBox(width: 80, height: 80),
          ),
        ),
      ),
    );
    double turns() => tester.widget<RotationTransition>(
      find.byType(RotationTransition),
    ).turns.value;

    await show(playing: false);
    expect(turns(), 0);
    expect(tester.binding.hasScheduledFrame, isFalse);

    await show(playing: true);
    await tester.pump(const Duration(seconds: 8));
    expect(turns(), closeTo(.25, .001));
    // Position notifications rebuild the page without restarting the rotation.
    await show(playing: true);
    await tester.pump(const Duration(seconds: 8));
    expect(turns(), closeTo(.5, .001));

    await show(playing: false);
    expect(turns(), closeTo(.5, .001));
    await tester.pump(const Duration(seconds: 8));
    expect(turns(), closeTo(.5, .001));
    expect(tester.binding.hasScheduledFrame, isFalse);

    await show(playing: true);
    await tester.pump(const Duration(seconds: 8));
    expect(turns(), closeTo(.75, .001));
    await show(playing: true, reducedMotion: true);
    expect(turns(), closeTo(.75, .001));
    await tester.pump(const Duration(seconds: 8));
    expect(turns(), closeTo(.75, .001));
    expect(tester.binding.hasScheduledFrame, isFalse);

    await show(playing: true);
    await tester.pump(const Duration(seconds: 4));
    expect(turns(), closeTo(.875, .001));
    await show(playing: true, visible: false);
    expect(turns(), closeTo(.875, .001));
    await tester.pump(const Duration(seconds: 8));
    expect(turns(), closeTo(.875, .001));
    await show(playing: true);
    await tester.pump(const Duration(seconds: 8));
    expect(turns(), closeTo(.125, .001));

    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
