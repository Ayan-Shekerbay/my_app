import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/nis_client.dart';
import 'package:mobile/nis_sign_in.dart';

void main() {
  const storage = FlutterSecureStorage();
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  Widget form({
    Key? key,
    required Future<void> Function(String, String) signIn,
  }) => MaterialApp(
    home: Scaffold(
      body: NisSignIn(key: key, signIn: signIn, onSuccess: () {}),
    ),
  );

  testWidgets('remember stores credentials only after a successful sign-in', (
    tester,
  ) async {
    var reject = true;
    Future<void> signIn(String username, String password) async {
      expect(username, 'teacher');
      expect(password, 'test-password');
      if (reject) throw const NisError('Кіру сәтсіз.');
    }

    await tester.pumpWidget(form(signIn: signIn));
    await tester.pumpAndSettle();
    final checkbox = find.byType(CheckboxListTile);
    expect(tester.widget<CheckboxListTile>(checkbox).value, isFalse);
    await tester.enterText(find.byType(TextField).at(0), ' teacher ');
    await tester.enterText(find.byType(TextField).at(1), 'test-password');
    await tester.tap(checkbox);
    await tester.tap(find.widgetWithText(FilledButton, 'Кіру'));
    await tester.pumpAndSettle();
    expect(await storage.readAll(), isEmpty);

    reject = false;
    await tester.tap(find.widgetWithText(FilledButton, 'Кіру'));
    await tester.pumpAndSettle();
    expect(await storage.readAll(), hasLength(1));
    await tester.pumpWidget(
      form(key: const ValueKey('reopened'), signIn: signIn),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(checkbox).value, isTrue);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      'teacher',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      'test-password',
    );

    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(checkbox).value, isFalse);
    expect(await storage.readAll(), isEmpty);
  });
}
