import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/vault_item.dart';
import '../navigation/vault_routes.dart';
import '../providers/vault_provider.dart';
import '../recorder/overwrite.dart';
import '../sync/sealed_mode.dart';
import '../sync/vault_sync.dart';
import '../util/format.dart';
import '../theme/app_fonts.dart';
import '../vault/crypto_primitives.dart';
import '../viewers/document_view.dart';
import '../viewers/file_kind.dart';
import '../viewers/image_view.dart';
import '../viewers/office_view.dart';
import '../viewers/media_player_view.dart';
import '../viewers/pdf_view.dart';
import '../viewers/text_file_view.dart';
import '../services/vault_service.dart';
import 'export_dialog.dart';
import 'fetch_dialog.dart';
import 'save_sound_dialog.dart';
import '../theme/ui.dart';

/// Opens a vault file inside the app: no other app is ever involved, and
/// nothing decrypted is written to storage.
///
/// * images, Word documents and text are decrypted into memory;
/// * video and audio play from a private in-memory stream, so they don't
///   need to fit in memory and start immediately;
/// * PDFs are drawn by an isolated process that can't reach the vault.
class FileViewerScreen extends StatefulWidget {
  final VaultItem item;

  const FileViewerScreen({super.key, required this.item});

  @override
  State<FileViewerScreen> createState() => _FileViewerScreenState();
}

class _FileViewerScreenState extends State<FileViewerScreen> {
  Uint8List? _decryptedBytes;
  bool _isLoading = true;
  String? _errorMessage;
  late VaultItem _currentItem;
  late final ViewerKind _kind;

  bool get _streams => _kind == ViewerKind.video || _kind == ViewerKind.audio;

  /// Bumped after a fetch, so the player opens the full size afresh.
  int _generation = 0;

  bool get _released => context.read<VaultProvider>().isReleased(_currentItem);

  Future<void> _fetch() async {
    if (!await fetchFullSize(context, _currentItem) || !mounted) return;
    setState(() {
      _generation++;
      if (!_streams) {
        _isLoading = true;
        _errorMessage = null;
      }
    });
    if (!_streams) await _loadBytes();
  }

  @override
  void initState() {
    super.initState();
    _currentItem = widget.item;
    _kind = viewerKindFor(_currentItem.title, _currentItem.mimeType);
    if (_streams) {
      _isLoading = false;
    } else {
      _loadBytes();
    }
  }

  @override
  void dispose() {
    final bytes = _decryptedBytes;
    if (bytes != null) {
      // The decoded picture lives in Flutter's image cache, not in [bytes].
      if (_kind == ViewerKind.image) MemoryImage(bytes).evict();
      // Best effort: Dart may have made copies, but this one is cleared.
      bytes.fillRange(0, bytes.length, 0);
      _decryptedBytes = null;
    }
    super.dispose();
  }

  Future<void> _loadBytes() async {
    try {
      final bytes = await context.read<VaultProvider>().readDecryptedBytes(_currentItem);
      if (mounted) {
        setState(() {
          _decryptedBytes = bytes;
          _isLoading = false;
        });
      }
    } on PreviewTooLargeException catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage =
              'This file is ${formatBytes(e.bytes)}, too large to open '
              'in memory on this phone.';
          _isLoading = false;
        });
      }
    } on TamperedDataException {
      if (mounted) {
        setState(() {
          _errorMessage =
              'This file failed its integrity check: it was modified or damaged '
              'on disk, so it will not be shown.';
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = 'Could not open this file: $e';
          _isLoading = false;
        });
      }
    }
  }

  Future<void> _exportFile() async {
    // An export is of the full size: fetched first.
    if (_released) {
      if (!await _askFetchFirst(Tx.exportNeedsTheFullSizeWhich) || !mounted) return;
      await _fetch();
      if (!mounted || _released) return;
    }
    await exportWithConfirmation(context, _currentItem);
  }

  Future<void> _saveSound() async {
    if (_released) {
      final s = context.read<VaultService>().session;
      if (s != null && SealedSettings.isSealedItem(s, _currentItem.id)) {
        // Nothing here can read it, or fetch it.
        sayInVault(
          context,
          SnackBar(duration: const Duration(seconds: 8), content: Text(VaultSync.sealedFetchMessage)),
        );
        return;
      }
      if (!await _askFetchFirst(Tx.soundNeedsTheFullSize) || !mounted) return;
      await _fetch();
      if (!mounted || _released) return;
    }
    await saveOnlyTheAudio(context, _currentItem);
  }

  Future<bool> _askFetchFirst(String why) async =>
      await showVaultDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('fetch-first'),
          content: Text(why, style: AppFonts.ui(color: Ui.ink2, fontSize: 13, height: 1.4)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(key: const Key('fetch-first-ok'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Fetch')),
          ],
        ),
      ) ==
      true;

  Future<void> _renameFile() async {
    final controller = TextEditingController(text: _currentItem.title);
    final newName = await showVaultDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'Rename',
          style: AppFonts.ui(
            color: Ui.ink,
            fontWeight: FontWeight.w500,
          ),
        ),
        content: TextField(
          enableIMEPersonalizedLearning: false, // keep vault text out of keyboard learning
          controller: controller,
          autofocus: true,
          style: AppFonts.ui(color: Ui.ink),
          decoration: InputDecoration(
            filled: true,
            fillColor: Ui.raised,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(
              'Cancel',
              style: AppFonts.ui(color: Ui.ink2),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Ui.signal,
              foregroundColor: Ui.canvas,
            ),
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: Text(
              'Rename',
              style: AppFonts.ui(fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );

    if (!mounted) return;
    if (newName != null &&
        newName.isNotEmpty &&
        newName != _currentItem.title) {
      await context.read<VaultProvider>().renameItem(_currentItem, newName);
      if (mounted) {
        setState(() {
          _currentItem = _currentItem.copyWith(title: newName);
        });
      }
    }
  }

  Future<void> _deleteAndExit() async {
    if (!await confirmShred(context, _currentItem.title, releasedOnly: _released) || !mounted) return;
    await context.read<VaultProvider>().deleteItem(_currentItem);
    if (mounted) popVaultRoute(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, size: 22),
          tooltip: 'Back',
          onPressed: () => Navigator.maybePop(context),
        ),
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_currentItem.title, style: Ui.body(), maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 2),
            // The narrow title bar holds the actions too: keep it to one line.
            Text(
              '${formatBytes(_currentItem.fileSizeBytes)} · no screenshots',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Ui.data(size: 11),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.drive_file_rename_outline_rounded, size: 21),
            tooltip: 'Rename',
            onPressed: _renameFile,
          ),
          IconButton(
            icon: const Icon(Icons.file_download_outlined, size: 21),
            tooltip: 'Export',
            onPressed: _exportFile,
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline_rounded, size: 21),
            tooltip: Tx.shred,
            onPressed: _deleteAndExit,
          ),
          if (_kind == ViewerKind.video)
            PopupMenuButton<void>(
              key: const Key('viewer-more'),
              icon: const Icon(Icons.more_horiz_rounded, size: 21),
              tooltip: 'More',
              itemBuilder: (_) => [
                PopupMenuItem(key: const Key('save-sound'), onTap: _saveSound, child: Text(Tx.saveOnlyTheAudio)),
              ],
            ),
          const SizedBox(width: 4),
        ],
      ),
      // Keep pages and controls above the system navigation bar (the app
      // draws edge to edge on recent Android versions).
      body: SafeArea(
        top: false,
        child: Column(children: [
          if (_released) _releasedBanner(),
          Expanded(child: _body()),
        ]),
      ),
    );
  }

  Widget _body() {
    final s = context.read<VaultService>().session;
    // (A sealed item can't be fetched here, only read on the computer.)
    if (context.read<VaultProvider>().nothingHere(_currentItem) && !(s != null && SealedSettings.isSealedItem(s, _currentItem.id))) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            fetchFirst(_currentItem),
            key: const Key('nothing-here'),
            style: AppFonts.ui(color: Ui.ink2),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator(color: Ui.signal));
    }
    if (_errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _errorMessage!,
            style: AppFonts.ui(color: Ui.alert),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    if (_streams) {
      return MediaPlayerView(key: ValueKey(_generation), item: _currentItem, isVideo: _kind == ViewerKind.video);
    }
    final bytes = _decryptedBytes;
    if (bytes == null || bytes.isEmpty) {
      return Center(
        child: Text('This file is empty.', style: AppFonts.ui(color: Ui.ink2)),
      );
    }
    switch (_kind) {
      case ViewerKind.image:
        return _buildImageViewer(bytes);
      case ViewerKind.pdf:
        return PdfView(bytes: bytes);
      case ViewerKind.word:
        return DocumentView(bytes: bytes);
      case ViewerKind.office:
        return OfficeView(title: _currentItem.title, bytes: bytes);
      case ViewerKind.text:
      case ViewerKind.other:
        // Unknown types that turn out to be text open as text too.
        final text = bytes.length <= 8 * 1024 * 1024 ? TextFileView.decode(bytes) : null;
        if (text != null) {
          return TextFileView(
            item: _currentItem,
            text: text,
            onSaved: (item) => setState(() => _currentItem = item),
          );
        }
        return _noPreview(bytes);
      case ViewerKind.video:
      case ViewerKind.audio:
        return const SizedBox.shrink(); // handled above
    }
  }

  /// A quiet line above a released item: what is shown is the smaller
  /// copy, and the full size can be fetched.
  Widget _releasedBanner() {
    final s = context.read<VaultService>().session;
    final there = context.read<VaultProvider>().gaveWay(_currentItem);
    return Container(
      key: const Key('released-banner'),
      color: Ui.surface,
      padding: const EdgeInsets.fromLTRB(Ui.gutter, 6, 8, 6),
      child: Row(children: [
        switch (there) {
          null => const Icon(Icons.cloud_done_outlined, size: 18, color: Ui.ink3),
          There(failed: null) => const Icon(Icons.cloud_outlined, size: 18, color: Ui.ink3),
          _ => const Icon(Icons.cloud_off_outlined, size: 18, color: Ui.alert),
        },
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            there != null
                ? [if (!context.read<VaultProvider>().nothingHere(_currentItem)) Tx.thereSmallCopy, whereItIs(there)].join(' ')
                : s == null
                    ? Tx.fullSizeIsInTheBackup2
                    : fetchPrompt(s),
            key: const Key('released-text'),
            style: Ui.detail(color: there?.failed == null ? Ui.ink2 : Ui.alert),
          ),
        ),
        TextButton(
          key: const Key('fetch-full'),
          onPressed: _fetch,
          child: Text(s == null ? 'Fetch full size' : fetchActionLabel(s)),
        ),
      ]),
    );
  }

  // ─── Image Viewer (Pinch-to-zoom & Rotate) ──────────────────────
  Widget _buildImageViewer(Uint8List bytes) => VaultImageView(bytes: bytes);

  Widget _noPreview(Uint8List bytes) {
    final ext = extensionOf(_currentItem.title);
    final why = switch (ext) {
      'xls' || 'ppt' => "Older Excel and PowerPoint files (.xls, .ppt) can't be shown yet. "
          'Saved as .xlsx or .pptx, they can.',
      _ => 'There is no viewer for this kind of file yet.',
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insert_drive_file_outlined, size: 56, color: Ui.signal.withValues(alpha: 0.8)),
            const SizedBox(height: 16),
            Text(
              _currentItem.title,
              textAlign: TextAlign.center,
              style: AppFonts.ui(fontSize: 16, fontWeight: FontWeight.w500, color: Ui.ink),
            ),
            const SizedBox(height: 6),
            Text(
              Tx.xStoredEncrypted(formatBytes(bytes.length)),
              style: AppFonts.ui(fontSize: 12, color: Ui.ink2),
            ),
            const SizedBox(height: 16),
            Text(
              why,
              key: const Key('no-preview'),
              textAlign: TextAlign.center,
              style: AppFonts.ui(fontSize: 13, color: Ui.ink2),
            ),
          ],
        ),
      ),
    );
  }
}
