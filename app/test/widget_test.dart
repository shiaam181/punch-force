import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Smoke test builds widget tree', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: Text('Punch Force'),
          ),
        ),
      ),
    );

    expect(find.text('Punch Force'), findsOneWidget);
  });
}
