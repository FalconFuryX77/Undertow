import 'dart:async';

import 'package:flutter/material.dart';
import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/screens/cover_choices_screen.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/theme/ui.dart';

/// The skins on the real launcher, driven from outside by
/// tool/skins_test.sh. The vault's own screens can't be: the PIN pad says
/// nothing to other tools. So this entry point opens the real chooser with
/// no vault, and ends the process as a lock does: when the app is left, or
/// with the lock button here.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  CoverSettings.instance = CoverSettings(MemoryCoverStore());
  AppLifecycleListener(onHide: () => unawaited(SecurityChannelService.endProcessAfterLock()));
  runApp(MaterialApp(
    theme: Ui.theme(),
    home: const Scaffold(
      body: CoverChoicesScreen(),
      floatingActionButton: FloatingActionButton(
        tooltip: 'Lock now',
        onPressed: SecurityChannelService.endProcessAfterLock,
        child: Icon(Icons.lock_outline),
      ),
    ),
  ));
}
