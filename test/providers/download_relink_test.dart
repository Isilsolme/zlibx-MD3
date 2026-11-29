import 'package:flutter_test/flutter_test.dart';
import 'package:zlibx/providers/download_provider.dart';

void main() {
  test('the real path recorded at publish time wins', () {
    expect(
      orphanRelinkCandidates(
        storedRealPath: '/storage/emulated/0/Download/zlibx/A - 1.epub',
        externalRoot: '/storage/emulated/0',
        displayName: 'A - 1.epub',
      ),
      [
        '/storage/emulated/0/Download/zlibx/A - 1.epub',
        '/storage/emulated/0/Download/zlibx/A - 1.epub',
      ],
    );
  });

  test('falls back to the rebuilt Download/zlibx filename', () {
    expect(
      orphanRelinkCandidates(
        externalRoot: '/storage/emulated/0',
        displayName: 'B - 2.pdf',
      ),
      ['/storage/emulated/0/Download/zlibx/B - 2.pdf'],
    );
  });

  test('empty inputs produce no candidates', () {
    expect(
      orphanRelinkCandidates(displayName: 'C.epub'),
      isEmpty,
    );
    expect(
      orphanRelinkCandidates(
        storedRealPath: '',
        externalRoot: '',
        displayName: 'C.epub',
      ),
      isEmpty,
    );
  });
}
