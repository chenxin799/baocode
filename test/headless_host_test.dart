import 'package:baocode/channel/account/channel_account.dart';
import 'package:baocode/channel/channel_gate.dart';
import 'package:baocode/channel/channel_setup.dart';
import 'package:baocode/images/image_tools.dart' show ImageTools;
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/l10n/app_localizations.dart';
import 'package:baocode/main.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/remote/local_tools.dart';
import 'package:baocode/remote/port_forwards.dart';
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/usage/usage_tools.dart' show UsageTools;
import 'package:baocode/workbench.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The channel gate, counting the languages it was asked to find in.
class _CountingGate extends ChannelGate {
  _CountingGate()
    : super(
        setup: null,
        setupStore: MemoryChannelSetupStore(),
        accountStore: MemoryChannelAccountStore(),
        fetch: (_) async => null,
        makeAccount: (_) => throw UnimplementedError(),
      );

  final found = <String>[];

  @override
  Future<void> find(String language) async {
    found.add(language);
  }
}

/// The port forwards, counting their watches.
class _CountingForwards extends PortForwards {
  int watches = 0;

  @override
  void watch() {
    watches++;
    super.watch();
  }
}

/// What the app's own tools registered, cleared between tests.
void _clearTools() {
  for (final name in [
    LocalTools.run,
    LocalTools.push,
    LocalTools.pull,
    LocalTools.forward,
    ImageTools.name,
    UsageTools.report,
    UsageTools.prices,
  ]) {
    ClaudeSdkTools.unregister(name);
  }
  ClaudeSdkTools.instruct(LocalTools.feature, null);
}

/// The locales passed to pumped apps (theirs to dispose: the app keeps
/// none it was given).
final _locales = <AppLocale>[];

Future<void> _pumpApp(
  WidgetTester tester, {
  required String localeSetting,
}) async {
  tester.view.physicalSize = const Size(1200, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final locale = AppLocale(storage: MemoryLocaleStorage(localeSetting));
  _locales.add(locale);
  await tester.pumpWidget(
    BaoCodeApp(workspace: Workspace(), appLocale: locale),
  );
  await tester.pump();
}

/// Its timers stopped with it.
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
}

void main() {
  final previousGate = ChannelGate.current;
  final previousForwards = PortForwards.instance;

  setUp(_clearTools);

  tearDown(() {
    AppPlatform.debugHeadless = null;
    final gate = ChannelGate.current;
    if (gate != null && !identical(gate, previousGate)) gate.dispose();
    ChannelGate.current = previousGate;
    if (!identical(PortForwards.instance, previousForwards)) {
      PortForwards.instance.dispose();
    }
    PortForwards.instance = previousForwards;
    for (final locale in _locales) {
      locale.dispose();
    }
    _locales.clear();
    _clearTools();
  });

  // First, before anything else has shown the image tool: headless
  // mounts no workbench, yet the gate is read and the tools start.
  testWidgets('headless: no workbench, gate and tools started', (
    tester,
  ) async {
    AppPlatform.debugHeadless = true;
    final gate = ChannelGate.current = _CountingGate();
    final forwards = PortForwards.instance = _CountingForwards();
    await _pumpApp(tester, localeSetting: 'zh-cn');
    expect(find.byType(Workbench), findsNothing);
    expect(find.text('Open a project folder'), findsNothing);
    expect(gate.found, ['zh'], reason: 'the gate read in the locale');
    expect(forwards.watches, 1, reason: 'the forwards watched, once');
    expect(
      ClaudeSdkTools.called('mcp__baocode__${LocalTools.run}'),
      isNotNull,
      reason: 'the local tools registered',
    );
    expect(
      ClaudeSdkTools.called('mcp__baocode__${LocalTools.forward}'),
      isNotNull,
    );
    expect(
      ClaudeSdkTools.called('mcp__baocode__${ImageTools.name}'),
      isNotNull,
      reason: 'the image tool shown',
    );
    await _unmount(tester);
  });

  testWidgets('desktop: workbench alone starts them, never twice', (
    tester,
  ) async {
    AppPlatform.debugHeadless = false;
    final gate = ChannelGate.current = _CountingGate();
    final forwards = PortForwards.instance = _CountingForwards();
    await _pumpApp(tester, localeSetting: 'en');
    await tester.pump();
    expect(find.byType(Workbench), findsOneWidget);
    expect(
      gate.found,
      isEmpty,
      reason: 'the headless start did not run on the desktop',
    );
    expect(
      forwards.watches,
      1,
      reason: 'the workbench watched them, once only',
    );
    await _unmount(tester);
  });

  test('the headless starts: gate language and every tool', () {
    final gate = ChannelGate.current = _CountingGate();
    final calls = <String>[];
    AppLocalizations Function()? l10nOf;
    void start({required String language}) {
      final locale = AppLocale(storage: MemoryLocaleStorage(language));
      _locales.add(locale);
      startHeadlessBackends(
        locale: locale,
        browser: () async {
          calls.add('browser');
        },
        image: () => calls.add('image'),
        usage: () => calls.add('usage'),
        local: ({required l10n}) {
          calls.add('local');
          l10nOf = l10n;
        },
        forwards: () => calls.add('forwards'),
      );
    }

    start(language: 'zh-cn');
    expect(calls, ['browser', 'image', 'usage', 'local', 'forwards']);
    expect(gate.found, ['zh']);
    expect(
      l10nOf!().runtimeType,
      lookupAppLocalizations(const Locale('zh', 'CN')).runtimeType,
      reason: 'local l10n in the locale',
    );

    calls.clear();
    start(language: 'en');
    expect(calls, ['browser', 'image', 'usage', 'local', 'forwards']);
    expect(gate.found, ['zh', 'en']);
    expect(
      l10nOf!().runtimeType,
      lookupAppLocalizations(const Locale('en')).runtimeType,
    );
  });
}
