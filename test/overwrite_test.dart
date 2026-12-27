// "Overwrite the oldest recordings when everything is full": what may give
// way, and in which order.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/recorder/overwrite.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:gesture_unlock/vault/vault_room.dart';

final DateTime opened = DateTime(2026, 12, 26, 12);

IndexEntry entry(
  String id, {
  int daysOld = 1,
  int bytes = 100,
  List<String> tags = const ['camera'],
  bool favorite = false,
  bool released = false,
  bool damaged = false,
  ItemKind kind = ItemKind.video,
}) {
  final at = opened.subtract(Duration(days: daysOld));
  return IndexEntry(
    item: VaultItem(
      id: id, title: id, category: kind, mimeType: 'video/mp4', fileSizeBytes: bytes, //
      createdAt: at, updatedAt: at, tags: tags, isFavorite: favorite,
    ),
    fileKey: released || damaged ? null : Uint8List(32),
    extents: [Extent(1, 1)],
    byteLength: bytes,
    released: released ? ReleasedRecord(manifestId: 'm', version: 'v', mac: 'aa', size: bytes) : null,
  );
}

void main() {
  List<String>? picked(List<IndexEntry> from, int bytes, {Map<String, Elsewhere> backup = const {}}) =>
      Overwrite.pick(from, bytes: bytes, since: opened, backup: (e) => backup[e.item.id] ?? Elsewhere.never)
          ?.map((p) => p.entry.item.id)
          .toList();

  test('only what the app itself recorded may give way, whole and on the phone', () {
    bool may(IndexEntry e) => Overwrite.mayGo(e, since: opened);
    expect(may(entry('video')), isTrue);
    expect(may(entry('photo', kind: ItemKind.image)), isTrue);
    expect(may(entry('sound', tags: ['recording', 'src:1'])), isTrue);
    expect(may(entry('imported', tags: [])), isFalse);
    expect(may(entry('imported, with a tag', tags: ['holiday'])), isFalse);
    expect(may(entry('favourite', favorite: true)), isFalse);
    expect(may(entry('only in the backup', released: true)), isFalse);
    expect(may(entry('damaged', damaged: true)), isFalse);
    final note = entry('note', kind: ItemKind.note);
    expect(may(IndexEntry(item: note.item)), isFalse);
  });

  test('nothing recorded since the camera was opened', () {
    expect(Overwrite.mayGo(entry('an earlier part', daysOld: 0), since: opened), isFalse);
    expect(picked([entry('new', daysOld: -1), entry('at that moment', daysOld: 0)], 50), isNull);
  });

  test('the oldest first, and no more than it takes', () {
    final all = [entry('b', daysOld: 5), entry('d', daysOld: 1), entry('a', daysOld: 9), entry('c', daysOld: 3)];
    expect(picked(all, 1), ['a']);
    expect(picked(all, 100), ['a']);
    expect(picked(all, 101), ['a', 'b']);
    expect(picked(all, 400), ['a', 'b', 'c', 'd']);
  });

  test('what the backup has goes before it; what it may have, never', () {
    final all = [for (var i = 1; i <= 6; i++) entry('$i', daysOld: 10 - i)];
    const backup = {'1': Elsewhere.unsure, '3': Elsewhere.had, '5': Elsewhere.had};
    expect(picked(all, 500, backup: backup), ['3', '5', '2', '4', '6']);
    expect(picked(all, 250, backup: backup), ['3', '5', '2']);
    expect(picked(all, 501, backup: backup), isNull);
  });

  test('a video that begins on a full phone has its first part, and what comes while that moves in', () {
    const mb = 1000 * 1000;
    expect(Overwrite.phoneFull(null, 1), isFalse); // not known
    expect(Overwrite.phoneFull(Overwrite.spareBytes + 10, 10), isFalse);
    expect(Overwrite.phoneFull(Overwrite.spareBytes + 9, 10), isTrue);
    for (final rate in [mb, 3 * mb, 15 * mb]) {
      final beside = Overwrite.toBegin(rate) - Overwrite.spareBytes - Overwrite.leastPart;
      expect(beside / rate, closeTo(2 * Overwrite.leastPart / Overwrite.movedASecond, 1), reason: '$rate');
    }
    expect(VaultRoom.spareBytes, lessThan(Overwrite.spareBytes));
  });

  test('if it would not be enough, nothing goes at all', () {
    final all = [entry('a'), entry('b'), entry('favourite', favorite: true, bytes: 10000), entry('imported', tags: [], bytes: 10000)];
    expect(picked(all, 200), ['a', 'b']);
    expect(picked(all, 201), isNull);
    expect(picked([entry('favourite', favorite: true)], 1), isNull);
  });
}
