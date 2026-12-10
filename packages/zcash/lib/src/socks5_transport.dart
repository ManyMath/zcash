import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:grpc/grpc.dart';
import 'package:http2/transport.dart';

/// A SOCKS5 proxy, such as the one Tor listens on.
///
/// With [username] and [password] the connection authenticates with them
/// (RFC 1929). Tor gives each pair of credentials circuits of its own, so a
/// connection made with a fresh pair shares no circuit with any other.
class Socks5Proxy {
  const Socks5Proxy({
    required this.host,
    required this.port,
    this.username,
    this.password,
  }) : assert((username == null) == (password == null));

  /// An [InternetAddress] or a host name.
  final Object host;
  final int port;
  final String? username;
  final String? password;
}

/// The proxy refused the connection, or did not answer as a SOCKS5 proxy.
class Socks5Exception implements Exception {
  const Socks5Exception(this.message);

  final String message;

  @override
  String toString() => 'Socks5Exception: $message';
}

/// Connects a gRPC channel to [host] through a SOCKS5 proxy. The proxy is
/// given the host name and resolves it, so no DNS query leaves this machine,
/// and TLS is negotiated with [host] through the tunnel.
class Socks5TransportConnector implements ClientTransportConnector {
  Socks5TransportConnector({
    required this.proxy,
    required this.host,
    required this.port,
    required this.options,
  }) {
    if (utf8.encode(host).length > 255) {
      throw ArgumentError.value(host, 'host', 'is longer than SOCKS5 allows');
    }
    if ((proxy.username == null) != (proxy.password == null)) {
      throw ArgumentError.value(
        proxy,
        'proxy',
        'has a username without a password, or a password without a username',
      );
    }
    for (final credential in [proxy.username, proxy.password]) {
      if (credential != null) {
        final length = utf8.encode(credential).length;
        if (length < 1 || length > 255) {
          throw ArgumentError.value(
            proxy,
            'proxy',
            'has a credential of a length SOCKS5 does not allow',
          );
        }
      }
    }
    if (port < 1 || port > 65535) {
      throw ArgumentError.value(port, 'port', 'is not a port');
    }
  }

  final Socks5Proxy proxy;
  final String host;
  final int port;
  final ChannelOptions options;

  Socket? _socket;

  @override
  String get authority =>
      options.credentials.authority ?? (port == 443 ? host : '$host:$port');

  @override
  Future<void> get done => _socket?.done ?? Future<void>.value();

  @override
  void shutdown() => _socket?.destroy();

  @override
  Future<ClientTransportConnection> connect() async {
    var socket = await Socket.connect(
      proxy.host,
      proxy.port,
      timeout: options.connectTimeout,
    );
    _socket = socket;
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      final replies = _Replies(socket);
      await _negotiate(socket, replies).timeout(
        options.connectTimeout ?? const Duration(seconds: 30),
        onTimeout: () =>
            throw const Socks5Exception('the proxy did not answer in time'),
      );
      final securityContext = options.credentials.securityContext;
      if (securityContext == null) {
        return ClientTransportConnection.viaStreams(replies.rest(), socket);
      }
      // The server speaks only once the handshake has started, so nothing
      // of it is among the proxy's replies.
      socket = await SecureSocket.secure(
        socket,
        host: options.credentials.authority ?? host,
        context: securityContext,
        onBadCertificate: (certificate) =>
            options.credentials.onBadCertificate?.call(
              certificate,
              authority,
            ) ??
            false,
      );
      _socket = socket;
      return ClientTransportConnection.viaStreams(socket, socket);
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  Future<void> _negotiate(Socket socket, _Replies replies) async {
    final username = proxy.username;
    final password = proxy.password;
    if (username == null || password == null) {
      // Version 5, one method offered: no authentication.
      socket.add(const [5, 1, 0]);
      final method = await replies.take(2);
      if (method[0] != 5 || method[1] != 0) {
        throw const Socks5Exception(
          'the proxy does not accept a connection without authentication',
        );
      }
    } else {
      // Version 5, one method offered: a username and password.
      socket.add(const [5, 1, 2]);
      final method = await replies.take(2);
      if (method[0] != 5 || method[1] != 2) {
        throw const Socks5Exception(
          'the proxy does not accept a username and password',
        );
      }
      final user = utf8.encode(username);
      final pass = utf8.encode(password);
      socket.add([1, user.length, ...user, pass.length, ...pass]);
      final status = await replies.take(2);
      if (status[0] != 1 || status[1] != 0) {
        throw const Socks5Exception('the proxy refused the credentials');
      }
    }
    final name = utf8.encode(host);
    // CONNECT to a host name, which the proxy resolves.
    socket.add([5, 1, 0, 3, name.length, ...name, port >> 8, port & 0xff]);
    final head = await replies.take(4);
    if (head[0] != 5) {
      throw const Socks5Exception('the proxy did not answer as SOCKS5');
    }
    if (head[1] != 0) {
      throw Socks5Exception(
        'the proxy could not connect to $host:$port '
        '(${_refusals[head[1]] ?? 'code ${head[1]}'})',
      );
    }
    // The address the proxy bound, which nothing here needs.
    final bound = switch (head[3]) {
      1 => 4,
      4 => 16,
      3 => (await replies.take(1))[0],
      _ => throw const Socks5Exception('the proxy did not answer as SOCKS5'),
    };
    await replies.take(bound + 2);
  }

  static const _refusals = {
    1: 'general failure',
    2: 'not allowed',
    3: 'network unreachable',
    4: 'host unreachable',
    5: 'connection refused',
    6: 'timed out',
    7: 'command not supported',
    8: 'address type not supported',
  };
}

/// Reads the proxy's replies off a socket, then hands on what follows them.
class _Replies {
  _Replies(Socket socket) {
    _subscription = socket.listen(
      (data) {
        final rest = _rest;
        if (rest != null) {
          rest.add(data);
          return;
        }
        _buffer.add(data);
        _serve();
      },
      onError: (Object error, StackTrace stackTrace) {
        final rest = _rest;
        if (rest != null) {
          rest.addError(error, stackTrace);
        } else {
          _fail(error, stackTrace);
        }
      },
      onDone: () {
        final rest = _rest;
        if (rest != null) {
          rest.close();
        } else {
          _fail(
            const Socks5Exception('the proxy closed the connection'),
            StackTrace.current,
          );
        }
      },
    );
  }

  late final StreamSubscription<Uint8List> _subscription;
  final _buffer = BytesBuilder(copy: false);
  StreamController<List<int>>? _rest;
  Completer<Uint8List>? _waiting;
  int _wanted = 0;
  (Object, StackTrace)? _failure;

  /// The next [count] bytes of the proxy's replies.
  Future<Uint8List> take(int count) {
    if (_failure case (final error, final stackTrace)?) {
      return Future.error(error, stackTrace);
    }
    final waiting = _waiting = Completer<Uint8List>();
    _wanted = count;
    _serve();
    return waiting.future;
  }

  /// Everything the socket yields after the replies taken so far.
  Stream<List<int>> rest() {
    final rest = _rest = StreamController<List<int>>(
      onPause: _subscription.pause,
      onResume: _subscription.resume,
      onCancel: _subscription.cancel,
    );
    if (_buffer.isNotEmpty) rest.add(_buffer.takeBytes());
    if (_failure case (final error, final stackTrace)?) {
      rest.addError(error, stackTrace);
      rest.close();
    }
    return rest.stream;
  }

  void _serve() {
    final waiting = _waiting;
    if (waiting == null || _buffer.length < _wanted) return;
    final bytes = _buffer.takeBytes();
    if (bytes.length > _wanted) {
      _buffer.add(Uint8List.sublistView(bytes, _wanted));
    }
    _waiting = null;
    waiting.complete(Uint8List.sublistView(bytes, 0, _wanted));
  }

  void _fail(Object error, StackTrace stackTrace) {
    _failure = (error, stackTrace);
    final waiting = _waiting;
    _waiting = null;
    waiting?.completeError(error, stackTrace);
  }
}
