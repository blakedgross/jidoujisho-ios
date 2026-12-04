import 'dart:async';

import 'package:flutter/material.dart';
import 'package:yuuna/src/utils/misc/mokuro_drive_files.dart';

/// Account-scoped starting folder, or My Drive when the ID is `root`.
typedef MokuroDriveLocation = ({String id, String name});

/// Selects a Mokuro HTML file from the authenticated user's Drive.
class MokuroDrivePicker extends StatefulWidget {
  /// Creates a picker that opens a preferred or starred Drive folder.
  const MokuroDrivePicker({
    required this.drive,
    required this.preferred,
    required this.savePreferred,
    super.key,
  });

  /// The authenticated Drive client. The caller owns its lifetime.
  final MokuroDriveFiles drive;

  /// Previously selected starting location for this Google account.
  final MokuroDriveLocation? preferred;

  /// Saves an explicit starting location, independently of Google Drive stars.
  final Future<void> Function(MokuroDriveLocation) savePreferred;

  @override
  State<MokuroDrivePicker> createState() => _MokuroDrivePickerState();
}

class _MokuroDrivePickerState extends State<MokuroDrivePicker> {
  static const _root = (id: 'root', name: 'My Drive');
  final _folders = <MokuroDriveLocation>[_root];
  late MokuroDriveLocation? _preferred = widget.preferred;
  bool _showStarred = false;
  bool _updatingPreferred = false;
  final _entries = <MokuroDriveFile>[];
  String? _nextPage;
  String? _error;
  bool _loading = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_openStartingFolder());
  }

  Future<void> _openStartingFolder() async {
    final request = ++_request;
    setState(() => _loading = true);
    final saved = _preferred;
    try {
      if (saved != null && saved.id != _root.id) {
        final found = await widget.drive.folder(saved.id);
        if (found != null && mounted && request == _request) {
          _folders.add((id: found.id, name: found.name));
        }
      } else if (saved == null) {
        String? next;
        final seen = <String>{};
        do {
          final page = await widget.drive.listStarred(pageToken: next);
          if (!mounted || request != _request) {
            return;
          }
          final folder = page.entries.firstOrNull;
          if (folder != null) {
            _folders.add((id: folder.id, name: folder.name));
            break;
          }
          next = page.nextPageToken;
        } while (next != null && seen.add(next));
      }
    } catch (_) {
      // An unavailable shortcut must not prevent browsing My Drive.
    }
    if (mounted && request == _request) {
      await _load();
    }
  }

  void _jumpToRoot({bool starred = false}) {
    _folders
      ..clear()
      ..add(_root);
    _showStarred = starred;
    unawaited(_load());
  }

  Future<void> _setStartingFolder() async {
    final folder = _folders.last;
    final next = _preferred?.id == folder.id && folder.id != _root.id
        ? _root
        : folder;
    setState(() => _updatingPreferred = true);
    try {
      await widget.savePreferred(next);
      if (mounted) {
        setState(() => _preferred = next);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Drive picker will start in ${next.name}.'),
        ));
      }
    } on Exception {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Could not save the starting folder.'),
        ));
      }
    } finally {
      if (mounted) {
        setState(() => _updatingPreferred = false);
      }
    }
  }

  Future<void> _load({bool append = false}) async {
    final request = ++_request;
    final pageToken = append ? _nextPage : null;
    setState(() {
      _loading = true;
      _error = null;
      if (!append) {
        _entries.clear();
        _nextPage = null;
      }
    });
    try {
      final page = _showStarred && _folders.length == 1
          ? await widget.drive.listStarred(pageToken: pageToken)
          : await widget.drive.list(
              folderId: _folders.last.id,
              pageToken: pageToken,
            );
      if (!mounted || request != _request) {
        return;
      }
      setState(() {
        _entries.addAll(page.entries);
        _nextPage = page.nextPageToken;
      });
    } catch (error) {
      if (mounted && request == _request) {
        setState(() => _error = error is FormatException
            ? error.message
            : 'Could not load Google Drive. Check your connection and try again.');
      }
    } finally {
      if (mounted && request == _request) {
        setState(() => _loading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('Choose Mokuro HTML from Drive'),
          actions: [
            IconButton(
              tooltip: 'My Drive',
              icon: const Icon(Icons.cloud_outlined),
              onPressed: () => _jumpToRoot(),
            ),
            IconButton(
              tooltip: 'Starred Drive folders',
              icon: const Icon(Icons.star_border),
              onPressed: () => _jumpToRoot(starred: true),
            ),
            IconButton(
              tooltip: 'Cancel',
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.of(context).pop(),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ListTile(
                title: Text(
                  _showStarred && _folders.length == 1
                      ? 'Starred folders'
                      : _folders.last.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(_showStarred && _folders.length == 1
                    ? 'Star folders in Google Drive to show them here.'
                    : 'Select a Mokuro HTML file to download.'),
                trailing: _showStarred && _folders.length == 1
                    ? null
                    : IconButton(
                        tooltip: _preferred?.id == _folders.last.id
                            ? 'Starting folder'
                            : 'Use as starting folder',
                        icon: Icon(_preferred?.id == _folders.last.id
                            ? Icons.push_pin
                            : Icons.push_pin_outlined),
                        onPressed: _updatingPreferred ? null : _setStartingFolder,
                      ),
                leading: _folders.length > 1
                    ? IconButton(
                        tooltip: 'Parent folder',
                        icon: const Icon(Icons.arrow_upward),
                        onPressed: () {
                          _folders.removeLast();
                          unawaited(_load());
                        },
                      )
                    : const Icon(Icons.cloud_outlined),
              ),
              if (_loading) const LinearProgressIndicator(),
              Expanded(
                child: ListView.builder(
                  key: ValueKey((_showStarred, _folders.last.id)),
                  itemCount: _entries.length + 1,
                  itemBuilder: (context, index) {
                    if (index == _entries.length) {
                      return _footer();
                    }
                    final entry = _entries[index];
                    return ListTile(
                      leading: Icon(entry.isFolder
                          ? Icons.folder_outlined : Icons.description_outlined),
                      title: Text(entry.name),
                      trailing: entry.isFolder
                          ? Icon(entry.starred ? Icons.star : Icons.chevron_right)
                          : null,
                      onTap: () {
                        if (entry.isFolder) {
                          _folders.add((id: entry.id, name: entry.name));
                          unawaited(_load());
                        } else {
                          Navigator.of(context).pop(entry);
                        }
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      );

  Widget _footer() {
    if (_loading) {
      return const SizedBox.shrink();
    }
    final error = _error;
    if (error != null) {
      return ListTile(
        title: Text(error),
        trailing: TextButton(
          onPressed: () => _load(append: _nextPage != null),
          child: const Text('Retry'),
        ),
      );
    }
    if (_nextPage != null) {
      return TextButton(onPressed: () => _load(append: true), child: const Text('Load more'));
    }
    return _entries.isEmpty
        ? ListTile(title: Text(_showStarred && _folders.length == 1
            ? 'No starred folders. Star a folder in Google Drive to use it here.'
            : 'No folders or Mokuro HTML files here.'))
        : const SizedBox.shrink();
  }
}
