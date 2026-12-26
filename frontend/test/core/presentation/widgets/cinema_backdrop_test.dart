import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';

void main() {
  test(
    'decorative scenes stay distinct across a shelf, even for identical names',
    () {
      final names = List.filled(38, '周末放映室');
      final result = CinemaBackdrop.sequence(names);
      expect(result, hasLength(names.length));
      expect(result, everyElement(inInclusiveRange(0, 8)));
      for (var i = 0; i <= result.length - 6; i++) {
        expect(result.skip(i).take(6).toSet(), hasLength(6));
      }
      expect(CinemaBackdrop.sequence(names.take(10)), result.take(10));
      expect(CinemaBackdrop.sequence(const []), isEmpty);
    },
  );

  testWidgets(
    'all scenes use one local image with no room identifiers or semantics',
    (tester) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.rtl,
          child: Wrap(
            children: [
              for (var scene = 0; scene < 9; ++scene)
                SizedBox(
                  width: 110,
                  height: 145,
                  child: CinemaBackdrop(seed: 'Room $scene', scene: scene),
                ),
            ],
          ),
        ),
      );
      final posters = tester.widgetList<Image>(find.byType(Image));
      expect(posters, hasLength(9));
      for (final image in posters) {
        expect(image.excludeFromSemantics, isTrue);
        expect(
          image.image,
          const AssetImage('assets/artwork/violet-scenes.webp'),
        );
      }
      final positions = tester.widgetList<Positioned>(find.byType(Positioned));
      expect(positions.map((p) => (p.left, p.top)).toSet(), hasLength(9));
      for (final p in positions) {
        expect(p.left, lessThan(0));
        expect(p.top, lessThan(0));
        expect(p.left! + p.width!, greaterThan(548));
        expect(p.top! + p.height!, greaterThan(304));
      }
      await tester.pumpWidget(const SizedBox());
    },
  );
}
