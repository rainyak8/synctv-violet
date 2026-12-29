import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';

void main() {
  testWidgets('the placeholder is a solid surface without any artwork', (
    tester,
  ) async {
    await tester.pumpWidget(const CinemaBackdrop());
    expect(find.byType(ColoredBox), findsOneWidget);
    expect(find.byType(DecoratedBox), findsNothing);
    expect(find.byType(Image), findsNothing);
    expect(find.byType(RawImage), findsNothing);
  });
}
