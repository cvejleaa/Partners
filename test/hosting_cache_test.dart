// Filer med SAMME navn på tværs af builds må aldrig bruges uden at spørge
// serveren — og de skal kunne få 304 (#95/#119).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final List<dynamic> rules = ((jsonDecode(
          File('firebase.json').readAsStringSync()) as Map)['hosting']
      as Map)['headers'] as List<dynamic>;

  List<String> cacheOf(String source) => <String>[
        for (final dynamic r in rules)
          if (r['source'] == source)
            for (final dynamic h in r['headers'] as List<dynamic>)
              if (h['key'] == 'Cache-Control') h['value'] as String,
      ];

  for (final String f in <String>[
    '**/main.dart.js',
    '**/flutter_bootstrap.js',
    '**/flutter.js',
    '/manifest.json',
  ]) {
    test('$f: spørg hver gang, men hent kun ved ændring', () {
      // 'no-cache' fik altid hele filen (målt); max-age=3600 ville give
      // gammelt JS i op til en time efter en deploy.
      expect(cacheOf(f), <String>['public, max-age=0, must-revalidate']);
    });
  }

  for (final String f in <String>['/', '/index.html']) {
    test('$f gemmes aldrig', () {
      expect(cacheOf(f), <String>['no-cache, no-store, must-revalidate']);
    });
  }
}
