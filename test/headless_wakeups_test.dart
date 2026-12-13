import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/main.dart';
import 'package:baocode/platform/app_platform.dart';
import 'package:baocode/workbench.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/workspace/workspace.dart';

/// Counts the workbench's scans and resume refreshes, without the
/// catalog reads behind them.
class _CountingWorkspace extends Workspace {
  _CountingWorkspace()
    : super(projects: const [Project('baocode', '~/code/baocode')]);

  int scans = 0;
  int refreshes = 0;

  @override
  Future<void> refreshIfChanged(
    Future<DateTime?> Function(String path) modified,
  ) async {
    scans++;
  }

  @override
  Future<void> refresh() async {
    refreshes++;
  }
}

Future<_CountingWorkspace> _pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final workspace = _CountingWorkspace();
  await tester.pumpWidget(BaoCodeApp(workspace: workspace));
  await tester.pump();
  return workspace;
}

/// Its timers stopped with it.
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
}

/// The project heading's text in the sidebar: a new widget instance for
/// each build of the rows that hold it.
Widget _sidebarHeading(WidgetTester tester) => tester
    .widgetList<Text>(
      find
          .descendant(
            of: find.byType(Sidebar),
            matching: find.text('baocode'),
          )
          .first,
    )
    .single;

void main() {
  testWidgets('desktop: the session scan runs every fifteen seconds', (
    tester,
  ) async {
    final workspace = await _pumpApp(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    workspace
      ..scans = 0
      ..refreshes = 0;
    await tester.pump(const Duration(seconds: 15));
    expect(workspace.scans, greaterThanOrEqualTo(1));
    final scans = workspace.scans;
    await tester.pump(const Duration(seconds: 15));
    expect(workspace.scans, greaterThan(scans));
    await _unmount(tester);
  });

  // Headless there is no workbench at all (Stash #15 AC1), so neither
  // its scan timer nor its resume refresh is ever armed there.
  testWidgets('headless: no workbench, so no scan and no resume refresh', (
    tester,
  ) async {
    AppPlatform.debugHeadless = true;
    addTearDown(() => AppPlatform.debugHeadless = null);
    final workspace = await _pumpApp(tester);
    workspace
      ..scans = 0
      ..refreshes = 0;
    expect(find.byType(Workbench), findsNothing);
    await tester.pump(const Duration(minutes: 1));
    expect(workspace.scans, 0, reason: 'the scan never arms headless');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(workspace.refreshes, 0, reason: 'no workbench to refresh');
    await _unmount(tester);
  });

  testWidgets('desktop: the sidebar clock rebuilds the rows each minute', (
    tester,
  ) async {
    await _pumpApp(tester);
    await tester.pump(const Duration(seconds: 59));
    final before = _sidebarHeading(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(
      identical(_sidebarHeading(tester), before),
      isFalse,
      reason: 'the minute clock rebuilt the rows',
    );
    await _unmount(tester);
  });

  testWidgets('headless: no sidebar to rebuild', (tester) async {
    AppPlatform.debugHeadless = true;
    addTearDown(() => AppPlatform.debugHeadless = null);
    await _pumpApp(tester);
    expect(find.byType(Sidebar), findsNothing);
    await tester.pump(const Duration(minutes: 2));
    expect(find.byType(Sidebar), findsNothing);
    await _unmount(tester);
  });
}
