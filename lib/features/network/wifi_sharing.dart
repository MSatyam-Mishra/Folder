import 'package:folders/core/platform/explorer_paths.dart';
import 'package:folders/features/file_explorere/bloc/file_explorer_bloc.dart';
import 'package:folders/features/network/screens/file_server_screen.dart';
import 'package:flutter/material.dart';

/// Opens Wi-Fi sharing on [navigator], as the drawer and the Toolbox do: at
/// the folder [explorer] shows, or the user's own folder when it shows none
/// (or a virtual one, like This PC). Once it closes, the folder shows what
/// other devices uploaded, or [explorer] opens the other device's share
/// chosen there.
Future<void> openWifiSharing(NavigatorState navigator, {FileExplorerBloc? explorer}) async {
  final current = explorer?.state;
  final folder = current is FileExplorerLoaded && ExplorerPaths.isLocal(current.path)
      ? current.path
      : ExplorerPaths.userFolder;
  final opened = await navigator.push<String>(
    MaterialPageRoute(
      builder: (_) => FileServerScreen(initialFolder: folder, offerOtherShares: explorer != null),
    ),
  );
  if (explorer == null || explorer.isClosed) return;
  if (opened != null) {
    explorer.add(LoadDirectory(opened));
    return;
  }
  final now = explorer.state;
  if (now is FileExplorerLoaded) explorer.add(LoadDirectory(now.path));
}
