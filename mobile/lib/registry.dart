import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

typedef Json = Map<String, dynamic>;

const _timeout = Duration(seconds: 10);
const _signalLimit = 128 * 1024;

class RegistryException implements Exception {
  const RegistryException(this.message, {this.status});

  final String message;
  final int? status;

  bool get denied => status == 401 || status == 403;

  @override
  String toString() => message;
}

Uri registryOrigin(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    throw const RegistryException('Enter the HTTPS address of your registry.');
  }
  return Uri(
    scheme: 'https',
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
  );
}

class Approval {
  Approval(this.origin, Json value)
    : code = value['code'] as String,
      _pollToken = value['poll_token'] as String,
      expires = DateTime.fromMillisecondsSinceEpoch(
        (value['expires_at'] as int) * 1000,
      ),
      // The browser always goes to the selected registry's approval page.
      url = origin.replace(path: '/v1/auth/approve');

  final Uri origin;
  final Uri url;
  final String code;
  final String _pollToken;
  final DateTime expires;
}

class Machine {
  Machine(Json value)
    : name = value['name'] as String,
      online = value['online'] == true,
      terminal = value['mode'] == 'terminal';

  final String name;
  final bool online;
  final bool terminal;
}

class Session {
  Session(Json value)
    : id = value['id'] as String,
      name = value['name'] as String? ?? value['id'] as String,
      state = value['state'] as String;

  final String id;
  final String name;
  final String state;

  bool get needsTakeover => switch (state) {
    'attached locally' ||
    'attached remotely' ||
    'reconnecting remotely' => true,
    _ => false,
  };
}

class Registry {
  Registry([this._storage = const FlutterSecureStorage()]);

  static const _storageKey = 'tentaicle.account';
  final FlutterSecureStorage _storage;
  Uri? _origin;
  Json? _tokens;
  String? _rotation;
  Future<String>? _refreshing;
  bool _forgetting = false;

  Uri get origin => _origin!;
  String get device => _tokens!['device_id'] as String;
  String get user => _tokens!['user_id'] as String;

  Future<Uri?> restore() async {
    final raw = await _storage.read(key: _storageKey);
    if (raw == null) return null;
    final value = jsonDecode(raw) as Json;
    if (value['approval'] != null) return null;
    _origin = registryOrigin(value['origin'] as String);
    _tokens = value['tokens'] as Json;
    _rotation = value['rotation'] as String?;
    return origin;
  }

  Future<void> _save(Uri origin, Json tokens, String? rotation) async {
    if (['access_token', 'refresh_token', 'device_id', 'user_id'].any(
          (key) => tokens[key] is! String || (tokens[key] as String).isEmpty,
        ) ||
        tokens['expires_at'] is! int) {
      throw const RegistryException(
        'The registry returned invalid device credentials.',
      );
    }
    await _storage.write(
      key: _storageKey,
      value: jsonEncode({
        'origin': origin.toString(),
        'tokens': tokens,
        'rotation': rotation,
      }),
    );
    _origin = origin;
    _tokens = tokens;
    _rotation = rotation;
  }

  Future<Approval> beginApproval(Uri origin) async {
    final result = await _post(origin, '/v1/auth/approvals', {
      'kind': 'client',
      'name': Platform.isIOS ? 'tentaicle-ios' : 'tentaicle-android',
    });
    final approval = Approval(origin, result);
    await _storage.write(
      key: _storageKey,
      value: jsonEncode({'origin': origin.toString(), 'approval': result}),
    );
    return approval;
  }

  Future<Approval?> restoreApproval() async {
    final raw = await _storage.read(key: _storageKey);
    if (raw == null) return null;
    final value = jsonDecode(raw) as Json;
    final pending = value['approval'];
    if (pending == null) return null;
    final approval = Approval(
      registryOrigin(value['origin'] as String),
      pending as Json,
    );
    if (DateTime.now().isBefore(approval.expires)) return approval;
    await cancelApproval();
    return null;
  }

  Future<void> cancelApproval() => _storage.delete(key: _storageKey);

  Future<Json?> poll(Approval approval) async {
    final result = await _post(approval.origin, '/v1/auth/poll', {
      'poll_token': approval._pollToken,
    });
    return switch (result['status']) {
      'pending' => null,
      'approved' => result['tokens'] as Json,
      _ => throw const RegistryException('This sign-in request was declined.'),
    };
  }

  Future<void> signIn(Approval approval, Json tokens) =>
      _save(approval.origin, tokens, null);

  Future<void> logout() async {
    try {
      await authenticated('/v1/auth/revoke', {'kind': 'client', 'id': device});
    } on RegistryException catch (error) {
      if (!error.denied) rethrow;
    }
    await forget();
  }

  Future<void> forget() async {
    _forgetting = true;
    try {
      try {
        await _refreshing;
      } catch (_) {
        // Forget the credentials even if an in-flight rotation was rejected.
      }
      await _storage.delete(key: _storageKey);
      _origin = null;
      _tokens = null;
      _rotation = null;
    } finally {
      _forgetting = false;
    }
  }

  Future<String> _access({String? rejected}) {
    if (_forgetting) {
      throw const RegistryException('The device is signing out.', status: 401);
    }
    final pending = _refreshing;
    if (pending != null) return pending;
    final tokens = _tokens;
    if (tokens == null) {
      throw const RegistryException('Sign in to continue.', status: 401);
    }
    final access = tokens['access_token'] as String;
    final expires = tokens['expires_at'] as int;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (expires > now + 30 && access != rejected) return Future.value(access);
    return _refreshing = _refresh(tokens)
        .whenComplete(() => _refreshing = null);
  }

  Future<String> _refresh(Json tokens) async {
    // Persist the rotation ID before sending it so a lost response can be
    // retried using the coordinator's refresh grace window.
    final random = Random.secure();
    final rotation =
        _rotation ??
        base64UrlEncode(List.generate(32, (_) => random.nextInt(256)))
            .replaceAll('=', '');
    if (_rotation == null) await _save(origin, tokens, rotation);
    final updated = await _post(origin, '/v1/auth/refresh', {
      'device_id': device,
      'refresh_token': tokens['refresh_token'],
      'rotation_id': rotation,
    });
    await _save(origin, updated, null);
    return updated['access_token'] as String;
  }

  Future<Json> authenticated(String path, Json payload) async {
    final access = await _access();
    try {
      return await _post(origin, path, payload, bearer: access);
    } on RegistryException catch (error) {
      if (error.status != 401) rethrow;
      final updated = await _access(rejected: access);
      return _post(origin, path, payload, bearer: updated);
    }
  }

  Future<Signal> openSignal() async {
    final token = await _access();
    final endpoint = origin.replace(path: '/v1/signal');
    try {
      return await Signal.open(endpoint, token);
    } on RegistryException catch (error) {
      if (!error.denied) rethrow;
      // The device may have been revoked since the last access token refresh.
      // Let the authenticated HTTPS endpoint distinguish revocation from a
      // WebSocket upgrade failure.
      final fresh = await _access(rejected: token);
      return Signal.open(endpoint, fresh);
    }
  }

  Future<Json> _query(String type, String expected, {String? machine}) async {
    final signal = await openSignal();
    try {
      await signal.ready;
      signal.send(type, {'machine': ?machine});
      return await signal.read(expected, request: type);
    } finally {
      await signal.close();
    }
  }

  Future<List<Machine>> machines() async {
    final result = await _query('list', 'machines');
    return (result['machines'] as List? ?? [])
        .cast<Json>()
        .map(Machine.new)
        .toList();
  }

  Future<List<Session>> sessions(String machine) async {
    final result = await _query(
      'session_inventory',
      'sessions',
      machine: machine,
    );
    return (result['sessions'] as List? ?? [])
        .cast<Json>()
        .map(Session.new)
        .toList();
  }

  static Future<Json> _post(
    Uri origin,
    String path,
    Json value, {
    String? bearer,
  }) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      return await (() async {
        final request = await client.postUrl(origin.replace(path: path));
        request.followRedirects = false;
        request.headers.contentType = ContentType.json;
        if (bearer != null) {
          request.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer $bearer',
          );
        }
        request.write(jsonEncode(value));
        final response = await request.close();
        final status = response.statusCode;
        if (status != 200) {
          throw RegistryException(switch (status) {
            401 || 403 => 'The registry denied this request.',
            429 => 'Too many requests. Try again in a minute.',
            _ => 'The registry returned HTTP $status.',
          }, status: status);
        }
        final bytes = <int>[];
        await for (final chunk in response) {
          if (bytes.length + chunk.length > _signalLimit) {
            throw const RegistryException(
              'The registry response is too large.',
            );
          }
          bytes.addAll(chunk);
        }
        return jsonDecode(utf8.decode(bytes)) as Json;
      })().timeout(_timeout);
    } finally {
      client.close(force: true);
    }
  }
}

class Signal {
  Signal._(this._socket) : _messages = StreamIterator(_socket);

  final WebSocket _socket;
  final StreamIterator<dynamic> _messages;

  static Future<Signal> open(Uri endpoint, String token) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      return await (() async {
        final random = Random.secure();
        final nonce = base64Encode(
          List.generate(16, (_) => random.nextInt(256)),
        );
        final expected = await Sha1().hash(
          ascii.encode('${nonce}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
        );
        final request = await client.getUrl(endpoint);
        request.followRedirects = false;
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
          ..set(HttpHeaders.connectionHeader, 'Upgrade')
          ..set(HttpHeaders.upgradeHeader, 'websocket')
          ..set('Sec-WebSocket-Key', nonce)
          ..set('Sec-WebSocket-Version', '13');
        final response = await request.close();
        if (response.statusCode != HttpStatus.switchingProtocols) {
          throw RegistryException(
            'The registry refused the signaling connection.',
            status: response.statusCode,
          );
        }
        if (response.headers.value('Sec-WebSocket-Accept') !=
                base64Encode(expected.bytes) ||
            response.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() !=
                'websocket' ||
            response.headers
                    .value(HttpHeaders.connectionHeader)
                    ?.toLowerCase() !=
                'upgrade' ||
            response.headers.value('Sec-WebSocket-Extensions') != null ||
            response.headers.value('Sec-WebSocket-Protocol') != null) {
          throw const RegistryException('Invalid registry WebSocket upgrade.');
        }
        final socket = await response.detachSocket();
        return Signal._(
          WebSocket.fromUpgradedSocket(
            socket,
            serverSide: false,
            compression: CompressionOptions.compressionOff,
            maxPayloadLength: _signalLimit,
          ),
        );
      })().timeout(_timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<Json> get ready => read('ready');

  void send(String type, Json fields) => _socket.add(
    jsonEncode({'version': 1, 'type': type, 'request_id': type, ...fields}),
  );

  Future<Json> read(
    String expected, {
    String? request,
    bool timeout = true,
  }) async {
    final next = _messages.moveNext();
    if (!await (timeout ? next.timeout(_timeout) : next)) {
      throw const RegistryException('The registry connection closed.');
    }
    final raw = _messages.current;
    if (raw is! String || raw.length > _signalLimit) {
      throw const RegistryException('Invalid registry message.');
    }
    final message = jsonDecode(raw) as Json;
    if (message['version'] != 1) {
      throw const RegistryException('Unsupported registry protocol.');
    }
    if (message['type'] == 'error') {
      throw RegistryException(switch (message['code']) {
        'machine_unavailable' => 'This machine is unavailable.',
        'machine_busy' => 'This machine is busy. Try again shortly.',
        'mode_mismatch' => 'This machine does not offer terminal sessions.',
        'forbidden' => 'The registry denied this request.',
        _ => 'The registry rejected the connection.',
      });
    }
    if (message['type'] == 'closed') {
      throw const RegistryException('The agent closed the connection.');
    }
    if (message['type'] != expected ||
        (request != null && message['request_id'] != request)) {
      throw const RegistryException('Unexpected registry message.');
    }
    return message;
  }

  Future<void> close() async {
    unawaited(_socket.close().catchError((Object _) {}));
    await _messages.cancel();
  }
}

String displayError(Object error) => switch (error) {
  RegistryException() => error.message,
  TimeoutException() => 'The connection timed out. Try again.',
  SocketException() || WebSocketException() => 'Could not reach the registry.',
  HandshakeException() => 'Could not verify the registry’s TLS certificate.',
  _ => 'Tentaicle could not complete the request.',
};
