import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The vault's own clipboard.
///
/// **Copy** and **Cut** inside the vault put the text here: in this app's
/// memory and nowhere else. The phone's clipboard, which the keyboard and
/// whichever app is in front can read, never sees it. It is dropped when
/// the vault locks.
///
/// **Paste** takes from here when there is something; the phone's clipboard
/// is offered beside it ("Paste from phone"), so text written elsewhere can
/// come in. Pasting never clears the phone's clipboard: what is on it is
/// the user's.
///
/// **Copy to phone** is the one deliberate way out. Android lets an app
/// mark a clip as *sensitive*: keyboards then leave it out of their
/// clipboard history, and the system's "copied" preview hides it. Text sent
/// out is marked that way, and removed from the phone's clipboard a minute
/// later or when the vault locks, whichever comes first.
///
/// Vault text fields use [vaultContextMenu], which works through here and
/// drops the menu items that would hand the text to another app (Share,
/// web search, look up).
class VaultClipboard {
  static const MethodChannel _channel = MethodChannel('com.example.secretvault/security');
  static const Duration clearAfter = Duration(minutes: 1);
  static const String copyToPhoneLabel = 'Copy to phone';
  static const String pasteFromPhoneLabel = 'Paste from phone';
  static Timer? _timer;
  static String? _held;

  /// What was last copied inside the vault, or null.
  static String? get held => _held;

  /// Keeps [text] for pasting inside the vault. Nothing leaves the app.
  static void copy(String text) {
    if (text.isEmpty) return;
    _held = text;
  }

  /// Puts [text] on the phone's clipboard as a sensitive clip and schedules
  /// its removal. Only ever called from an explicit "Copy to phone".
  static Future<void> copyToPhone(String text) async {
    if (text.isEmpty) return;
    try {
      await _channel.invokeMethod('copySensitive', {'text': text});
    } on MissingPluginException {
      await Clipboard.setData(ClipboardData(text: text));
    }
    _timer?.cancel();
    _timer = Timer(clearAfter, _clearPhone);
  }

  /// Forgets what the vault's clipboard holds, and removes a clip that was
  /// sent to the phone's clipboard (if one was since the last clear). A clip
  /// that came from anywhere else is left alone. Called on lock.
  static Future<void> clear() async {
    _held = null;
    await _clearPhone();
  }

  static Future<void> _clearPhone() async {
    _timer?.cancel();
    _timer = null;
    try {
      await _channel.invokeMethod('clearSensitive');
    } on MissingPluginException {
      // Not Android: nothing marked, nothing tracked.
    }
  }
}

/// The text selection menu for vault text. Copy and Cut go to the vault's
/// clipboard, Paste comes from it, and the phone's clipboard is reachable
/// only through the two items that name it. Nothing else that sends the
/// text to another app.
Widget vaultContextMenu(BuildContext context, EditableTextState state) {
  final value = state.textEditingValue;
  final selection = value.selection;
  final selected = selection.isValid ? selection.textInside(value.text) : '';
  final held = VaultClipboard.held;
  final canEdit = !state.widget.readOnly && selection.isValid;
  final items = <ContextMenuButtonItem>[];
  ContextMenuButtonItem? phonePaste;
  ContextMenuButtonItem? selectAll;
  for (final item in state.contextMenuButtonItems) {
    switch (item.type) {
      case ContextMenuButtonType.copy:
        items.add(ContextMenuButtonItem(
          type: ContextMenuButtonType.copy,
          onPressed: () {
            VaultClipboard.copy(selected);
            state.hideToolbar();
          },
        ));
      case ContextMenuButtonType.cut:
        items.add(ContextMenuButtonItem(
          type: ContextMenuButtonType.cut,
          onPressed: () {
            VaultClipboard.copy(selected);
            state.userUpdateTextEditingValue(
              value.replaced(selection, '').copyWith(selection: TextSelection.collapsed(offset: selection.start)),
              SelectionChangedCause.toolbar,
            );
            state.hideToolbar();
          },
        ));
      case ContextMenuButtonType.paste:
        phonePaste = item;
      case ContextMenuButtonType.selectAll:
        selectAll = item;
      default:
        // Share, look up, web search, live text, custom: they hand the text
        // (or the field) to something outside the vault.
        break;
    }
  }
  final vaultPaste = held != null && canEdit;
  if (vaultPaste) {
    items.add(ContextMenuButtonItem(
      type: ContextMenuButtonType.paste,
      onPressed: () {
        state.userUpdateTextEditingValue(
          value.replaced(selection, held).copyWith(
                selection: TextSelection.collapsed(offset: selection.start + held.length),
              ),
          SelectionChangedCause.toolbar,
        );
        state.hideToolbar();
      },
    ));
  }
  if (phonePaste != null) {
    // With nothing in the vault's clipboard this is the only Paste, and
    // keeps its ordinary name.
    items.add(vaultPaste
        ? ContextMenuButtonItem(label: VaultClipboard.pasteFromPhoneLabel, onPressed: phonePaste.onPressed)
        : phonePaste);
  }
  if (selectAll != null) items.add(selectAll);
  if (selected.isNotEmpty) {
    items.add(ContextMenuButtonItem(
      label: VaultClipboard.copyToPhoneLabel,
      onPressed: () {
        unawaited(VaultClipboard.copyToPhone(selected));
        state.hideToolbar();
      },
    ));
  }
  return AdaptiveTextSelectionToolbar.buttonItems(anchors: state.contextMenuAnchors, buttonItems: items);
}

/// Selectable, read-only vault text (the text and document viewers). Like
/// [vaultContextMenu]: Copy goes to the vault's clipboard, "Copy to phone"
/// is the deliberate way out, and nothing else in the menu hands the text
/// to another app. A plain [SelectionArea] would copy to the ordinary
/// clipboard, which a lock never clears, and offer Share.
class VaultSelectionArea extends StatefulWidget {
  final Widget child;
  const VaultSelectionArea({super.key, required this.child});

  @override
  State<VaultSelectionArea> createState() => _VaultSelectionAreaState();
}

class _VaultSelectionAreaState extends State<VaultSelectionArea> {
  String _selected = '';

  @override
  Widget build(BuildContext context) {
    return SelectionArea(
      onSelectionChanged: (c) => _selected = c?.plainText ?? '',
      contextMenuBuilder: (context, region) {
        final text = _selected;
        final items = <ContextMenuButtonItem>[];
        for (final item in region.contextMenuButtonItems) {
          switch (item.type) {
            case ContextMenuButtonType.copy:
              items.add(ContextMenuButtonItem(
                type: ContextMenuButtonType.copy,
                onPressed: () {
                  VaultClipboard.copy(text);
                  region.hideToolbar();
                },
              ));
            case ContextMenuButtonType.selectAll:
              items.add(item);
            default:
              break;
          }
        }
        if (text.isNotEmpty) {
          items.add(ContextMenuButtonItem(
            label: VaultClipboard.copyToPhoneLabel,
            onPressed: () {
              unawaited(VaultClipboard.copyToPhone(text));
              region.hideToolbar();
            },
          ));
        }
        return AdaptiveTextSelectionToolbar.buttonItems(
          anchors: region.contextMenuAnchors,
          buttonItems: items,
        );
      },
      child: widget.child,
    );
  }
}
