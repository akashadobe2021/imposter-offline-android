import 'package:flutter_test/flutter_test.dart';
import 'package:imposter_offline/main.dart';

void main() {
  testWidgets('HomeScreen renders cartoon game title and actions', (tester) async {
    await tester.pumpWidget(const ImposterApp());
    expect(find.text('IMPOSTER'), findsOneWidget);
    expect(find.text('HOST A GAME'), findsOneWidget);
    expect(find.text('JOIN VIA QR / NEARBY'), findsOneWidget);
    expect(find.text('PASS & PLAY (1 PHONE)'), findsOneWidget);
  });
}
