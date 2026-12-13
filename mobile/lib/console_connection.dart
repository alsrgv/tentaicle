import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'registry.dart';

const _frameLimit = 16 * 1024;
const _inputLimit = 128 * 1024;
const _setupTimeout = Duration(seconds: 50);
const _answerTimeout = Duration(seconds: 30);
const _channelTimeout = Duration(seconds: 2);

abstract final class _TerminalFrame {
  static const start = 1;
  static const input = 2;
  static const output = 3;
  static const resize = 4;
  static const ready = 5;
  static const exit = 6;
  static const error = 7;
  static const disconnect = 8;
  static const exitAck = 9;
  static const detached = 11;
}

enum ConsoleEndReason { ended, unauthorized, takeoverRequired }

class ConsoleConnection {
  ConsoleConnection({
    required this.registry,
    required this.machine,
    required this.session,
    required this.onReady,
    required this.onOutput,
    required this.onEnd,
    this.takeover = false,
    this.onProgress,
    this.gatheringTimeout = const Duration(seconds: 8),
    Future<RTCPeerConnection> Function(Json)? createPeer,
  }) : assert(!takeover || session != null),
       _createPeer = createPeer ?? createPeerConnection {
    _decoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(
      _OutputSink((text) {
        if (!_closed && !_detaching) onOutput(text);
      }),
    );
  }

  final Registry registry;
  final Machine machine;
  final Session? session;
  final bool takeover;
  final void Function() onReady;
  final void Function(String) onOutput;
  final void Function(String, ConsoleEndReason) onEnd;
  final void Function(String)? onProgress;
  final Duration gatheringTimeout;
  final Future<RTCPeerConnection> Function(Json) _createPeer;
  late final ByteConversionSink _decoder;
  Signal? _signal;
  RTCPeerConnection? _peer;
  RTCDataChannel? _channel;
  Timer? _setupTimer;
  Timer? _leaseTimer;
  Future<void> _sending = Future.value();
  Future<void>? _closing;
  Completer<void>? _receipt;
  Json? _grant;
  Json? _keys;
  String? _grantToken;
  int _cols = 80;
  int _rows = 24;
  int _queued = 0;
  bool _authenticated = false;
  bool _ready = false;
  bool _closed = false;
  bool _detaching = false;
  bool _ending = false;
  String _timeoutMessage = 'The registry did not respond in time.';

  void _progress(String message, String timeoutMessage) {
    _timeoutMessage = timeoutMessage;
    onProgress?.call(message);
  }

  Future<void> start() async {
    _setupTimer = Timer(
      _setupTimeout,
      () => _fail(RegistryException(_timeoutMessage)),
    );
    try {
      final signal = await registry.openSignal();
      if (_closed) {
        await signal.close();
        return;
      }
      _signal = signal;
      final hello = await signal.ready;
      if (_closed) return;
      if (hello['identity'] != registry.device ||
          hello['user'] != registry.user) {
        throw const RegistryException(
          'The registry returned an unexpected identity.',
        );
      }
      _progress(
        'Preparing the network connection…',
        'Timed out preparing the network connection.',
      );
      final peer = await _createPeer({
        'iceServers': hello['ice_servers'] as List? ?? [],
      });
      if (_closed) {
        await peer.dispose();
        return;
      }
      _peer = peer;
      peer.onConnectionState = (state) {
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          _fail(
            const RegistryException(
              'Could not establish a WebRTC path to the agent.',
            ),
          );
        }
      };
      final iceComplete = Completer<void>();
      peer.onIceGatheringState = (state) {
        if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
            !iceComplete.isCompleted) {
          iceComplete.complete();
        }
      };
      final channel = await peer.createDataChannel(
        'tentaicle-terminal-v1',
        RTCDataChannelInit()..ordered = true,
      );
      if (_closed) {
        await channel.close();
        return;
      }
      _channel = channel;
      channel.onDataChannelState = (state) {
        if (state == RTCDataChannelState.RTCDataChannelOpen) {
          unawaited(_authorize());
        } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
          _fail(const RegistryException('The terminal connection closed.'));
        }
      };
      channel.onMessage = _receive;
      final offer = await peer.createOffer({
        'mandatory': {
          'OfferToReceiveAudio': false,
          'OfferToReceiveVideo': false,
        },
      });
      if (_closed) return;
      await peer.setLocalDescription(offer);
      // The registry uses a single offer, so include the candidates already
      // gathered even if an unreachable ICE server holds gathering open.
      await iceComplete.future.timeout(gatheringTimeout, onTimeout: () {});
      if (_closed) return;
      final description = await peer.getLocalDescription();
      if (_closed) return;
      final sdp = description?.sdp;
      if (sdp == null ||
          !sdp.split('\n').any((line) => line.startsWith('a=candidate:'))) {
        throw const RegistryException(
          'No usable network candidates were gathered.',
        );
      }

      _progress(
        'Waiting for ${machine.name} to answer…',
        'The agent did not answer the connection request in time.',
      );
      signal.send('connect', {
        'machine': machine.name,
        'mode': 'terminal',
        'description': description!.toMap(),
      });
      final answer = await signal
          .read('answer', request: 'connect', timeout: false)
          .timeout(
            _answerTimeout,
            onTimeout: () => throw RegistryException(_timeoutMessage),
          );
      if (_closed) return;
      final keys = (answer['keys'] ?? hello['keys']) as Json;
      final token = answer['grant'] as String;
      final grant = await verifyPermission(token, keys, registry.origin);
      if (_closed) return;
      if (grant['kind'] != 'grant' ||
          grant['user'] != registry.user ||
          grant['device'] != registry.device ||
          grant['connection'] != answer['connection_id']) {
        throw const RegistryException(
          'The terminal connection grant is invalid.',
        );
      }
      _grant = grant;
      _keys = keys;
      _grantToken = token;
      final remote = answer['description'] as Json;
      _progress(
        'Establishing the WebRTC connection…',
        'Timed out establishing a WebRTC path to the agent.',
      );
      await peer.setRemoteDescription(
        RTCSessionDescription(
          remote['sdp'] as String,
          remote['type'] as String,
        ),
      );
      if (_closed) return;
      unawaited(_watchSignal(signal));
    } catch (error) {
      _fail(error);
    }
  }

  Future<void> _watchSignal(Signal signal) async {
    try {
      while (!_closed) {
        await signal.read('ready', timeout: false);
      }
    } catch (error) {
      _fail(error);
    }
  }

  Future<void> _authorize() async {
    if (_closed) return;
    _progress(
      'Authorizing the console…',
      'The agent did not authorize the console in time.',
    );
    final token = _grantToken;
    if (token == null) {
      _fail(const RegistryException('No grant for this terminal connection.'));
      return;
    }
    await _send(2, 1, utf8.encode(token));
  }

  void _receive(RTCDataChannelMessage message) {
    if (_closed || _ending) return;
    try {
      if (!message.isBinary) throw const FormatException();
      final frame = message.binary;
      if (frame.length < 2 || frame.length > _frameLimit) {
        throw const FormatException();
      }
      if (!_authenticated) {
        if (frame.length != 2 || frame[0] != 2 || frame[1] != 3) {
          throw const FormatException();
        }
        _authenticated = true;
        _progress(
          'Attaching to the session…',
          'The agent did not attach the session in time.',
        );
        _scheduleLease();
        unawaited(
          _terminal(
            _TerminalFrame.start,
            utf8.encode(
              jsonEncode({
                'size': {'rows': _rows, 'cols': _cols},
                'term': 'xterm-256color',
                'lang': 'en_US.UTF-8',
                'action': session == null ? 'new' : 'attach',
                if (session != null) 'target': session!.id,
                if (session != null && takeover) 'takeover': true,
              }),
            ),
          ),
        );
        return;
      }
      if (frame[0] != 1) throw const FormatException();
      final payload = Uint8List.sublistView(frame, 2);
      switch (frame[1]) {
        case _TerminalFrame.ready:
          if (_ready || payload.isNotEmpty) throw const FormatException();
          _ready = true;
          _setupTimer?.cancel();
          onReady();
          resize(_cols, _rows);
        case _TerminalFrame.output:
          if (!_ready) throw const FormatException();
          try {
            _decoder.add(payload);
          } catch (_) {
            _fail(
              const RegistryException(
                'The console could not render the terminal output.',
              ),
            );
          }
        case _TerminalFrame.exit:
          if (!_ready || payload.length != 4) throw const FormatException();
          final code = ByteData.sublistView(payload).getUint32(0);
          _complete(_TerminalFrame.exitAck, 'Session exited ($code).');
        case _TerminalFrame.error:
          final error = utf8.decode(payload, allowMalformed: true);
          // Existing agents send these attachment conflicts as text frames.
          final occupied = switch (error) {
            'session already attached; use --takeover to attach anyway' ||
            'session is waiting for its remote client; use --takeover to attach anyway' =>
              true,
            _ => false,
          };
          _complete(
            _TerminalFrame.detached,
            error,
            reason: !_ready && session != null && !takeover && occupied
                ? ConsoleEndReason.takeoverRequired
                : ConsoleEndReason.ended,
          );
        case _TerminalFrame.detached:
          if (!_detaching || payload.isNotEmpty) throw const FormatException();
          unawaited(_confirmDetach());
        default:
          throw const FormatException();
      }
    } on FormatException {
      _fail(const RegistryException('Invalid terminal protocol message.'));
    }
  }

  void _scheduleLease() {
    if (_closed) return;
    _leaseTimer = Timer(const Duration(seconds: 30), () async {
      try {
        final grant = _grant!;
        final reply = await registry.authenticated('/v1/auth/lease', {
          'connection_id': grant['connection'],
        });
        if (_closed) return;
        final token = reply['lease'] as String;
        final lease = await verifyPermission(token, _keys!, registry.origin);
        if (lease['kind'] != 'lease' ||
            [
              'issuer',
              'user',
              'device',
              'agent',
              'connection',
              'fingerprint',
              'action',
            ].any((key) => lease[key] != grant[key])) {
          throw const RegistryException('The terminal lease is invalid.');
        }
        await _send(2, 2, utf8.encode(token));
        _scheduleLease();
      } catch (error) {
        // The lease endpoint can also deny a single expired connection.
        _fail(RegistryException(displayError(error)));
      }
    });
  }

  void input(String value) {
    if (!_ready || _detaching || _ending || _closed || value.isEmpty) return;
    if (value.length > _inputLimit) {
      _fail(
        const RegistryException('Terminal input exceeded the buffer limit.'),
      );
      return;
    }
    final data = utf8.encode(value);
    final frames = (data.length + _frameLimit - 3) ~/ (_frameLimit - 2);
    if (_queued + data.length + frames * 2 > _inputLimit) {
      _fail(
        const RegistryException('Terminal input exceeded the buffer limit.'),
      );
      return;
    }
    for (var offset = 0; offset < data.length; offset += _frameLimit - 2) {
      final end = (offset + _frameLimit - 2).clamp(0, data.length);
      unawaited(_terminal(_TerminalFrame.input, data.sublist(offset, end)));
    }
  }

  void resize(int cols, int rows) {
    _cols = cols.clamp(1, 65535);
    _rows = rows.clamp(1, 65535);
    if (!_ready || _detaching || _ending || _closed) return;
    final size = ByteData(4)
      ..setUint16(0, _rows)
      ..setUint16(2, _cols);
    unawaited(_terminal(_TerminalFrame.resize, size.buffer.asUint8List()));
  }

  Future<void> _terminal(int frame, [List<int> payload = const []]) =>
      _send(1, frame, payload);

  Future<void> _send(int version, int kind, List<int> payload) {
    if (_closed) return Future.value();
    final frame = Uint8List.fromList([version, kind, ...payload]);
    if (_queued + frame.length > _inputLimit) {
      _fail(
        const RegistryException('Terminal input exceeded the buffer limit.'),
      );
      return Future.value();
    }
    _queued += frame.length;
    return _sending = _sending
        .then((_) async {
          if (_closed) return;
          final channel = _channel!;
          final buffered = await channel.getBufferedAmount().timeout(
            _channelTimeout,
          );
          if (buffered + frame.length > _inputLimit) {
            throw const RegistryException(
              'The terminal connection cannot keep up with input.',
            );
          }
          if (!_closed) {
            await channel
                .send(RTCDataChannelMessage.fromBinary(frame))
                .timeout(_channelTimeout);
          }
        })
        .catchError((Object error) {
          _fail(
            error is TimeoutException
                ? const RegistryException(
                    'The terminal stopped responding to input.',
                  )
                : error,
          );
        })
        .whenComplete(() => _queued -= frame.length);
  }

  Future<void> _confirmDetach() async {
    await _terminal(_TerminalFrame.detached);
    await _drain();
    final receipt = _receipt;
    if (receipt != null && !receipt.isCompleted) receipt.complete();
  }

  Future<void> _drain() async {
    final channel = _channel;
    if (channel == null) return;
    try {
      for (var i = 0; i < 20 && !_closed; i++) {
        final buffered = await channel.getBufferedAmount().timeout(
          const Duration(milliseconds: 500),
        );
        if (buffered == 0) return;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    } catch (_) {
      // The peer may have already received the receipt and closed.
    }
  }

  void _complete(
    int receipt,
    String message, {
    ConsoleEndReason reason = ConsoleEndReason.ended,
  }) {
    _ending = true;
    unawaited(() async {
      await _terminal(receipt);
      await _drain();
      if (!_closed && !_detaching) onEnd(message, reason);
      await close();
    }());
  }

  Future<void> detach() async {
    if (_closed || _detaching) return;
    _detaching = true;
    if (_ready && !_ending) {
      final receipt = _receipt = Completer<void>();
      unawaited(_terminal(_TerminalFrame.disconnect));
      await receipt.future.timeout(_channelTimeout, onTimeout: () {});
    }
    await close();
  }

  void _fail(Object error) {
    if (_closed || _ending) return;
    if (!_detaching) {
      onEnd(
        displayError(error),
        error is RegistryException && error.denied
            ? ConsoleEndReason.unauthorized
            : ConsoleEndReason.ended,
      );
    }
    unawaited(close());
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _setupTimer?.cancel();
    _leaseTimer?.cancel();
    final receipt = _receipt;
    if (receipt != null && !receipt.isCompleted) receipt.complete();
    // A failed or stalled cleanup must not keep the console open.
    await Future.wait([
      _ignoreClose(() async => _decoder.close()),
      if (_signal != null) _ignoreClose(_signal!.close),
      if (_peer != null) _ignoreClose(_peer!.dispose),
    ]);
  }

  Future<void> _ignoreClose(Future<void> Function() close) async {
    try {
      await close().timeout(_channelTimeout);
    } catch (_) {}
  }
}

class _OutputSink extends StringConversionSinkBase {
  _OutputSink(this.writeOutput);
  final void Function(String) writeOutput;

  @override
  void add(String text) => writeOutput(text);

  @override
  void addSlice(String text, int start, int end, bool isLast) {
    writeOutput(text.substring(start, end));
    if (isLast) close();
  }

  @override
  void close() {}
}

Future<Json> verifyPermission(String token, Json keys, Uri origin) async {
  const invalid = RegistryException(
    'The registry supplied invalid connection authorization.',
  );
  if (token.length > 4096) throw invalid;
  final parts = token.split('.');
  if (parts.length != 2) throw invalid;
  final claims = jsonDecode(
    utf8.decode(base64Url.decode(base64Url.normalize(parts[0]))),
  ) as Json;
  final key = keys[claims['key_id']];
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final issued = claims['issued_at'];
  final expires = claims['expires_at'];
  if (key is! String ||
      claims['issuer'] != origin.toString() ||
      claims['action'] != 'terminal' ||
      issued is! int ||
      expires is! int ||
      issued > now + 60 ||
      expires <= now ||
      expires <= issued ||
      expires - issued > 90) {
    throw invalid;
  }
  final verified = await Ed25519().verify(
    utf8.encode('tentaicle-grant-v1.${parts[0]}'),
    signature: Signature(
      base64Url.decode(base64Url.normalize(parts[1])),
      publicKey: SimplePublicKey(
        base64Url.decode(base64Url.normalize(key)),
        type: KeyPairType.ed25519,
      ),
    ),
  );
  if (!verified) throw invalid;
  return claims;
}
