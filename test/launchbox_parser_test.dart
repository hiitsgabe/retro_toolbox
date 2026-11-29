import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/services/launchbox/launchbox_models.dart';
import 'package:retro_toolbox/services/launchbox/launchbox_parser.dart';

const snes = 'Super Nintendo Entertainment System';
const genesis = 'Sega Genesis';
const lynx = 'Atari Lynx';
const kept = {snes, genesis, lynx};

// Game 2's alternate names and images come before the game itself, as the
// real file does not promise any order.
const fixture = '''<?xml version="1.0" standalone="yes"?>
<LaunchBox>
  <GameAlternateName>
    <AlternateName>Swift 1</AlternateName>
    <DatabaseID>2</DatabaseID>
  </GameAlternateName>
  <GameAlternateName>
    <AlternateName>Swift the Porcupine</AlternateName>
    <DatabaseID>2</DatabaseID>
  </GameAlternateName>
  <GameImage>
    <DatabaseID>2</DatabaseID>
    <FileName>swift-shot.png</FileName>
    <Type>Screenshot - Gameplay</Type>
    <CRC32>1</CRC32>
  </GameImage>
  <GameImage>
    <DatabaseID>2</DatabaseID>
    <FileName>swift-box.jpg</FileName>
    <Type>Box - Front</Type>
    <Region>North America</Region>
    <CRC32>2</CRC32>
  </GameImage>
  <Game>
    <Name>Starfall Depths</Name>
    <ReleaseDate>1994-03-19T00:00:00-08:00</ReleaseDate>
    <Overview>Samus returns.
She explores Zebes &amp; fights Ridley.</Overview>
    <MaxPlayers>1</MaxPlayers>
    <Cooperative>false</Cooperative>
    <DatabaseID>1</DatabaseID>
    <CommunityRating>4.5</CommunityRating>
    <Platform>Super Nintendo Entertainment System</Platform>
    <CommunityRatingCount>80</CommunityRatingCount>
    <Genres>Action; Platform</Genres>
    <Developer>Nintendo R&amp;D1</Developer>
    <Publisher>Nintendo</Publisher>
  </Game>
  <Game>
    <Name>Swift the Porcupine</Name>
    <ReleaseYear>1991</ReleaseYear>
    <DatabaseID>2</DatabaseID>
    <Platform>Sega Genesis</Platform>
    <Genres />
  </Game>
  <Game>
    <Name>Comet Badger</Name>
    <DatabaseID>3</DatabaseID>
    <Platform>Sony Playstation</Platform>
  </Game>
  <GameAlternateName>
    <AlternateName>Mineral 3</AlternateName>
    <DatabaseID>1</DatabaseID>
  </GameAlternateName>
  <GameAlternateName>
    <AlternateName>Crash</AlternateName>
    <DatabaseID>3</DatabaseID>
  </GameAlternateName>
  <GameImage>
    <DatabaseID>1</DatabaseID>
    <FileName>mineral-logo.png</FileName>
    <Type>Clear Logo</Type>
  </GameImage>
  <GameImage>
    <DatabaseID>1</DatabaseID>
    <FileName>mineral-banner.png</FileName>
    <Type>Banner</Type>
  </GameImage>
  <GameImage>
    <DatabaseID>1</DatabaseID>
    <FileName>mineral-b.jpg</FileName>
    <Type>Box - Front</Type>
  </GameImage>
  <GameImage>
    <DatabaseID>1</DatabaseID>
    <FileName>mineral-a.jpg</FileName>
    <Type>Box - Front</Type>
  </GameImage>
  <Platform>
    <Name>Super Nintendo Entertainment System</Name>
    <Developer>Nintendo</Developer>
  </Platform>
</LaunchBox>
''';

Stream<List<int>> bytesOf(String s) => Stream.value(utf8.encode(s));

/// One line per game, so two parses compare as plain strings.
Map<String, List<String>> summary(Map<String, List<LaunchboxGame>> r) => {
  for (final e in r.entries) e.key: [for (final g in e.value) jsonEncode(g.toJson())],
};

void main() {
  test('only kept platforms appear, each requested one as a key', () async {
    final r = await parseLaunchboxXml(bytesOf(fixture), kept);
    expect(r.keys.toSet(), kept);
    expect(r[snes]!.map((g) => g.name), ['Starfall Depths']);
    expect(r[genesis]!.map((g) => g.name), ['Swift the Porcupine']);
    expect(r[lynx], isEmpty);
  });

  test('alternate names and images attach to the right game, even when they come first', () async {
    final r = await parseLaunchboxXml(bytesOf(fixture), kept);
    final mineral = r[snes]!.single;
    final swift = r[genesis]!.single;
    expect(mineral.alternateNames, ['Mineral 3']);
    expect(mineral.images.map((i) => i.file), ['mineral-a.jpg', 'mineral-b.jpg', 'mineral-logo.png']);
    // The alternate name equal to the game's own name is dropped.
    expect(swift.alternateNames, ['Swift 1']);
    expect(swift.images.map((i) => [i.type, i.file, i.region]), [
      [LaunchboxImageType.boxFront, 'swift-box.jpg', 'North America'],
      [LaunchboxImageType.screenshot, 'swift-shot.png', null],
    ]);
  });

  test('fields read through, a self-closing Genres is empty', () async {
    final r = await parseLaunchboxXml(bytesOf(fixture), kept);
    final mineral = r[snes]!.single;
    final swift = r[genesis]!.single;
    expect(mineral.id, 1);
    expect(mineral.releaseDate, 19940319);
    expect(mineral.genres, ['Action', 'Platform']);
    expect(mineral.developer, 'Nintendo R&D1');
    expect(mineral.rating, 4.5);
    expect(swift.releaseDate, 19910000);
    expect(swift.genres, isEmpty);
  });

  test('overview keeps its newlines and decodes &amp;', () async {
    final r = await parseLaunchboxXml(bytesOf(fixture), kept);
    expect(r[snes]!.single.overview, 'Samus returns.\nShe explores Zebes & fights Ridley.');
  });

  test('reads a Stream<Uint8List>, as File.openRead gives', () async {
    final r = await parseLaunchboxXml(Stream<Uint8List>.value(utf8.encode(fixture)), kept);
    expect(r[snes]!.single.name, 'Starfall Depths');
  });

  group('input that is not a whole LaunchBox file throws FormatException', () {
    Future<void> rejects(String xml) => expectLater(parseLaunchboxXml(bytesOf(xml), kept), throwsFormatException);

    test('cut after the first game', () => rejects(fixture.substring(0, fixture.indexOf('</Game>') + '</Game>'.length)));
    test('cut inside a field', () => rejects(fixture.substring(0, fixture.indexOf('Zebes'))));
    test('not XML', () => rejects('Not a LaunchBox file, just some words.'));
    test('empty', () => rejects(''));
    test('another root element', () => rejects(fixture.replaceAll('LaunchBox>', 'Catalog>')));
  });

  group('zip', () {
    late Directory dir;
    late String zip;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('lb_parse_');
      final data = utf8.encode(fixture);
      zip = '${dir.path}/Metadata.zip';
      File(zip).writeAsBytesSync(ZipEncoder().encodeBytes(Archive()..addFile(ArchiveFile('Metadata.xml', data.length, data))));
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('parseLaunchboxZip gives the same result and onProgress ends at 1.0', () async {
      final progress = <double>[];
      final fromZip = await parseLaunchboxZip(zip, kept, onProgress: progress.add);
      final fromXml = await parseLaunchboxXml(bytesOf(fixture), kept);
      expect(summary(fromZip), summary(fromXml));
      expect(progress, isNotEmpty);
      expect(progress.last, 1.0);
    });

    test('an onProgress that throws stops the parse with that exception', () async {
      await expectLater(
        parseLaunchboxZip(zip, kept, onProgress: (_) => throw const FileSystemException('cancelled')),
        throwsA(isA<FileSystemException>().having((e) => e.message, 'message', 'cancelled')),
      );
    });
  });
}
