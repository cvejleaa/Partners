import 'package:flutter_test/flutter_test.dart';
import 'package:partners/online/online_service.dart';

void main() {
  test('spilkoder er 6 tegn, til at læse højt — og forskellige', () {
    final Set<String> codes = <String>{
      for (int i = 0; i < 2000; i++) newGameCode(),
    };
    for (final String c in codes) {
      // 4 tegn (som før) skal gøre testen rød: de kan prøves af på timer.
      expect(c, matches(RegExp(r'^[A-HJ-NP-Z2-9]{6}$')));
    }
    // 2000 af ~1 mia.: højst en enkelt dublet ved et uheld.
    expect(codes.length, greaterThan(1997));
  });
}
