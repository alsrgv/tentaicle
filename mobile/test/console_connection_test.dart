import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:tentaicle_mobile/console_connection.dart';
import 'package:tentaicle_mobile/registry.dart';

class _Channel extends Fake implements RTCDataChannel {
  @override
  void Function(RTCDataChannelState)? onDataChannelState;

  @override
  void Function(RTCDataChannelMessage)? onMessage;

  final frames = <Uint8List>[];
  final inputReceived = Completer<void>();
  String? startError;

  @override
  Future<int> getBufferedAmount() async => 0;

  void receive(List<int> bytes) {
    onMessage!(RTCDataChannelMessage.fromBinary(Uint8List.fromList(bytes)));
  }

  @override
  Future<void> send(RTCDataChannelMessage message) async {
    expect(message.isBinary, isTrue);
    final frame = message.binary;
    frames.add(frame);
    switch ((frame[0], frame[1])) {
      case (2, 1):
        receive([2, 3]); // Authorization accepted.
      case (1, 1):
        final error = startError;
        receive(error == null ? [1, 5] : [1, 7, ...utf8.encode(error)]);
      case (1, 2):
        inputReceived.complete();
        // The UTF-8 rune arrives across two output frames.
        receive([1, 3, 0xe2]);
        receive([1, 3, 0x98, 0x83]);
      case (1, 8):
        receive([1, 11]); // Detach acknowledged.
    }
  }
}

class _Peer extends Fake implements RTCPeerConnection {
  _Peer({required this.finishGathering});
  final bool finishGathering;
  Completer<void>? disposeGate;
  final channel = _Channel();
  bool disposed = false;

  @override
  void Function(RTCIceGatheringState)? onIceGatheringState;
  @override
  void Function(RTCPeerConnectionState)? onConnectionState;

  @override
  Future<RTCDataChannel> createDataChannel(
    String label,
    RTCDataChannelInit options,
  ) async {
    expect(label, 'tentaicle-terminal-v1');
    expect(options.ordered, isTrue);
    return channel;
  }

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async {
    expect(constraints?['mandatory'], {
      'OfferToReceiveAudio': false,
      'OfferToReceiveVideo': false,
    });
    return RTCSessionDescription(
      'v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n',
      'offer',
    );
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    if (finishGathering) {
      onIceGatheringState!(RTCIceGatheringState.RTCIceGatheringStateComplete);
    }
  }

  @override
  Future<RTCSessionDescription> getLocalDescription() async =>
      RTCSessionDescription(
        'v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n'
            'a=candidate:1 1 UDP 1 192.0.2.1 9 typ relay\r\n',
        'offer',
      );

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    expect(description.type, 'answer');
    channel.onDataChannelState!(RTCDataChannelState.RTCDataChannelOpen);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await disposeGate?.future;
  }
}

class _Signal extends Fake implements Signal {
  _Signal(this.answer);

  final Json answer;
  final closed = Completer<Json>();

  @override
  Future<Json> get ready async => {'identity': 'phone', 'user': 'owner'};

  @override
  void send(String type, Json fields) {
    expect(type, 'connect');
    expect(fields['machine'], 'office');
    expect(fields['mode'], 'terminal');
    expect((fields['description'] as Json)['sdp'], contains('typ relay'));
  }

  @override
  Future<Json> read(
    String expected, {
    String? request,
    bool timeout = true,
  }) async {
    if (expected == 'answer' && request == 'connect') return answer;
    return closed.future;
  }

  @override
  Future<void> close() async {
    closed.complete({});
  }
}

class _Registry extends Registry {
  _Registry();

  late final _Signal signal;

  @override
  Uri get origin => Uri.parse('https://registry.example.com');
  @override
  String get user => 'owner';
  @override
  String get device => 'phone';

  @override
  Future<Signal> openSignal() async => signal;

  Future<void> signAnswer() async {
    final algorithm = Ed25519();
    final key = await algorithm.newKeyPair();
    final public = await key.extractPublicKey();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final payload = base64UrlEncode(
      utf8.encode(
        jsonEncode({
          'key_id': 'current',
          'kind': 'grant',
          'issuer': origin.toString(),
          'action': 'terminal',
          'user': user,
          'device': device,
          'agent': 'fixture-agent',
          'fingerprint': 'a' * 64,
          'connection': 'fixture',
          'issued_at': now,
          'expires_at': now + 90,
        }),
      ),
    );
    final signature = await algorithm.sign(
      utf8.encode('tentaicle-grant-v1.$payload'),
      keyPair: key,
    );
    signal = _Signal({
      'grant': '$payload.${base64UrlEncode(signature.bytes)}',
      'keys': {'current': base64UrlEncode(public.bytes)},
      'connection_id': 'fixture',
      'description': {'type': 'answer', 'sdp': 'fixture answer'},
    });
  }
}

void main() {
  for (final error in [
    null,
    'session already attached; use --takeover to attach anyway',
    'session is waiting for its remote client; use --takeover to attach anyway',
  ]) {
    test(
      error == null
          ? 'sends an explicit takeover'
          : 'reports a takeover conflict: $error',
      () async {
        final registry = _Registry();
        await registry.signAnswer();
        final peer = _Peer(finishGathering: true);
        peer.channel.startError = error;
        final result = Completer<ConsoleEndReason?>();
        final connection = ConsoleConnection(
          registry: registry,
          machine: Machine({
            'name': 'office',
            'online': true,
            'mode': 'terminal',
          }),
          session: Session({'id': 'build-shell', 'state': 'attached remotely'}),
          takeover: error == null,
          createPeer: (_) async => peer,
          onReady: () => result.complete(null),
          onOutput: (_) {},
          onEnd: (_, reason) => result.complete(reason),
        );
        addTearDown(connection.close);
        await connection.start();
        expect(
          await result.future.timeout(const Duration(seconds: 1)),
          error == null ? null : ConsoleEndReason.takeoverRequired,
        );
        final frame = peer.channel.frames[1];
        final start = jsonDecode(utf8.decode(frame.sublist(2))) as Json;
        expect(start['action'], 'attach');
        expect(start['target'], 'build-shell');
        expect(start['takeover'], error == null ? true : null);
      },
    );
  }

  test(
    'renderer error still closes signaling and bounds native cleanup',
    () async {
      final registry = _Registry();
      await registry.signAnswer();
      final peer = _Peer(finishGathering: true)
        ..disposeGate = Completer<void>();
      addTearDown(() => peer.disposeGate!.complete());
      final ready = Completer<void>();
      final ended = Completer<String>();
      final connection = ConsoleConnection(
        registry: registry,
        machine: Machine({
          'name': 'office',
          'online': true,
          'mode': 'terminal',
        }),
        session: null,
        createPeer: (_) async => peer,
        onReady: ready.complete,
        onOutput: (_) => throw RangeError.index(-1, <int>[]),
        onEnd: (message, _) => ended.complete(message),
      );

      await connection.start();
      await ready.future.timeout(const Duration(seconds: 1));
      peer.channel.receive([1, 3, 65]);
      expect(
        await ended.future,
        'The console could not render the terminal output.',
      );
      await connection.detach().timeout(const Duration(seconds: 3));
      expect(registry.signal.closed.isCompleted, isTrue);
      expect(peer.disposed, isTrue);
    },
  );

  for (final finishGathering in [true, false]) {
    test(
      finishGathering
          ? 'attaches, sends typed input, decodes output and acknowledges detach'
          : 'uses gathered candidates when ICE never reports completion',
      () async {
        final registry = _Registry();
        await registry.signAnswer();
        final peer = _Peer(finishGathering: finishGathering);
        final ready = Completer<void>();
        final output = StringBuffer();
        final connection = ConsoleConnection(
          registry: registry,
          machine: Machine({
            'name': 'office',
            'online': true,
            'mode': 'terminal',
          }),
          session: Session({'id': 'build-shell', 'state': 'detached'}),
          createPeer: (_) async => peer,
          gatheringTimeout: const Duration(milliseconds: 10),
          onReady: ready.complete,
          onOutput: output.write,
          onEnd: (message, _) => fail(message),
        );
        addTearDown(connection.close);
        connection.resize(98, 37);
        await connection.start();
        await ready.future.timeout(const Duration(seconds: 1));
        connection.input('echo ok\r');
        await peer.channel.inputReceived.future.timeout(
          const Duration(seconds: 1),
        );
        await connection.detach();

        final frames = peer.channel.frames;
        expect(frames.map((frame) => frame.take(2).toList()), [
          [2, 1], // Grant.
          [1, 1], // Start.
          [1, 4], // Resize.
          [1, 2], // Input.
          [1, 8], // Detach.
          [1, 11], // Receipt.
        ]);
        final start = jsonDecode(utf8.decode(frames[1].sublist(2))) as Json;
        expect(start['action'], 'attach');
        expect(start['target'], 'build-shell');
        expect(start.containsKey('takeover'), isFalse);
        expect(start['size'], {'cols': 98, 'rows': 37});
        expect(utf8.decode(frames[3].sublist(2)), 'echo ok\r');
        expect(output.toString(), '☃');
        expect(peer.disposed, isTrue);
        expect(registry.signal.closed.isCompleted, isTrue);
      },
    );
  }
}
