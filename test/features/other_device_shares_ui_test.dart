import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:folders/core/services/remote/remote_fs.dart';
import 'package:folders/core/services/remote/remote_places.dart';
import 'package:folders/core/services/remote/remote_pool.dart';
import 'package:folders/core/services/remote/remote_registry.dart';
import 'package:folders/core/services/remote/remote_secrets_store.dart';
import 'package:folders/features/clipboard/remote_clipboard.dart';
import 'package:folders/features/explorer_tabs/explorer_tabs.dart';
import 'package:folders/features/explorer_tabs/tabbed_explorer.dart';
import 'package:folders/features/file_explorere/bloc/file_explorer_bloc.dart';
import 'package:folders/features/network/screens/file_server_screen.dart';
import 'package:folders/features/network/wifi_sharing.dart';
import 'package:folders/features/remote/place_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_remote.dart';
import '../support/themed_app.dart';

/// Opening what another device shares: "Add a place" set to it, with the
/// address as that device shows it, and Wi-Fi sharing's way there.
void main() {
  late MemoryRemoteSecretStore secrets;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ExplorerTabs.instance.reset();
    RemoteClipboard.reset();
    RemoteProtocols.clear();
    secrets = MemoryRemoteSecretStore();
    RemotePlaces.instance.reset(secretStore: secrets);
    RemotePool.instance = RemotePool(closeIdle: false);
  });

  tearDown(() async {
    ExplorerTabs.instance.reset();
    await RemotePool.instance.closeAll();
    RemoteProtocols.clear();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 60 && !done(); i++) {
      await settle(tester);
    }
    await settle(tester);
  }

  Future<void> tapIn(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
  }

  void bigScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  bool chosen(WidgetTester tester, RemoteProtocol protocol) =>
      tester.widget<ChoiceChip>(find.byKey(ValueKey('protocol-${protocol.name}'))).selected;

  group('an address as the other device shows it', () {
    test('taken apart', () {
      final ftp = splitAddress(' ftp://me@192.168.1.20:2121/Photos/2026 ')!;
      expect((ftp.protocol, ftp.web, ftp.host, ftp.port, ftp.folder, ftp.user),
          (RemoteProtocol.ftp, false, '192.168.1.20', 2121, '/Photos/2026', 'me'));
      final sftp = splitAddress('sftp://nas.local')!;
      expect((sftp.protocol, sftp.port, sftp.folder, sftp.user), (RemoteProtocol.sftp, null, '/', ''));
      expect(splitAddress('smb://server/Public%20Files')!.folder, '/Public Files');
      final web = splitAddress('http://192.168.1.20:8080')!;
      expect((web.protocol, web.web, web.port), (null, true, 8080));
      expect(splitAddress('192.168.1.20'), isNull);
      expect(splitAddress('ftp://'), isNull);
    });
  });

  group('Add a place', () {
    RemoteConnection? saved;

    Future<void> openEditor(WidgetTester tester, {RemoteProtocol? protocol}) async {
      bigScreen(tester);
      registerRemoteProtocols();
      saved = null;
      await tester.pumpWidget(themedApp(Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async => saved = await showPlaceEditor(context, protocol: protocol),
            child: const Text('Add'),
          ),
        ),
      )));
      await tester.tap(find.text('Add'));
      await until(tester, () => find.byType(PlaceEditor).evaluate().isNotEmpty);
    }

    Future<void> save(WidgetTester tester) async {
      await tapIn(tester, find.byKey(const ValueKey('save-place')));
      await until(tester, () => find.byType(PlaceEditor).evaluate().isEmpty);
    }

    testWidgets('starts as the kind asked for: a web share', (tester) async {
      await openEditor(tester, protocol: RemoteProtocol.http);
      expect(chosen(tester, RemoteProtocol.http), isTrue);
      expect(find.text('Web share (HTTP)'), findsOneWidget);
      expect(find.text("Another device's Wi-Fi sharing, or a web server's file list"), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('field-host')), 'http://192.168.1.20:8080/Shared');
      await save(tester);
      expect(saved!.protocol, RemoteProtocol.http);
      expect(saved!.host, 'http://192.168.1.20:8080/Shared', reason: 'web places keep the whole address');
      expect(saved!.port, isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets("an FTP address pasted: an FTP place, in the address's parts", (tester) async {
      await openEditor(tester, protocol: RemoteProtocol.http);
      await tester.enterText(find.byKey(const ValueKey('field-host')), 'ftp://explorer@192.168.1.20:2121/Photos');
      await tester.pump();
      expect(chosen(tester, RemoteProtocol.ftp), isTrue);
      expect(chosen(tester, RemoteProtocol.http), isFalse);
      await tester.enterText(find.byKey(const ValueKey('field-password')), 'abc234');
      await save(tester);
      expect(saved!.protocol, RemoteProtocol.ftp);
      expect((saved!.host, saved!.port, saved!.rootPath, saved!.username), ('192.168.1.20', 2121, '/Photos', 'explorer'));
      expect(saved!.name, '192.168.1.20');
      expect(await secrets.readAll(saved!.id), {'password': 'abc234'});
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('host:port typed: the port goes in its field', (tester) async {
      await openEditor(tester, protocol: RemoteProtocol.ftp);
      await tester.enterText(find.byKey(const ValueKey('field-host')), '192.168.1.20:2121');
      await save(tester);
      expect((saved!.protocol, saved!.host, saved!.port), (RemoteProtocol.ftp, '192.168.1.20', 2121));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a web address typed for an FTP place: a web share instead', (tester) async {
      await openEditor(tester, protocol: RemoteProtocol.ftp);
      await tester.enterText(find.byKey(const ValueKey('field-host')), 'http://192.168.1.20:8080');
      await tester.pump();
      expect(chosen(tester, RemoteProtocol.http), isTrue);
      await save(tester);
      expect((saved!.protocol, saved!.host), (RemoteProtocol.http, 'http://192.168.1.20:8080'));
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('Wi-Fi sharing', () {
    // Real files: made outside the tests, whose clock is make-believe.
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('other_shares_ui');
      await File('${temp.path}/here.txt').writeAsString('here');
    });

    tearDown(() => temp.delete(recursive: true));

    testWidgets('offers to open another device\'s share, as a web share or FTP', (tester) async {
      bigScreen(tester);
      registerRemoteProtocols();
      await tester.pumpWidget(themedApp(FileServerScreen(initialFolder: temp.path, offerOtherShares: true)));
      await settle(tester);
      expect(find.text("Open another device's share"), findsOneWidget);

      await tapIn(tester, find.byKey(const ValueKey('open-ftp-share')));
      await until(tester, () => find.byType(PlaceEditor).evaluate().isNotEmpty);
      expect(chosen(tester, RemoteProtocol.ftp), isTrue);
      await tester.pumpWidget(const SizedBox());

      // Not where there's no explorer to open it in.
      await tester.pumpWidget(themedApp(FileServerScreen(initialFolder: temp.path)));
      await settle(tester);
      expect(find.text("Open another device's share"), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a web share saved there opens in the explorer, and stays under Network', (tester) async {
      bigScreen(tester);
      final server = FakeRemoteServer()
        ..addFile('/Holiday/beach.jpg', 'jpg')
        ..addFile('/notes.txt', 'notes');
      registerFakeProtocol({'': server}, protocol: RemoteProtocol.http, label: 'Web share (HTTP)', defaultPort: null);
      await tester.pumpWidget(themedApp(TabbedExplorer(startFolder: temp.path)));
      await until(tester, () => find.text('here.txt').evaluate().isNotEmpty);
      final explorer = BlocProvider.of<FileExplorerBloc>(tester.element(find.text('here.txt').first));
      final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);

      final done = openWifiSharing(navigator, explorer: explorer);
      await until(tester, () => find.byType(FileServerScreen).evaluate().isNotEmpty);
      await tapIn(tester, find.byKey(const ValueKey('open-web-share')));
      await until(tester, () => find.byType(PlaceEditor).evaluate().isNotEmpty);
      await tester.enterText(find.byKey(const ValueKey('field-host')), '192.168.1.20:8080');
      // The stand-in server's.
      await tester.enterText(find.byKey(const ValueKey('field-password')), 'secret');
      await tapIn(tester, find.byKey(const ValueKey('save-place')));
      await until(tester, () => find.text('Holiday').evaluate().isNotEmpty);
      await done;

      expect(find.byType(FileServerScreen), findsNothing);
      final state = explorer.state as FileExplorerLoaded;
      final place = RemotePlaces.instance.places.single;
      expect(state.path, RemotePaths.build(place.id, '/'));
      expect(find.text('Holiday'), findsWidgets);
      expect(find.text('notes.txt'), findsWidgets);
      // Under Network in the sidebar, by its address.
      expect(find.text('192.168.1.20:8080'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
