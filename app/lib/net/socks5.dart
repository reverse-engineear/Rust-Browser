// Minimal SOCKS5 client transport for the live page loader.
//
// Supports `socks5://`, `socks5h://` and generic `socks://` proxy URLs with
// optional `user:pass@` credentials. The handshake implements RFC 1928
// (greeting, optional RFC 1929 username/password authentication, CONNECT) and
// returns a connected [Socks5Tunnel] wrapping the raw TCP socket.
//
// The target hostname is sent as a domain name (ATYP 0x03) unless it is an
// IPv4/IPv6 literal, so DNS resolution happens at the proxy for both
// `socks5` and `socks5h` URLs. TLS upgrades over the tunnel are performed by
// the HTTP client using `SecureSocket.secure`.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Error raised for malformed SOCKS5 proxy URLs or failed SOCKS5 handshakes.
class Socks5Exception implements IOException {
  final String message;
  final int? replyCode;

  const Socks5Exception(this.message, {this.replyCode});

  @override
  String toString() => 'Socks5Exception: $message';
}

/// Parsed SOCKS5 proxy endpoint.
class Socks5Endpoint {
  final String host;
  final int port;
  final String? username;
  final String? password;
  final String scheme;

  const Socks5Endpoint({
    required this.host,
    required this.port,
    this.username,
    this.password,
    this.scheme = 'socks5',
  });

  bool get hasCredentials => username != null;

  /// Whether the URL used the `socks5h` scheme (remote DNS hint).
  bool get remoteDns => scheme == 'socks5h';

  String get authority {
    if (host.contains(':') && !host.startsWith('[')) {
      return '[$host]:$port';
    }
    return '$host:$port';
  }

  String get key =>
      '$scheme://${username ?? ''}:${password ?? ''}@$host:$port';

  @override
  String toString() => 'Socks5Endpoint($scheme://$authority)';
}

String _decodeComponent(String value) {
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    return value;
  }
}

/// Parses a `socks5://[user:pass@]host:port` / `socks5h://...` /
/// `socks://...` proxy URL. Returns `null` for malformed input or
/// non-SOCKS5 schemes. Never throws.
Socks5Endpoint? parseSocks5Endpoint(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.contains(RegExp(r'\s'))) return null;
  try {
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'socks5' && scheme != 'socks5h' && scheme != 'socks') {
      return null;
    }
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return null;
    final port = uri.hasPort ? uri.port : 1080;
    if (port <= 0 || port > 65535) return null;
    String? username;
    String? password;
    if (uri.userInfo.isNotEmpty) {
      final info = uri.userInfo;
      final colon = info.indexOf(':');
      if (colon >= 0) {
        username = _decodeComponent(info.substring(0, colon));
        password = _decodeComponent(info.substring(colon + 1));
      } else {
        username = _decodeComponent(info);
        password = '';
      }
      if (username.isEmpty) username = null;
    }
    return Socks5Endpoint(
      host: host,
      port: port,
      username: username,
      password: password,
      scheme: scheme == 'socks' ? 'socks5' : scheme,
    );
  } catch (_) {
    return null;
  }
}

/// Convenience alias for [parseSocks5Endpoint].
Socks5Endpoint? parseSocks5ProxyUrl(String? raw) =>
    parseSocks5Endpoint(raw);

/// Buffered asynchronous reader for a connected [Socket]. Once attached it
/// owns the socket's single subscription; [subscription] is exposed so TLS
/// upgrades can hand the raw socket (and subscription) to
/// `SecureSocket.secure`.
class BufferedSocketReader {
  final Socket socket;
  final Queue<Uint8List> _chunks = Queue<Uint8List>();
  int _headOffset = 0;
  int _buffered = 0;
  bool _done = false;
  Object? _error;
  StackTrace? _errorStack;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();
  late final StreamSubscription<Uint8List> subscription;
  bool detached = false;

  BufferedSocketReader(this.socket) {
    subscription = socket.listen(
      _onData,
      onError: (Object error, StackTrace stackTrace) {
        _error = error;
        _errorStack = stackTrace;
        _wakeAll();
      },
      onDone: () {
        _done = true;
        _wakeAll();
      },
      cancelOnError: false,
    );
  }

  /// Number of bytes already read from the socket but not yet consumed.
  int get bufferedBytes => _buffered;

  /// Whether the remote side closed the stream.
  bool get isDone => _done;

  /// Detaches this reader from the socket without cancelling the underlying
  /// subscription (used right before handing the socket to TLS).
  void detach() {
    detached = true;
    _wakeAll();
  }

  void _onData(Uint8List data) {
    if (data.isEmpty) return;
    _chunks.add(data);
    _buffered += data.length;
    _wakeAll();
  }

  void _wakeAll() {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeFirst();
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<void> _waitForData(Duration timeout) {
    if (_buffered > 0 || _done || _error != null) return Future.value();
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future.timeout(timeout, onTimeout: () {
      _waiters.remove(completer);
      throw TimeoutException(
        'Timed out after ${timeout.inMilliseconds}ms waiting for socket data',
        timeout,
      );
    });
  }

  Never _throwClosed() {
    final error = _error;
    if (error != null) {
      Error.throwWithStackTrace(
        Socks5Exception('Socket error while reading: $error'),
        _errorStack ?? StackTrace.current,
      );
    }
    throw const Socks5Exception('Connection closed unexpectedly');
  }

  /// Reads exactly [count] bytes.
  Future<Uint8List> readExact(int count, Duration timeout) async {
    if (count < 0) throw ArgumentError.value(count, 'count');
    final out = Uint8List(count);
    var offset = 0;
    final deadline = DateTime.now().add(timeout);
    while (offset < count) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException(
          'Timed out after ${timeout.inMilliseconds}ms waiting for socket data',
          timeout,
        );
      }
      await _waitForData(remaining);
      if (_buffered == 0) {
        if (_done || _error != null) _throwClosed();
        continue;
      }
      final chunk = _chunks.first;
      final available = chunk.length - _headOffset;
      final take = available < (count - offset) ? available : count - offset;
      out.setRange(offset, offset + take, chunk, _headOffset);
      offset += take;
      _headOffset += take;
      _buffered -= take;
      if (_headOffset >= chunk.length) {
        _chunks.removeFirst();
        _headOffset = 0;
      }
    }
    return out;
  }

  /// Reads a single byte.
  Future<int> readByte(Duration timeout) async {
    final data = await readExact(1, timeout);
    return data[0];
  }

  /// Reads until [terminator] is found, returning bytes before it (excluding
  /// the terminator). Fails when more than [maxBytes] are read.
  Future<Uint8List> readUntil(
    List<int> terminator, {
    int maxBytes = 64 * 1024,
    required Duration timeout,
  }) async {
    if (terminator.isEmpty) throw ArgumentError('empty terminator');
    final out = BytesBuilder(copy: false);
    final matched = <int>[];
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException(
          'Timed out after ${timeout.inMilliseconds}ms waiting for socket data',
          timeout,
        );
      }
      final byte = await readByte(remaining);
      out.addByte(byte);
      matched.add(byte);
      if (matched.length > terminator.length) {
        matched.removeAt(0);
      }
      if (matched.length == terminator.length) {
        var isMatch = true;
        for (var i = 0; i < terminator.length; i++) {
          if (matched[i] != terminator[i]) {
            isMatch = false;
            break;
          }
        }
        if (isMatch) {
          final all = out.takeBytes();
          return Uint8List.sublistView(
              all, 0, all.length - terminator.length);
        }
      }
      if (out.length > maxBytes) {
        throw Socks5Exception(
            'Control/data line exceeds $maxBytes bytes');
      }
    }
  }

  /// Returns the next available chunk of bytes, or `null` on EOF.
  Future<Uint8List?> readChunk(Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException(
          'Timed out after ${timeout.inMilliseconds}ms waiting for socket data',
          timeout,
        );
      }
      await _waitForData(remaining);
      if (_buffered == 0) {
        if (_done) return null;
        if (_error != null) _throwClosed();
        continue;
      }
      final chunk = _chunks.removeFirst();
      final result = _headOffset == 0
          ? chunk
          : Uint8List.sublistView(chunk, _headOffset);
      _headOffset = 0;
      _buffered -= result.length;
      return result;
    }
  }

  Future<void> cancel() async {
    if (detached) return;
    try {
      await subscription.cancel();
    } catch (_) {}
  }
}

/// Connected SOCKS5 tunnel to a target host.
class Socks5Tunnel {
  final Socket socket;
  final BufferedSocketReader reader;
  final String targetHost;
  final int targetPort;
  final Socks5Endpoint proxy;

  Socks5Tunnel({
    required this.socket,
    required this.reader,
    required this.targetHost,
    required this.targetPort,
    required this.proxy,
  });

  /// Closes and destroys the tunnel socket.
  void close() {
    try {
      reader.detach();
    } catch (_) {}
    try {
      socket.destroy();
    } catch (_) {}
  }
}

/// SOCKS5 client implementing the RFC 1928 CONNECT handshake.
class Socks5Client {
  const Socks5Client();

  /// Connects to [proxy], authenticates when credentials are configured,
  /// issues CONNECT for `targetHost:targetPort`, and returns the established
  /// tunnel.
  ///
  /// Throws [TimeoutException] when [timeout] expires, [SocketException] when
  /// the proxy cannot be reached, and [Socks5Exception] for protocol or
  /// authentication failures.
  Future<Socks5Tunnel> connect({
    required Socks5Endpoint proxy,
    required String targetHost,
    required int targetPort,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (targetHost.trim().isEmpty) {
      throw const Socks5Exception('Empty SOCKS5 target host');
    }
    if (targetPort <= 0 || targetPort > 65535) {
      throw Socks5Exception('Invalid SOCKS5 target port: $targetPort');
    }
    final stopwatch = Stopwatch()..start();
    Duration remaining() {
      final left = timeout - stopwatch.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException(
          'SOCKS5 handshake timed out after ${timeout.inMilliseconds}ms for '
          '$targetHost:$targetPort via ${proxy.authority}',
          timeout,
        );
      }
      return left;
    }

    Socket? socket;
    BufferedSocketReader? reader;
    try {
      socket = await Socket.connect(proxy.host, proxy.port, timeout: timeout);
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      reader = BufferedSocketReader(socket);

      // Greeting.
      final methods = <int>[0x00];
      if (proxy.hasCredentials) methods.add(0x02);
      await _write(socket, <int>[0x05, methods.length, ...methods],
          remaining());
      final greeting = await reader.readExact(2, remaining());
      if (greeting[0] != 0x05) {
        throw Socks5Exception(
            'Invalid SOCKS5 version in proxy greeting: ${greeting[0]}');
      }
      final selected = greeting[1];
      if (selected == 0xFF) {
        throw const Socks5Exception(
            'SOCKS5 proxy rejected all offered authentication methods');
      }
      if (selected == 0x02) {
        if (!proxy.hasCredentials) {
          throw const Socks5Exception(
              'SOCKS5 proxy requires username/password authentication');
        }
        await _authenticate(socket, reader, proxy, remaining);
      } else if (selected != 0x00) {
        throw Socks5Exception(
            'SOCKS5 proxy selected unsupported auth method 0x'
            '${selected.toRadixString(16).padLeft(2, '0')}');
      }

      // CONNECT request.
      final address = _encodeAddress(targetHost);
      final request = <int>[
        0x05,
        0x01, // CONNECT
        0x00,
        address.$1,
        ...address.$2,
        (targetPort >> 8) & 0xFF,
        targetPort & 0xFF,
      ];
      await _write(socket, request, remaining());

      // Reply.
      final head = await reader.readExact(4, remaining());
      if (head[0] != 0x05) {
        throw Socks5Exception(
            'Invalid SOCKS5 version in CONNECT reply: ${head[0]}');
      }
      final reply = head[1];
      final atyp = head[3];
      if (reply != 0x00) {
        throw Socks5Exception(
          'SOCKS5 CONNECT to $targetHost:$targetPort failed: '
          '${_replyMessage(reply)} (code $reply)',
          replyCode: reply,
        );
      }
      // Consume the bound address and port from the reply.
      switch (atyp) {
        case 0x01:
          await reader.readExact(4 + 2, remaining());
          break;
        case 0x04:
          await reader.readExact(16 + 2, remaining());
          break;
        case 0x03:
          final len = await reader.readByte(remaining());
          await reader.readExact(len + 2, remaining());
          break;
        default:
          throw Socks5Exception(
              'SOCKS5 CONNECT reply has unsupported address type $atyp');
      }
      return Socks5Tunnel(
        socket: socket,
        reader: reader,
        targetHost: targetHost,
        targetPort: targetPort,
        proxy: proxy,
      );
    } on TimeoutException {
      _dispose(socket, reader);
      throw TimeoutException(
        'SOCKS5 handshake timed out after ${timeout.inMilliseconds}ms for '
        '$targetHost:$targetPort via ${proxy.authority}',
        timeout,
      );
    } catch (_) {
      _dispose(socket, reader);
      rethrow;
    }
  }

  /// Convenience variant accepting a raw proxy URL string.
  Future<Socks5Tunnel> connectViaUrl(
    String proxyUrl, {
    required String targetHost,
    required int targetPort,
    Duration timeout = const Duration(seconds: 15),
  }) {
    final endpoint = parseSocks5Endpoint(proxyUrl);
    if (endpoint == null) {
      throw Socks5Exception('Invalid SOCKS5 proxy URL: $proxyUrl');
    }
    return connect(
      proxy: endpoint,
      targetHost: targetHost,
      targetPort: targetPort,
      timeout: timeout,
    );
  }

  Future<void> _authenticate(
    Socket socket,
    BufferedSocketReader reader,
    Socks5Endpoint proxy,
    Duration Function() remaining,
  ) async {
    final user = utf8.encode(proxy.username ?? '');
    final pass = utf8.encode(proxy.password ?? '');
    if (user.isEmpty || user.length > 255 || pass.length > 255) {
      throw const Socks5Exception(
          'SOCKS5 username/password must be 1..255 bytes');
    }
    await _write(
      socket,
      <int>[0x01, user.length, ...user, pass.length, ...pass],
      remaining(),
    );
    final reply = await reader.readExact(2, remaining());
    if (reply[0] != 0x01) {
      throw Socks5Exception(
          'Invalid SOCKS5 auth subnegotiation version: ${reply[0]}');
    }
    if (reply[1] != 0x00) {
      throw const Socks5Exception('SOCKS5 username/password rejected');
    }
  }

  Future<void> _write(
      Socket socket, List<int> data, Duration timeout) async {
    try {
      socket.add(data);
      await socket.flush().timeout(timeout);
    } on TimeoutException {
      rethrow;
    } on SocketException {
      rethrow;
    } catch (error) {
      throw Socks5Exception('Failed writing to SOCKS5 proxy: $error');
    }
  }

  void _dispose(Socket? socket, BufferedSocketReader? reader) {
    try {
      reader?.subscription.cancel();
    } catch (_) {}
    try {
      socket?.destroy();
    } catch (_) {}
  }

  static (int, List<int>) _encodeAddress(String host) {
    var value = host.trim();
    if (value.startsWith('[') && value.endsWith(']')) {
      value = value.substring(1, value.length - 1);
    }
    final parsed = InternetAddress.tryParse(value);
    if (parsed != null) {
      final raw = parsed.rawAddress;
      if (parsed.type == InternetAddressType.IPv4 && raw.length == 4) {
        return (0x01, raw.toList(growable: false));
      }
      if (parsed.type == InternetAddressType.IPv6 && raw.length == 16) {
        return (0x04, raw.toList(growable: false));
      }
    }
    final encoded = utf8.encode(value);
    if (encoded.isEmpty || encoded.length > 255) {
      throw Socks5Exception(
          'SOCKS5 target hostname must be 1..255 bytes: $host');
    }
    return (0x03, <int>[encoded.length, ...encoded]);
  }

  static String _replyMessage(int code) {
    switch (code) {
      case 0x01:
        return 'general SOCKS server failure';
      case 0x02:
        return 'connection not allowed by ruleset';
      case 0x03:
        return 'network unreachable';
      case 0x04:
        return 'host unreachable';
      case 0x05:
        return 'connection refused';
      case 0x06:
        return 'TTL expired';
      case 0x07:
        return 'command not supported';
      case 0x08:
        return 'address type not supported';
      default:
        return 'unknown reply code';
    }
  }
}
