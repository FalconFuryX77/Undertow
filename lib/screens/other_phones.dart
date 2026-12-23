import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';

import '../sync/vault_sync.dart';
import '../navigation/vault_routes.dart';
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
  if ((d.eraseStatus == OrderStatus.ordered || d.eraseStatus == OrderStatus.delivered) && d.receiptKey == null) {
    return Tx.eraseOrderedXButThatPhone(day(o?.ordered));
  }
  switch (d.eraseStatus) {
    case OrderStatus.ordered:
      return Tx.eraseOrderedXNotReceivedYet(day(o?.ordered), day(o?.validUntil));
    case OrderStatus.delivered:
      return Tx.eraseReceivedXNoConfirmationYet(day(o?.delivered));
    case OrderStatus.confirmed:
      return Tx.eraseConfirmedOnX(day(o?.receiptDay));
    case OrderStatus.badReceipt:
      return Tx.aConfirmationCameThatDoesNot;
    case OrderStatus.cancelled:
      return Tx.eraseOrderCancelledX(day(o?.cancelled));
    case OrderStatus.none:
      if (d.isThisPhone || d.revoked != null) return null;
      // Said only where the server could pass an order on (else nothing can be).
      return d.erasable || !d.serverErases ? null : Tx.cannotBeErasedRemotely;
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

final String eraseText = Tx.theNextTimeThatPhoneReaches;

final String eraseLimitsText = Tx.theEraseHappensOnlyWhenThat;

String notErasableText(BackupDevice d) => d.serverErases
    ? Tx.thatPhoneCanNotBeErased
    : Tx.thatPhoneCanNotBeErased2;

const String keepText = 'It goes on backing up to this account. Choose this if you still have it and use it.';
final String revokeNowText = Tx.theServerRefusesItFromNow;
final String revokeAfterText = Tx.fromNowOnItCanNo;
final String oldServerText = Tx.thisBackupServerCanOnlyRevoke;

/// Released items (Stage 4c) on the other phone: what revoking does to them.
final String releasedText = Tx.ifThatPhoneKeepsSomeFiles;

final String laterText = Tx.untilYouChooseTheOtherPhones;

/// Asks what to do with each of [others] (not this phone, not revoked).
/// Nothing is chosen beforehand. Null: decide later (nothing changes).
///
/// The reader of a sealed backup (a computer, [BackupDevice.isReader]) is
/// never asked about here, whoever passes it: the choices are for phones.
/// With nothing left to ask about, nothing is shown and nothing changes.
Future<PhoneDecision?> askOtherPhones(BuildContext context, List<BackupDevice> others, {bool afterRestore = false}) async {
  final phones = [for (final d in others) if (!d.isReader) d];
  if (phones.isEmpty) return null;
  return showVaultDialog<PhoneDecision>(
    context: context,
    barrierDismissible: false,
    builder: (_) => OtherPhonesDialog(others: phones, afterRestore: afterRestore),
  );
}

/// Sealed mode, after a restore: files the restore left in the backup
/// because only the reader can open them. Said before the vault opens.
String sealedSkippedText(int n) => Tx.xXInThisBackupX(n, n == 1 ? 'file' : 'files', n == 1 ? 'is' : 'are', n == 1 ? 'it' : 'them', n == 1 ? 'it was' : 'they were', n == 1 ? 'It stays' : 'They stay', n == 1 ? 'it' : 'them', n == 1 ? 'it' : 'them', n == 1 ? 'it' : 'them');

Future<void> tellSealedSkipped(BuildContext context, int n) => showVaultDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: Key(Tx.restoreSealed),
        title: Text(Tx.sealedFiles),
        content: Text(sealedSkippedText(n)),
        actions: [TextButton(key: Key(Tx.restoreSealedOk), onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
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
      key: Key(Tx.phoneXErase(d.id)),
      onTap: () => setState(() => on ? _erase.remove(d.id) : _erase.add(d.id)),
      child: Padding(
        padding: const EdgeInsets.only(left: 30, top: 2, bottom: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(on ? Icons.check_box : Icons.check_box_outline_blank, size: 20, color: on ? Ui.alert : Ui.ink2),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(Tx.alsoEraseThisAppSData, style: Ui.body(size: 15)),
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
      title: Text(many ? Tx.otherPhonesWithThisBackup : Tx.anotherPhoneWithThisBackup,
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
                    ? Tx.thesePhonesAlsoBackUpHere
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
                Text(eraseLimitsText, key: Key(Tx.phonesEraseLimits), style: Ui.detail(color: Ui.alert)),
                const SizedBox(height: 6),
                Text('The order can act until ${dayText(orderLastDay())}; after that day the phone ignores it.',
                    key: Key(Tx.phonesEraseUntil), style: Ui.detail()),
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
