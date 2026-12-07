import 'package:flutter/material.dart';

import '../sync/vault_sync.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';

/// Stage 4d: what happens to the other phones of a backup account: keep,
/// revoke now, or revoke after it has sent what it holds. Shown at the end
/// of a restore (the recovery code is still in hand there) and from the
/// Backup screen's phone rows.

String dayText(DateTime t) => '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

/// The line under a phone: when it was added, when it last sent something,
/// and (Stage 4d) where an erase order for it stands.
String phoneDetail(BackupDevice d) {
  final parts = ['Added ${dayText(d.added)}'];
  if (d.lastSent != null) parts.add('last sent something on ${dayText(d.lastSent!)}');
  if (d.revoked != null) {
    parts.add('revoked ${dayText(d.revoked!)}');
  } else if (d.restricted) {
    parts.add(d.revokeBy == null
        ? 'finishing what it holds, then revoked'
        : 'finishing what it holds, revoked by ${dayText(d.revokeBy!)} at the latest');
  }
  final e = eraseDetail(d);
  if (e != null) parts.add(e);
  return parts.join(' · ');
}

/// Where an erase order for another phone stands; null if nothing to say.
String? eraseDetail(BackupDevice d) {
  final o = d.order;
  String day(DateTime? t) => t == null ? '' : ' ${dayText(t)}';
  // An order for a phone that has since withdrawn its key ("cannot be
  // erased remotely" turned on there): it does not listen for it.
  if ((d.eraseStatus == EraseStatus.ordered || d.eraseStatus == EraseStatus.delivered) && d.receiptKey == null) {
    return 'erase ordered${day(o?.ordered)}, but that phone cannot be erased remotely: it does not carry the order out';
  }
  switch (d.eraseStatus) {
    case EraseStatus.ordered:
      return 'erase ordered${day(o?.ordered)}, not received yet (the order can act until${day(o?.validUntil)})';
    case EraseStatus.delivered:
      return 'erase received${day(o?.delivered)}, no confirmation yet';
    case EraseStatus.confirmed:
      return 'erase confirmed on${day(o?.receiptDay)}';
    case EraseStatus.badReceipt:
      return 'a confirmation came that does not check out with that phone\'s key: do not count on the erase';
    case EraseStatus.cancelled:
      return 'erase order cancelled${day(o?.cancelled)}';
    case EraseStatus.none:
      if (d.isThisPhone || d.revoked != null) return null;
      // Said only where the server could pass an order on (else nothing can be).
      return d.erasable || !d.serverErases ? null : 'cannot be erased remotely';
  }
}

/// What was chosen for the other phones: [choices], and which of those
/// revoked are also ordered erased.
class PhoneDecision {
  final Map<String, PhoneChoice> choices;
  final Set<String> erase;
  const PhoneDecision(this.choices, [this.erase = const {}]);
}

/// The last day an order made now can act (shown before it is made).
DateTime orderLastDay([DateTime? now]) {
  final t = (now ?? DateTime.now()).toUtc();
  return DateTime.utc(t.year, t.month, t.day).add(const Duration(days: VaultSync.orderValidDays));
}

const String eraseText = 'The next time that phone reaches the backup server, it erases the vault, every decoy vault '
    'in it, recordings waiting to be filed and its upload queue, without its PIN, even if someone is using it at that '
    'moment. Afterwards the app on it opens only as its cover, with no way into a vault. It cannot reach files that '
    'were exported or shared from it. You will see here whether it confirmed the erase.';

const String eraseLimitsText = 'The erase happens only when that phone reaches the server with this app able to run. '
    'A phone that is switched off, offline, in a shielded bag, or has had the app force-stopped, its stop code used or '
    'a decoy vault opened, does not get the order; nor does one that has stopped listening (90 days after its vault '
    'was last opened online, unless set otherwise on it). If someone copied the phone\'s storage before the erase, the '
    'erase does not reach that copy. A confirmation means the app did the erase; it cannot prove that no copy exists.';

String notErasableText(BackupDevice d) => d.serverErases
    ? 'That phone can not be erased remotely: it has never told this backup how to check an order (its app is older, '
        'it was set up before and its recovery code was never typed on it, or "cannot be erased remotely" is on there).'
    : 'That phone can not be erased remotely: this backup server is older than the version that can pass on an erase '
        'order.';

const String keepText = 'It goes on backing up to this account. Choose this if you still have it and use it.';
const String revokeNowText = 'The server refuses it from now on. Anything it saved while offline and has not sent '
    'yet will not reach this backup.';
const String revokeAfterText = 'From now on it can no longer read or change the backup. It may finish sending what '
    'it saved while offline, for up to 14 days (until its upload login expires), or until it says it has sent '
    'everything. Then the server refuses it.';
const String oldServerText = 'This backup server can only revoke a phone at once: it is older than the version '
    'that lets a phone finish sending first.';

/// Released items (Stage 4c) on the other phone: what revoking does to them.
const String releasedText = 'If that phone keeps some files only as a preview ("Full size is in the backup"), '
    'it can no longer fetch their full size once it is revoked or being revoked. They stay in the backup, and '
    'this phone has them. If you still use that phone, open its vault first and use Backup › "Fetch everything '
    'back", then choose here.';

const String laterText = 'Until you choose, the other phones stay fully active: they can read and change '
    'everything in this backup. You can choose later in Backup › Phones (it needs the recovery code).';

/// Asks what to do with each of [others] (not this phone, not revoked).
/// Nothing is chosen beforehand. Null: decide later (nothing changes).
///
/// The reader of a sealed backup (a computer, [BackupDevice.isReader]) is
/// never asked about here, whoever passes it: the choices are for phones.
/// With nothing left to ask about, nothing is shown and nothing changes.
Future<PhoneDecision?> askOtherPhones(BuildContext context, List<BackupDevice> others, {bool afterRestore = false}) async {
  final phones = [for (final d in others) if (!d.isReader) d];
  if (phones.isEmpty) return null;
  return showDialog<PhoneDecision>(
    context: context,
    barrierDismissible: false,
    builder: (_) => OtherPhonesDialog(others: phones, afterRestore: afterRestore),
  );
}

/// Sealed mode, after a restore: files the restore left in the backup
/// because only the reader can open them. Said before the vault opens.
String sealedSkippedText(int n) => '$n ${n == 1 ? 'file' : 'files'} in this backup ${n == 1 ? 'is' : 'are'} sealed: only '
    'the reader on your computer can open ${n == 1 ? 'it' : 'them'}, so ${n == 1 ? 'it was' : 'they were'} not restored '
    'to this phone. ${n == 1 ? 'It stays' : 'They stay'} in the backup. To have ${n == 1 ? 'it' : 'them'} here, export '
    '${n == 1 ? 'it' : 'them'} with the reader and import ${n == 1 ? 'it' : 'them'} into the vault.';

Future<void> tellSealedSkipped(BuildContext context, int n) => showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('restore-sealed'),
        title: const Text('Sealed files'),
        content: Text(sealedSkippedText(n)),
        actions: [TextButton(key: const Key('restore-sealed-ok'), onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );

class OtherPhonesDialog extends StatefulWidget {
  final List<BackupDevice> others;
  final bool afterRestore;
  const OtherPhonesDialog({super.key, required this.others, this.afterRestore = false});

  @override
  State<OtherPhonesDialog> createState() => _OtherPhonesDialogState();
}

class _OtherPhonesDialogState extends State<OtherPhonesDialog> {
  final Map<String, PhoneChoice> _choice = {};
  final Set<String> _erase = {};

  Widget _eraseRow(BackupDevice d) {
    final choice = _choice[d.id];
    if (choice == null || choice == PhoneChoice.keep) return const SizedBox.shrink();
    if (!d.erasable) {
      return Padding(
        padding: const EdgeInsets.only(left: 30, top: 2, bottom: 4),
        child: Text(notErasableText(d), key: Key('phone-${d.id}-not-erasable'), style: Ui.detail(color: Ui.ink3)),
      );
    }
    final on = _erase.contains(d.id);
    return InkWell(
      key: Key('phone-${d.id}-erase'),
      onTap: () => setState(() => on ? _erase.remove(d.id) : _erase.add(d.id)),
      child: Padding(
        padding: const EdgeInsets.only(left: 30, top: 2, bottom: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(on ? Icons.check_box : Icons.check_box_outline_blank, size: 20, color: on ? Ui.alert : Ui.ink2),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Also erase this app\'s data on that phone', style: Ui.body(size: 15)),
              const SizedBox(height: 2),
              Text(eraseText, style: Ui.detail()),
            ]),
          ),
        ]),
      ),
    );
  }

  bool get _complete => widget.others.every((d) => _choice.containsKey(d.id));

  Widget _option(BackupDevice d, PhoneChoice c, String title, String detail, {bool enabled = true}) {
    final selected = _choice[d.id] == c;
    return InkWell(
      key: Key('phone-${d.id}-${c.name}'),
      onTap: enabled ? () => setState(() => _choice[d.id] = c) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              size: 20,
              color: !enabled ? Ui.ink3 : (selected ? Ui.signal : Ui.ink2),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: Ui.body(size: 15, color: enabled ? Ui.ink : Ui.ink3)),
                  const SizedBox(height: 2),
                  Text(detail, style: Ui.detail(color: enabled ? Ui.ink2 : Ui.ink3)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final many = widget.others.length > 1;
    return AlertDialog(
      title: Text(many ? 'Other phones with this backup' : 'Another phone with this backup',
          style: AppFonts.ui(color: Ui.ink)),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                many
                    ? 'These phones also back up here. What should happen to each?'
                    : 'Another phone also backs up here. What should happen to it?',
                style: Ui.detail(),
              ),
              for (final d in widget.others) ...[
                const SizedBox(height: 14),
                Text('Another phone', style: Ui.body(size: 15)),
                Text(phoneDetail(d), key: Key('phone-${d.id}-detail'), style: Ui.data()),
                const SizedBox(height: 4),
                _option(d, PhoneChoice.keep, 'Keep it', keepText),
                _option(d, PhoneChoice.revokeNow, 'Revoke it now', revokeNowText),
                _option(d, PhoneChoice.revokeAfterSending, 'Revoke it after it has sent what it holds',
                    d.canRestrict ? revokeAfterText : oldServerText,
                    enabled: d.canRestrict),
                _eraseRow(d),
              ],
              if (_erase.any((id) => (_choice[id] ?? PhoneChoice.keep) != PhoneChoice.keep)) ...[
                const SizedBox(height: 14),
                Text(eraseLimitsText, key: const Key('phones-erase-limits'), style: Ui.detail(color: Ui.alert)),
                const SizedBox(height: 6),
                Text('The order can act until ${dayText(orderLastDay())}; after that day the phone ignores it.',
                    key: const Key('phones-erase-until'), style: Ui.detail()),
              ],
              const SizedBox(height: 14),
              Text(releasedText, style: Ui.detail(color: Ui.ink3)),
              const SizedBox(height: 10),
              Text(laterText, key: const Key('phones-later-text'), style: Ui.detail(color: Ui.ink3)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('phones-later'),
          onPressed: () => Navigator.pop(context),
          child: const Text('Decide later'),
        ),
        TextButton(
          key: const Key('phones-apply'),
          onPressed: _complete
              ? () => Navigator.pop(
                    context,
                    PhoneDecision(Map<String, PhoneChoice>.of(_choice), {
                      for (final id in _erase)
                        if ((_choice[id] ?? PhoneChoice.keep) != PhoneChoice.keep) id,
                    }),
                  )
              : null,
          child: const Text('Apply'),
        ),
      ],
    );
  }
}
