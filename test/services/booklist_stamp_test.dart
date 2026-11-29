import 'package:flutter_test/flutter_test.dart';
import 'package:zlibx/services/booklist_html_cache.dart';

void main() {
  test('stamp is strictly increasing even inside one millisecond', () {
    var previous = BooklistHtmlCache.stamp();
    for (var i = 0; i < 2000; i++) {
      final next = BooklistHtmlCache.stamp();
      expect(next.isAfter(previous), isTrue);
      previous = next;
    }
  });
}
