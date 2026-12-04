import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:filesystem_picker/filesystem_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:intl/intl.dart';
import 'package:material_floating_search_bar/material_floating_search_bar.dart';
import 'package:network_to_file_image/network_to_file_image.dart';
import 'package:path_provider/path_provider.dart';
import 'package:subtitle/subtitle.dart';
import 'package:yuuna/media.dart';
import 'package:yuuna/models.dart';
import 'package:yuuna/pages.dart';
import 'package:yuuna/src/pages/implementations/mokuro_drive_picker.dart';
import 'package:yuuna/utils.dart';
import 'package:yuuna/src/utils/misc/mokuro_archive_web_scope.dart';
import 'package:yuuna/src/utils/misc/mokuro_background_download.dart';
import 'package:yuuna/src/utils/misc/mokuro_drive_account.dart';
import 'package:yuuna/src/utils/misc/mokuro_drive_download.dart';
import 'package:yuuna/src/utils/misc/mokuro_drive_files.dart';
import 'package:yuuna/src/utils/misc/mokuro_progress_sync.dart';
import 'package:yuuna/src/utils/misc/mokuro_volume_archive.dart';
import 'package:path/path.dart' as path;
import 'package:collection/collection.dart';

enum _MokuroImport { browse, folder, archive, driveHtml, driveZipLink, downloads }

/// A media source that allows the user to read manga processed by Mokuro.
class ReaderMokuroSource extends ReaderMediaSource {
  /// Define this media source.
  ReaderMokuroSource._privateConstructor()
      : super(
          uniqueKey: 'reader_mokuro',
          sourceName: 'Mokuro',
          description:
              'Read manga volumes pre-processed as a single HTML file via Mokuro.',
          icon: Icons.dashboard_outlined,
          implementsSearch: false,
          implementsHistory: true,
          overridesAutoImage: true,
        );

  /// Get the singleton instance of this media type.
  static ReaderMokuroSource get instance => _instance;

  static final ReaderMokuroSource _instance =
      ReaderMokuroSource._privateConstructor();

  static const _driveAccountKey = 'drive_progress_account';
  final _driveAccount = MokuroDriveAccount.instance;
  late final _downloads = MokuroBackgroundDownload();
  ({Directory directory, File? volume})? _downloaded;
  Future<void>? _driveFlush;
  DateTime? _nextDriveFlush;

  @override
  Future<void> prepareResources() => _driveAccount.prepareConfiguration();

  /// Whether this build includes Google OAuth configuration.
  bool get driveProgressAvailable => _driveAccount.isConfigured;

  Map? get _savedDriveAccount =>
      getPreference<Map?>(key: _driveAccountKey, defaultValue: null);

  /// Sign-in identity used to isolate cached bookmarks and pending writes.
  String? get driveProgressAccountId =>
      driveProgressAvailable ? (_savedDriveAccount?['id'] as String?) : null;

  /// Email displayed in the Mokuro connection settings.
  String? get driveProgressEmail =>
      driveProgressAvailable ? (_savedDriveAccount?['email'] as String?) : null;

  /// Durable local bookmarks and Google Drive transport for this source.
  late final driveProgress = MokuroProgressSync(
    read: (key) => getPreference<String?>(key: key, defaultValue: null),
    write: (key, value) => setPreference<String>(key: key, value: value),
    tokenFor: (account) async {
      if (driveProgressAccountId != account) {
        return null;
      }
      final session = await _driveAccount.restore();
      if (session?.accountId != account || driveProgressAccountId != account) {
        return null;
      }
      return session!.accessToken();
    },
  );

  /// Enables Drive progress after the Google consent flow completes.
  Future<void> connectDriveProgress() async {
    final session = await _driveAccount.connect();
    if (session != null) {
      await setPreference<Map>(
        key: _driveAccountKey,
        value: {'id': session.accountId, 'email': session.email},
      );
      flushDriveProgress(immediate: true);
    }
  }

  /// Stops synchronizing without deleting either local or remote bookmarks.
  Future<void> disconnectDriveProgress() async {
    await deletePreference(key: _driveAccountKey);
    await _driveAccount.disconnect();
  }

  /// At most one flush in flight. An offline upload stays in the Hive outbox.
  void flushDriveProgress({bool immediate = false}) {
    final account = driveProgressAccountId;
    if (account == null || _driveFlush != null ||
        !driveProgress.hasPending(account)) {
      return;
    }
    final now = DateTime.now();
    if (!immediate && (_nextDriveFlush?.isAfter(now) ?? false)) {
      return;
    }
    _nextDriveFlush = now.add(const Duration(seconds: 12));
    _driveFlush = driveProgress.flush(account).catchError((Object _) {
      debugPrint('Could not upload Mokuro progress; it is still saved locally.');
    }).whenComplete(() => _driveFlush = null);
  }

  @override
  double get aspectRatio => 257 / 364;

  /// Generate a media item given required parameters.
  MediaItem generateMediaItem({
    required String title,
    required String imageUrl,
    required String url,
    required int pageCount,
  }) {
    return MediaItem(
      mediaIdentifier: url,
      imageUrl: imageUrl,
      title: title,
      position: 0,
      duration: pageCount,
      mediaTypeIdentifier: mediaType.uniqueKey,
      mediaSourceIdentifier: uniqueKey,
      canDelete: true,
      canEdit: true,
    );
  }

  @override
  Future<void> onSearchBarTap({
    required BuildContext context,
    required WidgetRef ref,
    required AppModel appModel,
  }) async {
    showDialog(
      context: context,
      builder: (context) => const MokuroCatalogDialogPage(),
    );
  }

  @override
  BaseSourcePage buildLaunchPage({
    MediaItem? item,
  }) {
    return MokuroCatalogBrowsePage(item: item, catalog: null);
  }

  @override
  BasePage buildHistoryPage({MediaItem? item}) {
    return const ReaderMokuroHistoryPage();
  }

  @override
  List<Widget> getActions({
    required BuildContext context,
    required WidgetRef ref,
    required AppModel appModel,
  }) {
    return [
      buildTweaksButton(context: context, ref: ref, appModel: appModel),
      buildCatalogButton(context: context, ref: ref, appModel: appModel),
      buildOpenLinkButton(context: context, ref: ref, appModel: appModel),
      buildPickFileButton(context: context, ref: ref, appModel: appModel),
    ];
  }

  /// Tweaks bar action.
  Widget buildTweaksButton(
      {required BuildContext context,
      required WidgetRef ref,
      required AppModel appModel}) {
    return FloatingSearchBarAction(
      showIfOpened: true,
      child: JidoujishoIconButton(
        size: Theme.of(context).textTheme.titleLarge?.fontSize,
        tooltip: t.tweaks,
        icon: Icons.tune,
        onTap: () {
          showDialog(
            context: context,
            builder: (context) => const MokuroSettingsDialogPage(),
          );
        },
      ),
    );
  }

  /// Menu bar action.
  Widget buildCatalogButton(
      {required BuildContext context,
      required WidgetRef ref,
      required AppModel appModel}) {
    return FloatingSearchBarAction(
      showIfOpened: true,
      child: JidoujishoIconButton(
        size: Theme.of(context).textTheme.titleLarge?.fontSize,
        tooltip: t.catalogs,
        icon: Icons.collections_bookmark,
        onTap: () async {
          showDialog(
            context: context,
            builder: (context) => const MokuroCatalogDialogPage(),
          );
        },
      ),
    );
  }

  /// Menu bar action.
  Widget buildOpenLinkButton(
      {required BuildContext context,
      required WidgetRef ref,
      required AppModel appModel}) {
    final navigator = Navigator.of(context);
    return FloatingSearchBarAction(
      showIfOpened: true,
      child: JidoujishoIconButton(
        size: Theme.of(context).textTheme.titleLarge?.fontSize,
        tooltip: t.open_url,
        icon: Icons.add_link,
        onTap: () async {
          await showDialog(
            context: context,
            builder: (context) => MokuroLinkDialogPage(
              onRead: (url) async {
                await Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (context) => MokuroCatalogBrowsePage(
                      item: null,
                      catalog: MokuroCatalog(
                        name: '',
                        url: url.toString(),
                        order: -1,
                      ),
                    ),
                  ),
                );

                navigator.pop();
              },
            ),
          );
        },
      ),
    );
  }

  /// Menu bar action.
  Widget buildPickFileButton(
      {required BuildContext context,
      required WidgetRef ref,
      required AppModel appModel}) {
    return FloatingSearchBarAction(
      showIfOpened: true,
      child: JidoujishoIconButton(
        size: Theme.of(context).textTheme.titleLarge?.fontSize,
        tooltip: t.pick_file,
        icon: Icons.upload_file,
        onTap: () async {
          launchFilePicker(
            context: context,
            ref: ref,
            appModel: appModel,
          );
        },
      ),
    );
  }

  /// Native picker for importing a folder and its images into app storage.
  static const MethodChannel _folderImportChannel =
      MethodChannel('app.arianneorpilla.yuuna/folder_import');

  /// Let the user pick a volume's folder from a system document provider and
  /// bring it into the app's Documents/Mokuro folder.
  /// Returns the local folder, or null if cancelled or the import failed.
  Future<Directory?> importFolderFromFiles({
    required BuildContext context,
    required AppModel appModel,
  }) async {
    /// The picker covers this; it shows while the folder is copied.
    final navigator = Navigator.of(context, rootNavigator: true);
    final progress = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: !Platform.isAndroid,
        child: AlertDialog(
          content: Row(
            children: [
              const CircularProgressIndicator(),
              const SizedBox(width: 24),
              Expanded(child: Text(t.import_in_progress)),
            ],
          ),
        ),
      ),
    );
    unawaited(navigator.push(progress));

    try {
      String? folder = await _folderImportChannel.invokeMethod<String>(
        'importFolder',
        {
          'destination':
              path.join(appModel.sharedDocumentsDirectory.path, 'Mokuro'),
        },
      );
      return folder == null ? null : Directory(folder);
    } on PlatformException catch (e) {
      Fluttertoast.showToast(msg: e.message ?? e.code);
      return null;
    } finally {
      if (progress.isCurrent) {
        navigator.pop();
      } else if (progress.isActive) {
        navigator.removeRoute(progress);
      }
    }
  }

  Future<Directory?> _importArchive(
      BuildContext context, AppModel appModel) async {
    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
      if (picked == null) {
        return null;
      }
      final pickedPath = picked.files.single.path;
      if (pickedPath == null) {
        throw const FormatException('Could not open the selected ZIP.');
      }
      if (!context.mounted) {
        return null;
      }
      final navigator = Navigator.of(context, rootNavigator: true);
      final progress = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => PopScope(
          canPop: false,
          child: AlertDialog(
            content: Row(
              children: [
                const CircularProgressIndicator(),
                const SizedBox(width: 24),
                Expanded(child: Text(t.import_in_progress)),
              ],
            ),
          ),
        ),
      );
      unawaited(navigator.push(progress));
      try {
        final destination = await _mokuroDirectory(appModel);
        return await importMokuroArchive(File(pickedPath), destination);
      } finally {
        if (progress.isActive) {
          navigator.removeRoute(progress);
        }
      }
    } on FormatException catch (error) {
      Fluttertoast.showToast(msg: error.message);
    } on PlatformException catch (error) {
      Fluttertoast.showToast(msg: error.message ?? 'Could not open the ZIP.');
    } on IOException {
      Fluttertoast.showToast(
          msg: 'Could not import the ZIP. Check available storage.');
    }
    return null;
  }

  Future<Directory> _mokuroDirectory(AppModel appModel) =>
      Directory(path.join(appModel.sharedDocumentsDirectory.path, 'Mokuro'))
          .create(recursive: true);

  Future<void> _importDriveZip(BuildContext context, WidgetRef ref,
      AppModel appModel) async {
    final link = await _askForDriveLink(context);
    if (link == null || !context.mounted) {
      return;
    }
    final Uri download;
    try {
      download = mokuroDriveDownloadUri(link);
    } on FormatException catch (error) {
      Fluttertoast.showToast(msg: error.message);
      return;
    }
    _downloads.start('Google Drive ZIP', (work) async {
      final temporary = await (await getTemporaryDirectory())
          .createTemp('mokuro-drive-');
      try {
        work.checkActive();
        final archive = File(path.join(temporary.path, 'volume.zip'));
        await downloadMokuroDriveArchive(download, archive,
            onProgress: work.bytes, registerCancel: work.registerCancel);
        work.checkActive();
        final destination = await _mokuroDirectory(appModel);
        work.checkActive();
        work.text('Checking and saving manga…');
        final directory = await importMokuroArchive(archive, destination);
        _downloaded = (directory: directory, volume: null);
      } finally {
        try {
          await temporary.delete(recursive: true);
        } on FileSystemException {
          // An OS-managed temporary file may already have been removed.
        }
      }
    });
    await _showDriveDownload(context, ref, appModel);
  }

  Future<String?> _askForDriveLink(BuildContext context) {
    var link = '';
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Import a Google Drive ZIP link'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                  'Paste a downloadable link to a ZIP containing the Mokuro HTML and its image folder. '
                  'For private files, use Import ZIP from Files instead.'),
              TextField(
                autofocus: true,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: 'Google Drive link'),
                onChanged: (value) => link = value,
                onSubmitted: (value) => Navigator.pop(context, value),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t.dialog_cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, link),
            child: Text(t.dialog_import),
          ),
        ],
      ),
    );
  }

  Future<void> _importDriveHtml(BuildContext context, WidgetRef ref,
      AppModel appModel) async {
    if (!driveProgressAvailable) {
      Fluttertoast.showToast(
          msg: 'This build is not configured for Google Drive sign-in.');
      return;
    }
    MokuroDriveFiles? drive;
    try {
      final session = await _driveAccount.connectForImport();
      if (session == null || !context.mounted) {
        return;
      }
      final files = MokuroDriveFiles(tokenFor: session.importAccessToken);
      drive = files;
      final folderKey = 'drive_start_folder_${session.accountId}';
      final stored = getPreference<Map?>(key: folderKey, defaultValue: null);
      final id = stored?['id'];
      final name = stored?['name'];
      final selected = await Navigator.of(context).push<MokuroDriveFile>(
        MaterialPageRoute(
          builder: (_) => MokuroDrivePicker(
            drive: files,
            preferred: id is String && name is String ? (id: id, name: name) : null,
            savePreferred: (folder) => setPreference<Map>(
              key: folderKey, value: {'id': folder.id, 'name': folder.name},
            ),
          ),
        ),
      );
      files.close();
      drive = null;
      if (selected == null || !context.mounted) {
        return;
      }
      if (driveProgressAccountId != session.accountId) {
        final sync = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Sync reading progress?'),
            content: Text(
                'Save your last-read page to ${session.email} so you can resume '
                'on another device. Only bookmarks are uploaded.'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Download only'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('Download and sync'),
              ),
            ],
          ),
        );
        if (sync == null || !context.mounted) {
          return;
        }
        if (sync) {
          try {
            await connectDriveProgress();
          } catch (_) {
            // Keep the requested offline import if sync could not be enabled.
          }
          if (driveProgressAccountId != session.accountId) {
            Fluttertoast.showToast(msg: 'Drive progress sync was not enabled.');
          }
        }
      }
      if (!context.mounted) {
        return;
      }
      _downloads.start(selected.name, (work) async {
        final transfer = MokuroDriveFiles(tokenFor: session.importAccessToken);
        try {
          final destination = await _mokuroDirectory(appModel);
          work.checkActive();
          final volume = await transfer.importVolume(selected, destination,
              onProgress: work.bytes, registerCancel: work.registerCancel);
          _downloaded = (directory: volume.parent, volume: volume);
        } finally {
          transfer.close();
        }
      });
      await _showDriveDownload(context, ref, appModel);
    } on FormatException catch (error) {
      Fluttertoast.showToast(msg: error.message);
    } on IOException {
      Fluttertoast.showToast(
          msg: 'Could not download the manga. Check storage and your connection.');
    } catch (_) {
      Fluttertoast.showToast(msg: 'Could not connect to Google Drive.');
    } finally {
      drive?.close();
    }
  }

  Future<void> _showDriveDownload(
      BuildContext context, WidgetRef ref, AppModel appModel) async {
    final selected = await showDialog<({Directory directory, File? volume})>(
      context: context,
      builder: (dialogContext) => ValueListenableBuilder(
        valueListenable: _downloads,
        builder: (_, status, __) => AlertDialog(
          title: const Text('Drive downloads'),
          content: status == null
              ? const Text('No Google Drive downloads yet.')
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(status.title, maxLines: 2,
                        overflow: TextOverflow.ellipsis),
                    if (status.active) ...[
                      const SizedBox(height: 12),
                      LinearProgressIndicator(value: status.fraction,
                          semanticsLabel: 'Manga download progress'),
                    ],
                    const SizedBox(height: 8),
                    Text(status.detail),
                    if (status.active && !status.canBackground)
                      const Text('Keep the app open to finish this download.'),
                  ],
                ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(status?.active == true && status!.canBackground
                  ? 'Continue in background' : 'Close'),
            ),
            if (status?.ready == true)
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, _downloaded),
                child: const Text('Open'),
              ),
          ],
        ),
      ),
    );
    if (selected == null || !context.mounted) {
      return;
    }
    final volume = selected.volume;
    if (volume != null) {
      await _openMokuroFile(volume.path, context, ref, appModel);
    } else {
      await _openMokuroFolder(selected.directory, context, ref, appModel);
    }
  }

  /// Launches a file picker and opens a media
  void launchFilePicker(
      {required BuildContext context,
      required WidgetRef ref,
      required AppModel appModel}) async {
    final mode = await showDialog<_MokuroImport>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(t.pick_file),
        children: [
          if (Platform.isAndroid)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, _MokuroImport.browse),
              child: Text(t.dialog_browse),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, _MokuroImport.folder),
            child: Text('${t.dialog_import} ${t.dialog_directory}'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, _MokuroImport.archive),
            child: const Text('Import ZIP from Files'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, _MokuroImport.driveHtml),
            child: const Text('Browse Google Drive for Mokuro HTML'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, _MokuroImport.driveZipLink),
            child: const Text('Import a Google Drive ZIP link'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, _MokuroImport.downloads),
            child: const Text('Drive downloads'),
          ),
        ],
      ),
    );

    if (!context.mounted || mode == null) {
      return;
    }
    if (mode == _MokuroImport.downloads ||
        ((mode == _MokuroImport.driveHtml || mode == _MokuroImport.driveZipLink) &&
            _downloads.value?.active == true)) {
      await _showDriveDownload(context, ref, appModel);
    } else if (mode == _MokuroImport.driveHtml) {
      await _importDriveHtml(context, ref, appModel);
    } else if (mode == _MokuroImport.driveZipLink) {
      await _importDriveZip(context, ref, appModel);
    } else if (mode == _MokuroImport.browse) {
      final roots = await appModel.getFilePickerDirectoriesForMediaType(mediaType);
      if (context.mounted) {
        await _pickAndOpenMokuroFile(roots, context, ref, appModel);
      }
    } else {
      final folder = mode == _MokuroImport.folder
          ? await importFolderFromFiles(context: context, appModel: appModel)
          : await _importArchive(context, appModel);
      if (folder != null && context.mounted) {
        await _openMokuroFolder(folder, context, ref, appModel);
      }
    }
  }

  Future<void> _openMokuroFolder(Directory folder, BuildContext context,
      WidgetRef ref, AppModel appModel) async {
    final volumes = await folder
        .list(recursive: true, followLinks: false)
        .where((entry) => entry is File)
        .map((file) => file.path)
        .where((filePath) => filePath.toLowerCase().endsWith('.html'))
        .take(2)
        .toList();
    if (!context.mounted) {
      return;
    }
    if (volumes.isEmpty) {
      Fluttertoast.showToast(msg: t.invalid_mokuro_file);
    } else if (volumes.length == 1) {
      await _openMokuroFile(volumes.single, context, ref, appModel);
    } else {
      await _pickAndOpenMokuroFile([folder], context, ref, appModel);
    }
  }

  Future<void> _pickAndOpenMokuroFile(List<Directory> roots,
      BuildContext context, WidgetRef ref, AppModel appModel) async {
    final usedFiles = appModel
        .getMediaSourceHistory(mediaSource: this)
        .map((item) => item.mediaIdentifier.replaceAll('file://', ''))
        .toList();
    final paths = await FilesystemPicker.open(
      allowedExtensions: ['.html'],
      context: context,
      rootDirectories: roots,
      fsType: FilesystemType.file,
      title: '',
      pickText: t.dialog_select,
      cancelText: t.dialog_cancel,
      themeData: Theme.of(context),
      folderIconColor: Theme.of(context).colorScheme.primary,
      usedFiles: usedFiles,
      currentActiveFile: appModel.currentMediaItem?.mediaIdentifier,
    );
    if (context.mounted && paths != null && paths.isNotEmpty) {
      await _openMokuroFile(paths.first, context, ref, appModel);
    }
  }

  Future<void> _openMokuroFile(String filePath, BuildContext context,
      WidgetRef ref, AppModel appModel) async {
    appModel.setLastPickedDirectory(
      type: ReaderMediaType.instance,
      directory: Directory(path.dirname(filePath)),
    );

    // Validate without decoding a volume's images or leaving a second
    // WebView alive while the reader is open.
    final validation = Completer<MediaItem?>();
    bool validating = false;
    final volume = Uri.file(filePath);
    final archiveScope = MokuroArchiveWebScope.forVolume(
        volume, appModel.sharedDocumentsDirectory);
    final settings = InAppWebViewSettings(
      allowFileAccessFromFileURLs: true,
      allowUniversalAccessFromFileURLs: true,
      loadsImagesAutomatically: !Platform.isAndroid,
    );
    archiveScope?.configure(settings);
    HeadlessInAppWebView webView = HeadlessInAppWebView(
      initialSettings: settings,
      initialUrlRequest: URLRequest(url: WebUri(volume.toString())),
      shouldOverrideUrlLoading: archiveScope?.navigationPolicy,
      onRenderProcessGone: (controller, detail) {
        if (!validation.isCompleted) {
          validation.complete(null);
        }
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame == true && !validation.isCompleted) {
          validation.complete(null);
        }
      },
      onLoadStop: (controller, url) async {
        if (validating || validation.isCompleted) {
          return;
        }
        validating = true;
        MediaItem? item;
        try {
          item = await generateMediaItemFromWebView(
            appModel: appModel,
            controller: controller,
          );
        } catch (error) {
          debugPrint('Could not validate the Mokuro volume: $error');
        }
        if (!validation.isCompleted) {
          validation.complete(item);
        }
      },
    );

    MediaItem? item;
    try {
      await webView.run();
      item = archiveScope == null
          ? await validation.future
          : await validation.future.timeout(const Duration(seconds: 30),
              onTimeout: () => null);
    } finally {
      await webView.dispose();
    }
    if (!context.mounted) {
      return;
    }
    if (item == null) {
      Fluttertoast.showToast(msg: t.invalid_mokuro_file);
    } else {
      appModel.openMedia(item: item, ref: ref, mediaSource: this);
    }
  }

  /// Generate a media item given a WebView.
  Future<MediaItem?> generateMediaItemFromWebView({
    required AppModel appModel,
    required InAppWebViewController controller,
  }) async {
    String title = await controller.getTitle() ?? '';
    Uri url = (await controller.getUrl())!.removeFragment();

    MediaItem? item = appModel
        .getMediaTypeHistory(mediaType: mediaType)
        .firstWhereOrNull((item) => item.mediaIdentifier == url.toString());
    if (item != null) {
      return item;
    }

    if (title.endsWith('| mokuro')) {
      title = title.replaceAll('| mokuro', '');
    }

    bool isMokuroPage = await controller.evaluateJavascript(
        source:
            'document.body.getElementsByClassName("pageContainer").length != 0 && document.getElementById("popupAbout") != null;');
    if (!isMokuroPage) {
      return null;
    }

    /// WKWebView returns every JavaScript number as a double.
    int pageCount = (await controller.evaluateJavascript(source: '''
document.body.getElementsByClassName('pageContainer').length
''') as num)
        .toInt();

    String relativeUrl = await controller.evaluateJavascript(source: '''
var bgImage = document.body.getElementsByClassName('pageContainer')[0].style.backgroundImage;
bgImage.substring(5, bgImage.length - 2);
''');

    final archiveScope = MokuroArchiveWebScope.forVolume(
        url, appModel.sharedDocumentsDirectory);
    final String imageUrl;
    if (archiveScope != null) {
      final image = archiveScope.resolveImage(relativeUrl);
      if (image == null || !File.fromUri(image).existsSync()) {
        return null;
      }
      imageUrl = image.toString();
    } else {
      imageUrl = getImageUrl(relativeUrl: relativeUrl, mediaIdentifier: url.toString());
    }

    return MediaItem(
      canDelete: true,
      canEdit: true,
      title: title,
      mediaIdentifier: url.toString(),
      position: 0,
      duration: pageCount,
      imageUrl: imageUrl,
      mediaTypeIdentifier: mediaType.uniqueKey,
      mediaSourceIdentifier: uniqueKey,
    );
  }

  /// Given a certain index, return the absolute URL of a Mokuro image.
  String getImageUrl({
    required String relativeUrl,
    required String mediaIdentifier,
  }) {
    return Uri.decodeFull(
        Uri.parse(mediaIdentifier).resolve(relativeUrl).toString());
  }

  /// Whether or not using the volume buttons in the Reader should turn the
  /// page.
  bool get volumePageTurningEnabled {
    return getPreference<bool>(
        key: 'volume_page_turning_enabled', defaultValue: true);
  }

  /// Toggles the volume page turning option.
  void toggleVolumePageTurningEnabled() async {
    await setPreference<bool>(
      key: 'volume_page_turning_enabled',
      value: !volumePageTurningEnabled,
    );
  }

  /// Controls which direction is up or down for volume button page turning.
  bool get volumePageTurningInverted {
    return getPreference<bool>(
        key: 'volume_page_turning_inverted', defaultValue: false);
  }

  /// Inverts the current volume button page turning direction preference.
  void toggleVolumePageTurningInverted() async {
    await setPreference<bool>(
      key: 'volume_page_turning_inverted',
      value: !volumePageTurningInverted,
    );
  }

  /// Whether or not to add to extend the webpage beyond the navigation bar.
  /// This may be helpful for devices that don't have difficulty accessing the
  /// top bar (i.e. don't have a teardrop notch).
  bool get extendPageBeyondNavigationBar {
    return getPreference<bool>(
        key: 'extend_page_beyond_navbar', defaultValue: false);
  }

  /// Toggles the extend navbar option.
  void toggleExtendPageBeyondNavigationBar() async {
    await setPreference<bool>(
      key: 'extend_page_beyond_navbar',
      value: !extendPageBeyondNavigationBar,
    );
  }

  /// Whether the reader will highlight words on tap.
  bool get highlightOnTap {
    return getPreference<bool>(
      key: 'highlight_on_tap',
      defaultValue: true,
    );
  }

  /// Toggles whether the reader will highlight words on tap.
  void toggleHighlightOnTap() async {
    await setPreference<bool>(
      key: 'highlight_on_tap',
      value: !highlightOnTap,
    );
  }

  static const _firstPageIsCoverKey = 'first_page_is_cover';

  /// Local layout preference shared by all Mokuro volumes. Null lets the
  /// volume use its own setting until the user makes a choice in the menu.
  bool? get firstPageIsCover =>
      getPreference<bool?>(key: _firstPageIsCoverKey, defaultValue: null);

  /// Remembers a choice from the Mokuro menu without changing progress.
  Future<void> setFirstPageIsCover(bool value) =>
      setPreference<bool>(key: _firstPageIsCoverKey, value: value);

  /// Whether the reader will inject dark theme.
  bool get useDarkTheme {
    return getPreference<bool>(
      key: 'use_dark_theme',
      defaultValue: false,
    );
  }

  /// Toggles whether to inject dark mode.
  void toggleUseDarkTheme() async {
    await setPreference<bool>(
      key: 'use_dark_theme',
      value: !useDarkTheme,
    );
  }

  /// If this source is non-null, this will be used as the initial function
  /// for the image field over the auto enhancement. Extra durations can be
  /// invoked and defined when initially opening the creator, to call attention
  /// to multiple durations to be used for image generation.
  @override
  Future<List<NetworkToFileImage>> generateImages({
    required AppModel appModel,
    required MediaItem item,
    List<Subtitle>? subtitles,
    SubtitleOptions? options,
    String? data,
  }) async {
    List<NetworkToFileImage> imageFiles = [];
    Directory appDirDoc = await getApplicationSupportDirectory();
    String mokuroPreviewPath = '${appDirDoc.path}/mokuroImagePreview';
    Directory mokuroPreviewDir = Directory(mokuroPreviewPath);
    if (mokuroPreviewDir.existsSync()) {
      mokuroPreviewDir.deleteSync(recursive: true);
    }
    mokuroPreviewDir.createSync();

    String timestamp = DateFormat('yyyyMMddTkkmmss').format(DateTime.now());
    Directory imageDir = Directory('$mokuroPreviewPath/$timestamp');
    imageDir.createSync();

    File file = appModel.getPreviewImageFile(imageDir, 0);

    if (data != null) {
      if (item.mediaIdentifier.startsWith('file://')) {
        final volume = Uri.parse(item.mediaIdentifier);
        final archiveScope = MokuroArchiveWebScope.forVolume(
            volume, appModel.sharedDocumentsDirectory);
        final image = archiveScope != null
            ? archiveScope.resolveImage(data)
            : volume.resolve(data);
        if (image == null || image.scheme != 'file') {
          return imageFiles;
        }
        final originalFile = File.fromUri(image);
        originalFile.copySync(file.path);

        imageFiles.add(NetworkToFileImage(file: file));
      } else {
        String absolutePath = Uri.decodeFull(
            Uri.parse(item.mediaIdentifier).resolve(data).toString());

        File networkFile =
            await DefaultCacheManager().getSingleFile(absolutePath);
        networkFile.copySync(file.path);

        imageFiles.add(
          NetworkToFileImage(
            url: data,
            file: file,
          ),
        );
      }
    }

    return imageFiles;
  }
}
