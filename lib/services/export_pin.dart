import '../vault/vault_container.dart';

/// Whether exporting files asks for the vault's PIN: a switch in Settings,
/// off at first, of each vault by itself and kept inside it.
///
/// This is the one place that decides, for every way of exporting: what
/// writes the copies (VaultProvider.exportFile, exportFiles) needs an
/// [ExportLeave], and only [leave] gives one.
///
/// Moving the whole vault out doesn't come here: it always asks.
class ExportPin {
  ExportPin._();

  static const String key = 'export.pin';

  /// A setting that can't be read asks.
  static bool asks(VaultSession s) {
    try {
      final v = s.extras[key];
      return v != null && v != false;
    } catch (_) {
      return true;
    }
  }

  /// Changing it is for whoever knows the PIN: the caller asks for it.
  static Future<void> setAsks(VaultSession s, bool on) => s.putExtra(key, on ? true : null);

  /// Leave for one export out of [s]: [typed] asks for the PIN, if this
  /// vault wants that. Null if it wasn't typed.
  static Future<ExportLeave?> leave(VaultSession s, Future<bool> Function() typed) async =>
      !asks(s) || await typed() ? ExportLeave._(s) : null;
}

/// One export out of one vault is allowed ([ExportPin.leave]).
class ExportLeave {
  final VaultSession _session;
  bool _used = false;
  ExportLeave._(this._session);

  /// Taken for the export that begins now, out of [s].
  void take(VaultSession s) {
    if (_used || !identical(s, _session)) throw StateError('no leave for this export');
    _used = true;
  }
}
