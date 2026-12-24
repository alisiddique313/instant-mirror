import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:instant_mirror/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('shows Instant Mirror home screen', (tester) async {
    await tester.pumpWidget(const InstantMirrorApp());
    await tester.pumpAndSettle();

    expect(find.text('Instant Mirror'), findsOneWidget);
    expect(find.text('staging-1.2.3'), findsOneWidget);
    expect(find.text('Ready. Start the receiver or search for a PC.'),
        findsOneWidget);
  });
}
