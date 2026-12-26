// How long a video can still be: never longer than what the vault can take
// all of and what the phone's storage lasts for; and how it is said.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/time_left.dart';
import 'package:gesture_unlock/vault/vault_room.dart';

const int mb = 1024 * 1024;
const int gb = 1024 * mb;
const int step = 256 * mb;

/// [spare]: the pieces' spare copies grow with it.
VaultRoom room({required int free, int steps = 0, bool spare = false}) =>
    VaultRoom(free: free, steps: steps, stepBytes: step, cost: (n) => n * step * (spare ? 3 : 1));

void main() {
  group('a file', () {
    test('that fits without growing asks nothing of the phone', () {
      expect(room(free: 10 * mb, steps: 1).fits(10 * mb, 0), isTrue);
    });

    test('that makes the vault grow needs whole steps on the phone, and a little more', () {
      final r = room(free: 10 * mb, steps: 2);
      expect(r.fits(10 * mb + 1, step + VaultRoom.spareBytes), isTrue);
      expect(r.fits(10 * mb + 1, step + VaultRoom.spareBytes - 1), isFalse);
      expect(r.fits(10 * mb + 1, null), isTrue, reason: 'not known: it is tried');
      expect(r.fits(10 * mb + 2 * step, 100 * gb), isTrue);
      expect(r.fits(10 * mb + 2 * step + 1, 100 * gb), isFalse, reason: 'the vault may not grow by more');
      expect(room(free: 10 * mb, steps: 2, spare: true).fits(10 * mb + 1, 2 * step), isFalse);
    });
  });

  group('the longest recording', () {
    test('is what the vault can take, with a phone that has plenty', () {
      expect(room(free: 100 * mb, steps: 4).longestRecording(phoneFree: 100 * gb, partBytes: gb), 100 * mb + gb);
      expect(room(free: 0).longestRecording(phoneFree: 100 * gb, partBytes: gb), 0);
      expect(room(free: -3 * mb).longestRecording(phoneFree: 100 * gb, partBytes: gb), 0, reason: 'less than what the index needs');
    });

    test('is what the phone can hold, in a vault with plenty of free space', () {
      expect(room(free: 100 * gb).longestRecording(phoneFree: 3 * gb, partBytes: gb), 3 * gb);
    });

    test('leaves the phone the storage to move it in: a part is there twice for a moment', () {
      // 1 GB in one part, and four steps for it.
      final r = room(free: 0, steps: 100);
      expect(r.longestRecording(phoneFree: 2 * gb + VaultRoom.spareBytes, partBytes: 4 * gb), gb);
      // In smaller parts there is more: each is deleted before the next.
      expect(r.longestRecording(phoneFree: 2 * gb + VaultRoom.spareBytes, partBytes: step),
          2 * gb - step, reason: 'one step is all that is needed beside it');
      // The spare copies grow with it: less.
      expect(room(free: 0, steps: 100, spare: true).longestRecording(phoneFree: 2 * gb + VaultRoom.spareBytes, partBytes: 4 * gb),
          2 * step);
    });

    test('is found exactly: all of it moves in, a byte more does not', () {
      final rnd = Random(7);
      for (var i = 0; i < 300; i++) {
        final r = room(free: rnd.nextInt(600) * mb, steps: rnd.nextInt(12), spare: rnd.nextBool());
        final phone = rnd.nextInt(4000) * mb, part = (1 + rnd.nextInt(8)) * 128 * mb;

        /// Part after part, as the app does it.
        bool all(int bytes) {
          var free = r.free, steps = r.steps, grown = 0, left = bytes, phoneLeft = phone - bytes;
          if (phoneLeft < 0) return false;
          while (left > 0) {
            final p = min(part, left);
            while (free < p) {
              if (steps == 0) return false;
              steps--;
              grown++;
              free += step;
              phoneLeft -= r.cost(grown) - r.cost(grown - 1);
              if (phoneLeft < VaultRoom.spareBytes) return false;
            }
            free -= p;
            phoneLeft += p;
            left -= p;
          }
          return true;
        }

        final n = r.longestRecording(phoneFree: phone, partBytes: part);
        expect(all(n), isTrue, reason: '$i: $n');
        expect(all(n + 1), isFalse, reason: '$i: ${n + 1}');
      }
    });
  });

  group('the time left', () {
    const rate = mb;
    TimeLeft of({int phone = 3600, int free = 0, int? phoneFree = 100 * gb, int recorded = 0}) =>
        TimeLeft.of(rate: rate, phone: Duration(seconds: phone), room: room(free: free), phoneFree: phoneFree, recorded: recorded);

    test('is the smaller of the two, and does not say which', () {
      expect(of(free: 200 * mb).left, const Duration(seconds: 200));
      expect(of(free: 200 * mb, phone: 90).left, const Duration(seconds: 90));
      expect(of(free: 200 * mb).text(recording: false), of(free: 9 * gb, phone: 200).text(recording: false));
      expect(of(free: 200 * mb).text(recording: true), of(free: 9 * gb, phone: 200).text(recording: true));
    });

    test('counts what was recorded already', () {
      expect(of(free: 200 * mb, recorded: 150 * mb).left, const Duration(seconds: 50));
    });

    test('with a full vault is what the phone lasts for, and says that it waits', () {
      for (final t in [of(free: 0), of(free: 200 * mb, recorded: 200 * mb), of(free: 200 * mb, recorded: 300 * mb)]) {
        expect(t.vaultFull, isTrue);
        expect(t.left, const Duration(hours: 1));
        expect(t.text(recording: false), startsWith('No room in the vault. What you record is kept, encrypted'));
        expect(t.text(recording: true), 'waits for room · about 1 h left');
      }
    });

    test('asks only the vault if the phone does not say what is free', () {
      expect(of(free: 200 * mb, phoneFree: null).left, const Duration(seconds: 200));
    });

    test('without a rate is what the phone says', () {
      expect(TimeLeft.of(rate: 0, phone: const Duration(minutes: 9), room: room(free: 0), phoneFree: 0).left, const Duration(minutes: 9));
    });

    test('reads as an estimate, rounded down', () {
      String s(int seconds) => TimeLeft.about(Duration(seconds: seconds));
      expect(s(0), 'less than 10 s');
      expect(s(9), 'less than 10 s');
      expect(s(49), 'about 40 s');
      expect(s(60), 'about 1 min');
      expect(s(239), 'about 3 min');
      expect(s(3599), 'about 59 min');
      expect(s(3600), 'about 1 h');
      expect(s(3600 + 599), 'about 1 h');
      expect(s(3600 + 25 * 60), 'about 1 h 20 min');
      expect(s(2 * 3600 + 3000), 'about 2 h');
      expect(s(10 * 3600), 'more than 10 h');
      expect(const TimeLeft(Duration(minutes: 34)).text(recording: false), 'Room for about 34 min');
      expect(const TimeLeft(Duration(minutes: 32)).text(recording: true), 'about 32 min left');
      expect(const TimeLeft(Duration(minutes: 34)).short(recording: false), 'about 34 min left');
      expect(const TimeLeft(Duration(minutes: 32)).short(recording: true), '32 min left');
      expect(const TimeLeft(Duration(seconds: 5)).short(recording: true), 'less than 10 s left');
    });

    test('warns early enough to make room, and once more at the end', () {
      LeftTone tone(int seconds, bool recording, {bool vaultFull = false}) =>
          TimeLeft(Duration(seconds: seconds), vaultFull: vaultFull).tone(recording: recording);
      expect([tone(600, false), tone(599, false), tone(60, false), tone(59, false)],
          [LeftTone.plenty, LeftTone.soon, LeftTone.soon, LeftTone.last]);
      expect([tone(300, true), tone(299, true), tone(60, true), tone(59, true)],
          [LeftTone.plenty, LeftTone.soon, LeftTone.soon, LeftTone.last]);
      expect(tone(3600, false, vaultFull: true), LeftTone.soon);
      expect(tone(3600, true, vaultFull: true), LeftTone.soon);

      String s(int seconds, bool recording, {bool vaultFull = false}) =>
          TimeLeft(Duration(seconds: seconds), vaultFull: vaultFull).text(recording: recording);
      expect(s(599, false), 'Storage almost full · room for about 9 min');
      expect(s(299, true), 'Storage almost full · about 4 min left');
      expect(s(300, true), 'about 5 min left');
      expect(s(299, true, vaultFull: true), 'Storage almost full · waits for room · about 4 min left');
      expect(s(9, false), "The phone's storage is too full for a video.");
    });

    test('says the same whether it is the phone or the vault that is almost full', () {
      final vault = of(free: 200 * mb), phone = of(free: 9 * gb, phone: 200);
      for (final recording in [true, false]) {
        expect(vault.text(recording: recording), startsWith('Storage almost full'));
        expect(phone.text(recording: recording), vault.text(recording: recording));
        expect(phone.tone(recording: recording), vault.tone(recording: recording));
      }
    });

    test('a video is not begun with no storage for it, whatever the vault has', () {
      expect(of(free: 9 * gb, phone: 10).canRecord, isTrue);
      expect(of(free: 9 * gb, phone: 9).canRecord, isFalse);
      expect(of(free: 5 * mb, phone: 3600).canRecord, isTrue, reason: 'it goes on outside the vault');
      expect(of(free: 0, phone: 9).canRecord, isFalse);
    });

    // The same numbers as in CameraPlanTest.kt: both sides count alike.
    test("how long the phone's storage lasts", () {
      int s(int free, int rate) => TimeLeft.phoneLasts(free: free, rate: rate).inSeconds;
      expect(s(300 * mb, 1000000), 0);
      expect(s(300 * mb + 200000000, 1000000), 100, reason: 'twice: to move it in');
      expect(s(300 * mb + 4000000000, 1000000), 2000);
      expect(s(300 * mb + 9000000000, 1000000), 7000, reason: 'in parts, only the largest is needed twice');
      expect(s(9 * gb, 0), 0);
    });
  });
}
