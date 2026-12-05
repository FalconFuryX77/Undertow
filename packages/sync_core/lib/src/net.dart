import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crypto.dart';

/// A server address as the user pastes it, with the server's own public
/// key pinned in it (see docs/SYNC_DESIGN.md §7.1):
///
///     https://backup.example.org#pin=<pin>[,<backup pin>]
///
/// A pin is the SHA-256 of the server certificate's public key (its
/// SubjectPublicKeyInfo, as HPKP and `openssl` print it), in base64 or
/// base64url, padding optional. A second pin lets the operator move to a
/// new key: both are accepted. The part after `#` never leaves the phone:
/// HTTP doesn't send it.
class ServerAddress {
  /// The address without the pin.
  final Uri uri;
  final List<Uint8List> pins;
  const ServerAddress(this.uri, [this.pins = const []]);

  bool get pinned => pins.isNotEmpty;

  /// The most pins one address may carry.
  static const int maxPins = 4;

  /// Parses [text] (an address with or without a pin). Throws
  /// [FormatException] for a pin that isn't one, or a pin on an address
  /// that isn't https (there is no certificate to check there).
  static ServerAddress parse(String text) => fromUri(Uri.parse(text.trim()));

  static ServerAddress fromUri(Uri u) {
    if (!u.hasFragment || u.fragment.isEmpty) return ServerAddress(u.removeFragment());
    final f = u.fragment;
    final m = RegExp(r'^pin(?:-sha256)?=(.+)$').firstMatch(f);
    if (m == null) throw const FormatException('the part after # is not a pin (#pin=...)');
    final pins = <Uint8List>[];
    for (final p in m.group(1)!.split(',')) {
      final t = p.trim();
      if (t.isEmpty) continue;
      final b = decodePin(t);
      if (b == null) throw FormatException('not a pin: $t');
      if (!pins.any((x) => _same(x, b))) pins.add(b);
    }
    if (pins.isEmpty) throw const FormatException('the pin is empty');
    if (pins.length > maxPins) throw const FormatException('too many pins');
    if (u.scheme != 'https') throw const FormatException('a pin needs an https:// address');
    return ServerAddress(u.removeFragment(), pins);
  }

  /// A pin as written (base64 or base64url, padding optional) or null.
  static Uint8List? decodePin(String text) {
    var t = text.replaceAll('-', '+').replaceAll('_', '/');
    if (!RegExp(r'^[A-Za-z0-9+/]+=*$').hasMatch(t)) return null;
    t = t.replaceAll('=', '');
    t += '=' * ((4 - t.length % 4) % 4);
    try {
      final b = base64.decode(t);
      return b.length == 32 ? Uint8List.fromList(b) : null;
    } on FormatException {
      return null;
    }
  }

  /// A pin in the form addresses carry (base64url, no padding).
  static String encodePin(List<int> pin) => base64Url.encode(pin).replaceAll('=', '');

  /// The address as it is kept and shown, pins included.
  @override
  String toString() => pins.isEmpty ? uri.toString() : '$uri#pin=${pins.map(encodePin).join(',')}';

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Whether [spkiHash] is one of [pins].
  static bool matches(List<Uint8List> pins, List<int> spkiHash) => pins.any((p) => _same(p, spkiHash));
}

/// The server presented a certificate whose key is not one this vault was
/// given (see [ServerAddress]). Nothing was sent: the connection is closed
/// before any request. Never a "the network dropped" error: retrying would
/// keep talking to whoever answered.
class PinMismatchException implements Exception {
  final String host;
  const PinMismatchException(this.host);
  @override
  String toString() => 'PinMismatchException: the key of $host is not the one this vault was given';
}

/// Whether [e] is the server's certificate being refused: a pin that
/// doesn't match, or a certificate the phone doesn't trust (expired,
/// self-made, for another name). Not a network problem, and never retried.
bool isCertificateError(Object e) =>
    e is PinMismatchException ||
    e is CertificateException ||
    ((e is HandshakeException || e is TlsException) && e.toString().contains('CERTIFICATE_VERIFY_FAILED'));

// ── SubjectPublicKeyInfo from a certificate ──

/// SHA-256 of the SubjectPublicKeyInfo of a DER certificate: its pin.
Future<Uint8List> spkiSha256(List<int> der) async => sha256(spkiOf(der));

/// The DER SubjectPublicKeyInfo of a DER X.509 certificate. Throws
/// [FormatException] if it isn't one.
Uint8List spkiOf(List<int> der) {
  final b = der is Uint8List ? der : Uint8List.fromList(der);
  // Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signature }
  final cert = _Tlv.read(b, 0);
  if (cert.tag != 0x30) throw const FormatException('not a certificate');
  final tbs = _Tlv.read(b, cert.start);
  if (tbs.tag != 0x30) throw const FormatException('not a certificate');
  // TBSCertificate ::= SEQUENCE { [0] version OPTIONAL, serialNumber,
  //   signature, issuer, validity, subject, subjectPublicKeyInfo, ... }
  var at = tbs.start;
  var field = _Tlv.read(b, at);
  if (field.tag == 0xA0) {
    at = field.end;
    field = _Tlv.read(b, at);
  }
  // serialNumber, signature, issuer, validity, subject
  for (var i = 0; i < 5; i++) {
    at = field.end;
    field = _Tlv.read(b, at);
  }
  if (field.tag != 0x30 || field.end > tbs.end) throw const FormatException('no public key in the certificate');
  return Uint8List.sublistView(b, field.offset, field.end);
}

class _Tlv {
  final int tag;
  final int offset; // where the tag is
  final int start; // where the content is
  final int end;
  const _Tlv(this.tag, this.offset, this.start, this.end);

  static _Tlv read(Uint8List b, int at) {
    if (at + 2 > b.length) throw const FormatException('truncated DER');
    final tag = b[at];
    var len = b[at + 1];
    var p = at + 2;
    if (len & 0x80 != 0) {
      final n = len & 0x7f;
      if (n == 0 || n > 4 || p + n > b.length) throw const FormatException('bad DER length');
      len = 0;
      for (var i = 0; i < n; i++) {
        len = (len << 8) | b[p++];
      }
    }
    if (p + len > b.length) throw const FormatException('truncated DER');
    return _Tlv(tag, at, p, p + len);
  }
}

// ── A client that checks the pin before anything is sent ──

/// An [HttpClient] that only talks to a server presenting one of [pins].
///
/// The pin is checked on the TLS connection itself, before the client
/// writes a byte of any request: a server with another key never sees a
/// request, a login or a token. With pins, the certificate doesn't also
/// have to be trusted by the phone (a server may use a self-made one): the
/// pin is the stronger check. A connection that fails it throws
/// [PinMismatchException].
///
/// With [proxyHost] (Orbot's HTTP tunnel), https goes through a CONNECT
/// tunnel this client opens itself, so the pin holds through Tor too.
/// Plain http (an onion address) goes through the proxy as before; a pin
/// is refused on http addresses ([ServerAddress.fromUri]).
///
/// [context]: the trust store for an address without pins (tests).
HttpClient pinnedHttpClient({
  required List<Uint8List> pins,
  String? proxyHost,
  int? proxyPort,
  SecurityContext? context,
  Duration connectTimeout = const Duration(seconds: 30),
}) {
  final client = HttpClient(context: context);
  if (proxyHost != null) {
    // https: DIRECT, as far as HttpClient knows (the factory tunnels).
    client.findProxy = (uri) => uri.scheme == 'https' ? 'DIRECT' : 'PROXY $proxyHost:$proxyPort';
  }
  client.connectionFactory = (Uri uri, String? viaHost, int? viaPort) async {
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    if (uri.scheme != 'https') {
      // Plain http: to the proxy HttpClient chose, or straight there.
      return Socket.startConnect(viaHost ?? uri.host, viaPort ?? port);
    }
    Socket? raw;
    var cancelled = false;
    Future<Socket> open() async {
      final SecureSocket secure;
      if (proxyHost != null) {
        final tunnel = await _connectTunnel(proxyHost, proxyPort!, uri.host, port, connectTimeout);
        raw = tunnel;
        if (cancelled) {
          tunnel.destroy();
          throw const SocketException('cancelled');
        }
        secure = await SecureSocket.secure(
          tunnel,
          host: uri.host,
          context: context,
          onBadCertificate: pins.isEmpty ? null : (_) => true,
        );
      } else {
        secure = await SecureSocket.connect(
          uri.host,
          port,
          context: context,
          timeout: connectTimeout,
          onBadCertificate: pins.isEmpty ? null : (_) => true,
        );
      }
      raw = secure;
      if (pins.isNotEmpty) {
        final cert = secure.peerCertificate;
        final ok = cert != null && ServerAddress.matches(pins, await spkiSha256(cert.der));
        if (!ok) {
          secure.destroy();
          throw PinMismatchException(uri.host);
        }
      }
      return secure;
    }

    return ConnectionTask.fromSocket(open(), () {
      cancelled = true;
      raw?.destroy();
    });
  };
  return client;
}

/// Opens a CONNECT tunnel to [host]:[port] through an HTTP proxy (Orbot's
/// HTTP tunnel port). The socket returned carries the TLS handshake next.
Future<Socket> _connectTunnel(String proxyHost, int proxyPort, String host, int port, Duration timeout) async {
  final s = await Socket.connect(proxyHost, proxyPort, timeout: timeout);
  final target = host.contains(':') ? '[$host]:$port' : '$host:$port';
  s.add(ascii.encode('CONNECT $target HTTP/1.1\r\nHost: $target\r\n\r\n'));
  final buf = BytesBuilder(copy: false);
  final done = Completer<void>();
  late StreamSubscription<Uint8List> sub;
  sub = s.listen(
    (d) {
      buf.add(d);
      final all = buf.toBytes();
      if (_headerEnd(all) >= 0 && !done.isCompleted) {
        sub.pause();
        done.complete();
      } else if (all.length > 16 * 1024 && !done.isCompleted) {
        done.completeError(const SocketException('the proxy sent no answer to CONNECT'));
      }
    },
    onError: (Object e) {
      if (!done.isCompleted) done.completeError(e);
    },
    onDone: () {
      if (!done.isCompleted) done.completeError(const SocketException('the proxy closed the connection'));
    },
  );
  try {
    await done.future.timeout(timeout);
  } catch (_) {
    s.destroy();
    rethrow;
  }
  final all = buf.toBytes();
  final end = _headerEnd(all);
  final firstLine = all.indexOf(10);
  final status = latin1.decode(all.sublist(0, firstLine == -1 ? end : firstLine)).trim();
  if (!RegExp(r'^HTTP/1\.[01] 200\b').hasMatch(status) || end + 4 != all.length) {
    s.destroy();
    // The proxy is up but won't connect: Tor not ready, or no route.
    throw SocketException('the proxy refused the tunnel: $status');
  }
  return s;
}

int _headerEnd(List<int> b) {
  for (var i = 0; i + 3 < b.length; i++) {
    if (b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10) return i;
  }
  return -1;
}
