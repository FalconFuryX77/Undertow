import 'package:flutter/material.dart';

import '../services/security_channel_service.dart';
import '../theme/ui.dart';

/// "This phone": what the phone itself says about the things the vault's
/// protection rests on. Read from the system when the screen opens; nothing
/// is stored, nothing goes over the network, nothing is changed.
class PhoneScreen extends StatefulWidget {
  /// Replaced in tests.
  final Future<PhoneFacts?> Function() load;
  const PhoneScreen({super.key, this.load = SecurityChannelService.phoneInfo});

  @override
  State<PhoneScreen> createState() => _PhoneScreenState();
}

class _PhoneScreenState extends State<PhoneScreen> {
  PhoneFacts? _facts;
  Object? _error;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    widget.load().then((f) {
      if (mounted) {
        setState(() {
          _facts = f;
          _loaded = true;
        });
      }
    }, onError: (Object e) {
      if (mounted) {
        setState(() {
          _error = e;
          _loaded = true;
        });
      }
    });
  }

  static String keyWhere(String level) => switch (level) {
        'strongbox' => 'StrongBox (a separate security chip)',
        'tee' => 'Secure hardware (TEE)',
        'secure' => 'Secure hardware',
        'software' => 'Software only',
        'none' => 'Not made yet',
        _ => 'Unknown',
      };

  static String keyWhy(PhoneFacts f) {
    final where = switch (f.keyLevel) {
      'strongbox' || 'tee' || 'secure' =>
        'Every PIN try runs about a second of work in this hardware, which can\'t be copied off the phone.',
      'software' => 'This phone keeps it in software only: someone with full control of the phone could copy it '
          'and try PINs faster elsewhere.',
      _ => 'Every PIN try runs about a second of work under this key.',
    };
    final String locked;
    if (!f.screenLock) {
      // With no screen lock the phone is never locked.
      locked = ' With no screen lock, nothing stops the key being used whenever the phone is on.';
    } else if (f.unlockedOnly) {
      // Set when the key is made; a key made before an update to 15 keeps
      // working while locked, and this can't be read back from the key.
      locked = ' On Android 15 and later the app makes this key so that it works only while the phone is '
          'unlocked (a key made before the phone was updated to 15 keeps working while it is locked).';
    } else {
      locked = ' On this Android version the key keeps working while the phone is locked; Android 15 and later '
          'can stop that.';
    }
    return '$where$locked';
  }

  @override
  Widget build(BuildContext context) {
    final f = _facts;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, size: 22),
          tooltip: 'Back',
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text('This phone'),
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : f == null
              ? Padding(
                  padding: const EdgeInsets.all(Ui.gutter),
                  child: Text(
                    _error == null ? 'Not available on this device.' : 'The phone did not answer: $_error',
                    style: Ui.body(color: Ui.ink2, size: 15),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.only(top: 8, bottom: 24),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 14),
                      child: Text(
                        'Read from the phone just now. Nothing here is stored or sent anywhere.',
                        style: Ui.detail(color: Ui.ink3),
                      ),
                    ),
                    UiGroup(label: 'Locking', children: [
                      UiRow(
                        key: const Key('phone-screen-lock'),
                        title: f.screenLock ? 'Screen lock: set' : 'Screen lock: none',
                        detail: f.screenLock
                            ? "The phone's own lock keeps people out of the phone, and its storage encryption depends on it."
                            : "Without a PIN, pattern or password on the phone, anyone holding it can use it, and the phone's "
                                'storage encryption protects nothing.',
                        chevron: false,
                      ),
                      UiRow(
                        key: const Key('phone-key-level'),
                        title: 'Vault key: ${keyWhere(f.keyLevel)}',
                        detail: keyWhy(f),
                        chevron: false,
                      ),
                    ]),
                    UiGroup(label: 'Apps that can see what you type', children: [
                      UiRow(
                        key: const Key('phone-accessibility'),
                        title: f.accessibility.isEmpty
                            ? 'Accessibility services: none'
                            : 'Accessibility services: ${f.accessibility.join(', ')}',
                        detail: f.accessibility.isEmpty
                            ? 'No app has permission to read the screen or act on it for you.'
                            : 'These apps can read what is on the screen and tap for you, in the vault too. Switch off '
                                'any you do not recognise (Settings, Accessibility).',
                        chevron: false,
                      ),
                      UiRow(
                        key: const Key('phone-keyboard'),
                        title: 'Keyboard: ${f.keyboard ?? 'unknown'}'
                            '${f.keyboardIsSystem == null ? '' : (f.keyboardIsSystem! ? ' (came with the phone)' : ' (installed separately)')}',
                        detail: f.keyboardIsSystem == false
                            ? 'A keyboard app sees everything typed with it. PINs use the vault\'s own keypad, but notes and '
                                'names in the vault are typed with this keyboard.'
                            : 'A keyboard app sees everything typed with it. PINs use the vault\'s own keypad; notes and '
                                'names are typed with this keyboard.',
                        chevron: false,
                      ),
                    ]),
                    UiGroup(label: 'Updates', children: [
                      UiRow(
                        key: const Key('phone-android'),
                        title: 'Android ${f.release} · security patch ${f.patch.isEmpty ? 'unknown' : f.patch}',
                        detail: 'Old security patches leave known holes open that tools for breaking into phones use. '
                            'Install updates when the phone offers them.',
                        chevron: false,
                      ),
                    ]),
                  ],
                ),
    );
  }
}
