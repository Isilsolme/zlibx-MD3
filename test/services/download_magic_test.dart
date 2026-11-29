import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';

List<int> _bytes(List<int> head, {int length = 80}) {
  final out = List<int>.filled(length, 0);
  for (var i = 0; i < head.length && i < length; i++) {
    out[i] = head[i];
  }
  return out;
}

List<int> _mobiHead() {
  final head = List<int>.filled(80, 0);
  const magic = [0x42, 0x4F, 0x4F, 0x4B, 0x4D, 0x4F, 0x42, 0x49];
  for (var i = 0; i < magic.length; i++) {
    head[60 + i] = magic[i];
  }
  return head;
}

void main() {
  test('extensionOf ignores the staging .part suffix', () {
    expect(DownloadMagic.extensionOf('/tmp/Book - 1.epub.part'), 'epub');
    expect(DownloadMagic.extensionOf('Book.PDF'), 'pdf');
    expect(DownloadMagic.extensionOf('no-extension'), '');
    expect(DownloadMagic.extensionOf('trailing.'), '');
  });

  test('zip-family magic', () {
    final zip = _bytes(const [0x50, 0x4B, 0x03, 0x04]);
    expect(DownloadMagic.mismatchFor('book.epub.part', zip), isFalse);
    expect(DownloadMagic.mismatchFor('book.docx', zip), isFalse);
    expect(DownloadMagic.mismatchFor('book.cbz', zip), isFalse);
    expect(
      DownloadMagic.mismatchFor('book.epub', _bytes(const [0x25, 0x50])),
      isTrue,
    );
  });

  test('pdf magic', () {
    final pdf = _bytes(const [0x25, 0x50, 0x44, 0x46, 0x2D]);
    expect(DownloadMagic.mismatchFor('book.pdf.part', pdf), isFalse);
    expect(
      DownloadMagic.mismatchFor('book.pdf', _bytes(const [0x50, 0x4B])),
      isTrue,
    );
  });

  test('mobi magic lives at offset 60', () {
    expect(DownloadMagic.mismatchFor('book.mobi', _mobiHead()), isFalse);
    expect(DownloadMagic.mismatchFor('book.azw3', _mobiHead()), isFalse);
    expect(
      DownloadMagic.mismatchFor('book.mobi', _bytes(const [0x50, 0x4B])),
      isTrue,
    );
  });

  test('fb2 accepts a BOM before the opening angle bracket', () {
    expect(
      DownloadMagic.mismatchFor('book.fb2', _bytes(const [0x3C])),
      isFalse,
    );
    expect(
      DownloadMagic.mismatchFor(
        'book.fb2',
        _bytes(const [0xEF, 0xBB, 0xBF, 0x3C]),
      ),
      isFalse,
    );
    expect(
      DownloadMagic.mismatchFor('book.fb2', _bytes(const [0x50, 0x4B])),
      isTrue,
    );
  });

  test('djvu magic', () {
    expect(
      DownloadMagic.mismatchFor(
        'book.djvu',
        _bytes(const [0x41, 0x54, 0x26, 0x54, 0x46, 0x4F, 0x52, 0x4D]),
      ),
      isFalse,
    );
    expect(
      DownloadMagic.mismatchFor('book.djvu', _bytes(const [0x25, 0x50])),
      isTrue,
    );
  });

  test('formats without a magic and unknown extensions always pass', () {
    expect(
      DownloadMagic.mismatchFor('book.txt', _bytes(const [0x00, 0x01])),
      isFalse,
    );
    expect(
      DownloadMagic.mismatchFor('book.unknownext', const []),
      isFalse,
    );
    expect(DownloadMagic.mismatchFor('noext', _bytes(const [0x25])), isFalse);
  });

  test('readHead returns the on-disk prefix or an empty list', () async {
    final dir = await Directory.systemTemp.createTemp('magic_test');
    try {
      final file = File('${dir.path}/book.epub.part');
      await file.writeAsBytes(_bytes(const [0x50, 0x4B, 0x03, 0x04]));
      final head = await DownloadMagic.readHead(file.path);
      expect(head.take(4), const [0x50, 0x4B, 0x03, 0x04]);
      expect(await DownloadMagic.readHead('${dir.path}/missing.epub'), isEmpty);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
