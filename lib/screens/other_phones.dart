import 'package:flutter/material.dart';

import '../sync/vault_sync.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';

/// Stage 4d: what happens to the other phones of a backup account: keep,
/// revoke now, or revoke after it has sent what it holds. Shown at the end
/// of a restore (the recovery code is still in hand there) and from the
/// Backup screen's phone rows.

String dayText(DateTime t) => '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

/// The line under a phone: when it was added, when it last sent something.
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
  return parts.join(' · ');
}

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
Future<Map<String, PhoneChoice>?> askOtherPhones(BuildContext context, List<BackupDevice> others, {bool afterRestore = false}) =>
    showDialog<Map<String, PhoneChoice>>(
      context: context,
      barrierDismissible: false,
      builder: (_) => OtherPhonesDialog(others: others, afterRestore: afterRestore),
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
          onPressed: _complete ? () => Navigator.pop(context, Map<String, PhoneChoice>.of(_choice)) : null,
          child: const Text('Apply'),
        ),
      ],
    );
  }
}
