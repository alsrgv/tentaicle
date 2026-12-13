import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tentaicle_mobile/main.dart';
import 'package:tentaicle_mobile/registry.dart';

class _Registry extends Registry {
  final Uri fixtureOrigin = Uri.parse('https://registry.example.com');
  final connected = Completer<Signal>();
  bool signedIn = false;
  bool loggedOut = false;
  bool failNextPoll = false;
  String sessionState = 'detached';
  int started = 0;
  int polled = 0;

  @override
  Future<Uri?> restore() async => null;

  @override
  Future<Approval?> restoreApproval() async => null;

  @override
  Future<Approval> beginApproval(Uri origin) async {
    started++;
    expect(origin, fixtureOrigin);
    return Approval(origin, {
      'code': 'SHELL123',
      'poll_token': 'test-poll-credential',
      'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600,
    });
  }

  @override
  Future<Json?> poll(Approval approval) async {
    polled++;
    if (failNextPoll) {
      failNextPoll = false;
      throw const SocketException('Network interrupted');
    }
    return {};
  }

  @override
  Future<void> signIn(Approval approval, Json tokens) async {
    signedIn = true;
  }

  @override
  Future<List<Machine>> machines() async => [
    Machine({'name': 'workstation', 'online': true, 'mode': 'terminal'}),
    Machine({'name': 'offline-laptop', 'online': false}),
  ];

  @override
  Future<List<Session>> sessions(String machine) async {
    expect(machine, 'workstation');
    return [
      Session({
        'id': 'build-shell',
        'name': 'Build shell',
        'state': sessionState,
      }),
    ];
  }

  @override
  Future<Signal> openSignal() => connected.future;

  @override
  Future<void> logout() async {
    loggedOut = true;
  }
}

void main() {
  testWidgets('requires confirmation before taking over a session', (
    tester,
  ) async {
    final registry = _Registry()..sessionState = 'attached locally';
    await tester.pumpWidget(
      MaterialApp(
        home: SessionScreen(
          registry: registry,
          machine: Machine({
            'name': 'workstation',
            'online': true,
            'mode': 'terminal',
          }),
          onRevoked: () => fail('unexpected revocation'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('attached locally'), findsOneWidget);

    await tester.tap(find.text('Take over'));
    await tester.pumpAndSettle();
    expect(find.text('Take over session?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(ConsoleScreen), findsNothing);

    await tester.tap(find.text('Take over'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Take over'));
    await tester.pumpAndSettle();
    final console = tester.widget<ConsoleScreen>(find.byType(ConsoleScreen));
    expect(console.takeover, isTrue);
    expect(console.session?.id, 'build-shell');

    await tester.tap(find.byTooltip('Back to sessions'));
    await tester.pumpAndSettle();
    registry.connected.completeError(const RegistryException('Closed'));
    await tester.pumpAndSettle();
    expect(find.text('Sessions'), findsOneWidget);
  });

  testWidgets(
    'keeps the same approval through a socket error and checks on resume',
    (tester) async {
      final registry = _Registry()..failNextPoll = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(TentaicleApp(registry: registry));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField),
        registry.fixtureOrigin.toString(),
      );
      await tester.tap(find.text('Sign in with Google'));
      await tester.pumpAndSettle();
      expect(find.text('Copy code and open browser'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(registry.polled, 1);
      expect(find.text('SHELL123'), findsOneWidget);
      expect(
        find.text('Connection interrupted. Retrying approval…'),
        findsOneWidget,
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 20));
      expect(registry.polled, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(registry.signedIn, isTrue);
      expect(registry.started, 1);
      expect(registry.polled, 2);
      expect(find.text('Machines'), findsOneWidget);
    },
  );

  testWidgets(
    'approval, machine and session selection, close buttons, logout',
    (tester) async {
      final registry = _Registry();
      await tester.pumpWidget(TentaicleApp(registry: registry));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byType(TextField),
        registry.fixtureOrigin.toString(),
      );
      await tester.tap(find.text('Sign in with Google'));
      await tester.pumpAndSettle();
      expect(find.text('SHELL123'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(registry.signedIn, isTrue);
      expect(find.text('Machines'), findsOneWidget);

      await tester.tap(find.text('offline-laptop'));
      await tester.pumpAndSettle();
      expect(find.text('Machines'), findsOneWidget);
      await tester.tap(find.text('workstation'));
      await tester.pumpAndSettle();
      expect(find.text('Sessions'), findsOneWidget);

      await tester.tap(find.text('Build shell'));
      await tester.pumpAndSettle();
      expect(find.text('Connecting to workstation…'), findsOneWidget);
      await tester.tap(find.byTooltip('Back to sessions'));
      await tester.pumpAndSettle();
      expect(find.text('Sessions'), findsOneWidget);
      registry.connected.completeError(
        const RegistryException('Late connection error'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Late connection error'), findsNothing);

      await tester.tap(find.byTooltip('Back to machines'));
      await tester.pumpAndSettle();
      expect(find.text('Machines'), findsOneWidget);
      await tester.tap(find.text('Log out'));
      await tester.pumpAndSettle();
      expect(registry.loggedOut, isTrue);
      expect(find.text('Sign in with Google'), findsOneWidget);
    },
  );
}
