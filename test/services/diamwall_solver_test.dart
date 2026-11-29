import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:olib_api_plugin/olib_api_plugin.dart';

// Seed taken from the real DiamWall page shape (40 hex chars, the first
// character names the digest offset the proof-of-work must hit).
const _seed = '41422B673A3F3952CFB782FA36EDD50B03028CCD';

String _challengeHtml({String seed = _seed}) =>
    '<html><head><title>Checking your browser before accessing</title>'
    '</head><body>'
    '<script>var a0_0x2a54=["$seed","c_token=","array"];</script>'
    '</body></html>';

void main() {
  test('extractSeed finds the 40-hex seed inside the obfuscated array', () {
    expect(DiamWallSolver.extractSeed(_challengeHtml()), _seed);
  });

  test('solveSync returns a token whose digest satisfies the challenge', () {
    final result = DiamWallSolver.solveSync(_challengeHtml());
    expect(result, isNotNull);
    final token = result!['c_token']!;
    expect(token.startsWith(_seed), isTrue);
    final counter = int.parse(token.substring(_seed.length));
    final digest =
        sha1.convert(utf8.encode(_seed + counter.toString())).bytes;
    final offset = int.parse(_seed[0], radix: 16);
    expect(digest[offset], 0xB0);
    expect(digest[offset + 1], 0x0B);
    expect(
      double.parse(result['c_time']!),
      greaterThanOrEqualTo(DiamWallSolver.minSolveSeconds),
    );
  });

  test('solve runs off the main isolate and returns the same shape', () async {
    final result = await DiamWallSolver.solve(_challengeHtml());
    expect(result, isNotNull);
    expect(result!['c_token']!.startsWith(_seed), isTrue);
    expect(result.containsKey('c_time'), isTrue);
  });

  test('looksLikeChallenge accepts 503 and a marked 200 page', () {
    expect(DiamWallSolver.looksLikeChallenge(503, _challengeHtml()), isTrue);
    expect(DiamWallSolver.looksLikeChallenge(200, _challengeHtml()), isTrue);
  });

  test('looksLikeChallenge declines pages without marker or seed', () {
    expect(
      DiamWallSolver.looksLikeChallenge(503, '<h1>Maintenance</h1>'),
      isFalse,
    );
    expect(
      DiamWallSolver.looksLikeChallenge(200, '<h1>Maintenance</h1>'),
      isFalse,
    );
    expect(
      DiamWallSolver.looksLikeChallenge(503, _challengeHtml(seed: 'abc')),
      isFalse,
    );
  });

  test('extractSeed keeps the seed case and rejects short hex', () {
    final lower = _seed.toLowerCase();
    expect(DiamWallSolver.extractSeed(_challengeHtml(seed: lower)), lower);
    expect(
      DiamWallSolver.extractSeed(_challengeHtml(seed: 'ABCDEF')),
      isNull,
    );
  });
}
