import 'package:flutter_test/flutter_test.dart';
import 'package:instant_mirror/main.dart';

void main() {
  testWidgets('shows Instant Mirror home screen', (tester) async {
    await tester.pumpWidget(const InstantMirrorApp());
    expect(find.text('Instant Mirror'), findsOneWidget);
    expect(find.text('Ready to discover devices'), findsOneWidget);
  });
}
