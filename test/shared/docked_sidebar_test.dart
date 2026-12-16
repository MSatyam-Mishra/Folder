import 'dart:io';

import 'package:folders/core/platform/explorer_paths.dart';
import 'package:folders/core/theme/app_style.dart';
import 'package:folders/features/file_explorere/bloc/file_explorer_bloc.dart';
import 'package:folders/features/file_explorere/screens/file_explorer_screen.dart';
import 'package:folders/shared/layout/adaptive_layout.dart';
import 'package:folders/shared/layout/sidebar_width.dart';
import 'package:folders/shared/ui/app_ui.dart';
import 'package:folders/shared/widgets/main_drawer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/themed_app.dart';

/// The sidebar docked beside the files: part of the window, its rows in one
/// rhythm.
void main() {
  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('docked_sidebar_test');
    ExplorerPaths.startFolder = root.path;
  });

  tearDown(() async {
    ExplorerPaths.startFolder = null;
    SidebarWidth.instance.value = SidebarWidth.usual;
    await root.delete(recursive: true);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> open(WidgetTester tester, AppStyle style) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(themedApp(const FileExplorerScreen(), style: style));
    await settle(tester);
    final bloc = BlocProvider.of<FileExplorerBloc>(tester.element(find.byType(Scaffold).first));
    for (var i = 0; i < 40 && bloc.state is! FileExplorerLoaded; i++) {
      await settle(tester);
    }
    await settle(tester);
  }

  Finder inSidebar(Finder matching) => find.descendant(of: find.byType(DockedSidebar), matching: matching);

  testWidgets('iOS: the sidebar is part of the window, from edge to edge, with no corners, shadow or rim',
      (tester) async {
    await open(tester, AppStyle.ios);

    expect(tester.getRect(find.byType(DockedSidebar)), const Rect.fromLTWH(0, 0, SidebarWidth.usual, 800));
    final pane = tester.widget<GlassPane>(inSidebar(find.byType(GlassPane)));
    expect(pane.flat, isTrue);
    expect(tester.getRect(inSidebar(find.byType(GlassPane))), tester.getRect(find.byType(DockedSidebar)));
    expect(
      inSidebar(find.byWidgetPredicate((w) => w is CustomPaint && w.foregroundPainter is GlassRimPainter)),
      findsNothing,
    );
    expect(
      inSidebar(find.byWidgetPredicate(
        (w) => w is DecoratedBox && w.decoration is BoxDecoration && (w.decoration as BoxDecoration).boxShadow != null,
      )),
      findsNothing,
    );
    // A line where it meets the page, as below the top bar.
    final edge = tester.widget<DecoratedBox>(find.descendant(
      of: find.byType(DockedSidebar),
      matching: find.byWidgetPredicate((w) =>
          w is DecoratedBox &&
          w.decoration is BoxDecoration &&
          ((w.decoration as BoxDecoration).border as Border?)?.right.style == BorderStyle.solid),
    ).first);
    expect(((edge.decoration as BoxDecoration).border! as Border).left, BorderSide.none);
    expect(tester.takeException(), isNull);
  });

  for (final style in [AppStyle.standard, AppStyle.ios]) {
    testWidgets("${style.name}: the header is one line, its line meeting the top bar's", (tester) async {
      await open(tester, style);

      expect(inSidebar(find.text('Folders')), findsOneWidget);
      expect(find.text('Files, viewers and tools'), findsNothing);

      final header = tester.getRect(find.descendant(of: find.byType(MainDrawerContent), matching: find.byType(Divider)).first);
      final bar = tester.getRect(find.descendant(
        of: find.byType(AppTopBarScaffold),
        matching: find.byWidgetPredicate((w) => w is SizedBox && w.height == AppTopBarScaffold.defaultBarHeight),
      ).first);
      // The bar draws its line on its last row of pixels.
      expect(header.bottom, bar.bottom);
      expect(header.height, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('every row is one line, the same height; what a row is for shows on hover', (tester) async {
    await open(tester, AppStyle.ios);

    final rows = inSidebar(find.byType(AppSidebarItem)).evaluate().toList();
    expect(rows.length, greaterThan(3));
    final heights = {for (final row in rows) tester.getSize(find.byElementPredicate((e) => e == row)).height};
    expect(heights, hasLength(1), reason: 'rows of one height: $heights');

    final add = find.ancestor(of: find.text('Add a place'), matching: find.byType(AppSidebarItem));
    expect(tester.getSize(add).height, heights.single);
    expect(find.text('SFTP, FTP, WebDAV and more'), findsNothing);
    expect(find.byTooltip('SFTP, FTP, WebDAV and more'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
