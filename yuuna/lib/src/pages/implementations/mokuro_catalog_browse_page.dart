import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:share_plus/share_plus.dart';
import 'package:spaces/spaces.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:yuuna/creator.dart';
import 'package:yuuna/media.dart';
import 'package:yuuna/pages.dart';
import 'package:yuuna/utils.dart';
import 'package:yuuna/src/utils/misc/mokuro_archive_web_scope.dart';
import 'package:yuuna/src/utils/misc/mokuro_progress_sync.dart';

/// The page for browsing a catalog until a volume is opened.
class MokuroCatalogBrowsePage extends BaseSourcePage {
  /// Create an instance of this page.
  const MokuroCatalogBrowsePage({
    required super.item,
    required this.catalog,
    super.key,
  });

  /// The catalog pertaining to this page.
  final MokuroCatalog? catalog;

  @override
  BaseSourcePageState createState() => _MokuroCatalogBrowsePageState();
}

class _MokuroCatalogBrowsePageState
    extends BaseSourcePageState<MokuroCatalogBrowsePage>
    with WidgetsBindingObserver {
  late final ValueNotifier<String> _titleNotifier;
  late final ValueNotifier<String> _urlNotifier;
  final ValueNotifier<bool> _backAvailableNotifier = ValueNotifier<bool>(false);
  late final ValueNotifier<bool> _isMokuroPageFoundNotifier;

  bool _controllerInitialised = false;
  bool _rendererGone = false;

  late InAppWebViewController _controller;
  MediaItem? _mediaItem;
  String? _driveVolume;
  int? _driveDisplayedPage;
  bool _pullingDriveProgress = false;
  bool _applyingDrivePage = false;

  ReaderMokuroSource get mediaSource => ReaderMokuroSource.instance;

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addObserver(this);

    _titleNotifier =
        ValueNotifier<String>(widget.catalog?.name ?? widget.item?.title ?? '');
    _urlNotifier = ValueNotifier<String>(
        widget.catalog?.url ?? widget.item?.mediaIdentifier ?? '');
    _isMokuroPageFoundNotifier = ValueNotifier<bool>(widget.item != null);
    if (widget.item != null) {
      _mediaItem = widget.item;
    }

    _isMokuroPageFoundNotifier.addListener(() {
      setState(() {});
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void onCreatorClose() {
    _focusNode.unfocus();
    _focusNode.requestFocus();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    if (state == AppLifecycleState.resumed) {
      FocusScope.of(context).unfocus();
      _focusNode.requestFocus();
      if (_driveVolume != null) {
        unawaited(_refreshDriveProgress());
      }
    } else if (state == AppLifecycleState.inactive && _driveVolume != null) {
      unawaited(_saveProgressOnExit());
    }
  }

  AppBar buildAppBar() {
    return AppBar(
      leading: buildBackButton(),
      title: buildTitle(),
      actions: buildActions(),
      titleSpacing: 8,
    );
  }

  Widget buildBackButton() {
    return JidoujishoIconButton(
      tooltip: t.back,
      icon: Icons.arrow_back,
      onTap: () {
        Navigator.pop(context);
      },
    );
  }

  List<Widget> buildActions() {
    return [
      buildGoBackButton(),
      const Space.small(),
      buildCreateCatalogButton(),
      const Space.extraSmall(),
    ];
  }

  Widget buildGoBackButton() {
    return ValueListenableBuilder<bool>(
      valueListenable: _backAvailableNotifier,
      builder: (context, value, child) {
        if (!value) {
          return const SizedBox.shrink();
        } else {
          return JidoujishoIconButton(
            tooltip: t.create_catalog,
            icon: Icons.keyboard_return,
            onTap: _controller.goBack,
          );
        }
      },
    );
  }

  Widget buildCreateCatalogButton() {
    return JidoujishoIconButton(
      tooltip: t.create_catalog,
      icon: Icons.bookmark_add,
      onTap: () async {
        showDialog(
          context: context,
          builder: (context) => MokuroCatalogEditDialogPage(
            catalog: MokuroCatalog(
              name: _titleNotifier.value,
              url: _urlNotifier.value,
              order: appModel.nextCatalogOrder,
            ),
          ),
        );
      },
    );
  }

  Widget buildTitle() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            children: [
              ValueListenableBuilder<String>(
                valueListenable: _titleNotifier,
                builder: (context, value, child) {
                  return JidoujishoMarquee(
                    text: value,
                    style: TextStyle(fontSize: textTheme.titleMedium?.fontSize),
                  );
                },
              ),
              ValueListenableBuilder<String>(
                valueListenable: _urlNotifier,
                builder: (context, value, child) {
                  return JidoujishoMarquee(
                    text: value,
                    style: TextStyle(fontSize: textTheme.labelSmall?.fontSize),
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Get the default context menu for sources that make use of embedded web
  /// views.
  ContextMenu get contextMenu => ContextMenu(
        settings: ContextMenuSettings(
          hideDefaultSystemContextMenuItems: true,
        ),
        menuItems: [
          searchMenuItem(),
          stashMenuItem(),
          copyMenuItem(),
          shareMenuItem(),
          creatorMenuItem(),
        ],
      );

  /// Get the default context menu for sources that make use of embedded web
  /// views.
  ContextMenu get emptyContextMenu => ContextMenu(
        settings: ContextMenuSettings(
          hideDefaultSystemContextMenuItems: true,
        ),
        menuItems: [],
      );

  ContextMenuItem searchMenuItem() {
    return ContextMenuItem(
      id: 1,
      title: t.search,
      action: searchMenuAction,
    );
  }

  ContextMenuItem stashMenuItem() {
    return ContextMenuItem(
      id: 2,
      title: t.stash,
      action: stashMenuAction,
    );
  }

  ContextMenuItem copyMenuItem() {
    return ContextMenuItem(
      id: 3,
      title: t.copy,
      action: copyMenuAction,
    );
  }

  ContextMenuItem shareMenuItem() {
    return ContextMenuItem(
      id: 4,
      title: t.share,
      action: shareMenuAction,
    );
  }

  ContextMenuItem creatorMenuItem() {
    return ContextMenuItem(
      id: 5,
      title: t.creator,
      action: creatorMenuAction,
    );
  }

  void searchMenuAction() async {
    String searchTerm = await getSelectedText();
    _isRecursiveSearching = true;

    await unselectWebViewTextSelection(_controller);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await Future.delayed(const Duration(milliseconds: 5), () {});
    await appModel.openRecursiveDictionarySearch(
      searchTerm: searchTerm,
      killOnPop: false,
    );
    await Future.delayed(const Duration(milliseconds: 5), () {});
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    _isRecursiveSearching = false;
    _focusNode.requestFocus();
  }

  void stashMenuAction() async {
    String searchTerm = await getSelectedText();
    appModel.addToStash(terms: [searchTerm]);
    await unselectWebViewTextSelection(_controller);
  }

  void creatorMenuAction() async {
    String text = (await getSelectedText()).replaceAll('\\n', '\n');
    String imageUrl = await getImageUrl();

    await unselectWebViewTextSelection(_controller);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await Future.delayed(const Duration(milliseconds: 5), () {});

    mediaSource.setExtraData(imageUrl);
    await appModel.openCreator(
      ref: ref,
      killOnPop: false,
      creatorFieldValues: CreatorFieldValues(
        textValues: {
          SentenceField.instance: text,
          TermField.instance: '',
          ClozeBeforeField.instance: '',
          ClozeInsideField.instance: '',
          ClozeAfterField.instance: '',
        },
      ),
    );

    await Future.delayed(const Duration(milliseconds: 5), () {});
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    _focusNode.requestFocus();
  }

  void copyMenuAction() async {
    String searchTerm = await getSelectedText();
    Clipboard.setData(ClipboardData(text: searchTerm));
    await unselectWebViewTextSelection(_controller);
  }

  void shareMenuAction() async {
    String searchTerm = await getSelectedText();
    Share.share(searchTerm);
    await unselectWebViewTextSelection(_controller);
  }

  Future<String> getSelectedText() async {
    return (await _controller.getSelectedText() ?? '')
        .replaceAll('\\n', '\n')
        .split('\n')
        .map((e) => e.trim())
        .join()
        .trim();
  }

  bool _firstLoadFlag = false;

  Widget buildBody() {
    if (_rendererGone) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'The Mokuro web view stopped. Reopen the volume to continue.',
            ),
            TextButton(
              onPressed: () {
                if (_mediaItem == null) {
                  Navigator.pop(context);
                } else {
                  Navigator.of(context).maybePop();
                }
              },
              child: Text(t.dialog_exit),
            ),
          ],
        ),
      );
    }

    final volume = widget.catalog?.url ?? widget.item!.mediaIdentifier;
    final uri = Uri.tryParse(volume);
    final archiveScope = uri == null
        ? null
        : MokuroArchiveWebScope.forVolume(uri, appModel.sharedDocumentsDirectory);
    final settings = InAppWebViewSettings(
      verticalScrollBarEnabled: false,
      horizontalScrollBarEnabled: false,
      initialScale: Platform.isAndroid && widget.catalog == null
          ? 0
          : MediaQuery.of(context).size.width ~/ 1.5,
      maximumZoomScale: 8,
    );
    archiveScope?.configure(settings);
    return InAppWebView(
      initialSettings: settings,
      initialUrlRequest: URLRequest(url: WebUri(volume)),
      shouldOverrideUrlLoading: archiveScope?.navigationPolicy,
      contextMenu: contextMenu,
      onConsoleMessage: onConsoleMessage,
      onWebViewCreated: (controller) {
        _controller = controller;
        _controllerInitialised = true;
        controller.addJavaScriptHandler(
          handlerName: 'saveMokuroCoverPreference',
          callback: (arguments) async {
            final checked = arguments.isEmpty ? null : arguments.first;
            if (mounted && _appliedSpread != null && checked is bool) {
              await mediaSource.setFirstPageIsCover(checked);
            }
          },
        );
        if (Platform.isAndroid) {
          controller.addJavaScriptHandler(
            handlerName: 'resetMokuroZoom',
            callback: (arguments) async {
              final scale = arguments.isEmpty ? null : arguments.first;
              if (_controllerInitialised &&
                  scale is num &&
                  scale > 1.01 &&
                  scale <= 8.01) {
                await controller.zoomBy(zoomFactor: 1 / scale);
              }
            },
          );
        }
      },
      onRenderProcessGone: Platform.isAndroid
          ? (controller, detail) {
              if (mounted) {
                _controllerInitialised = false;
                _backAvailableNotifier.value = false;
                super.clearDictionaryResult();
                setState(() => _rendererGone = true);
              }
            }
          : null,
      onLoadStop: (controller, uri) async {
        String title = await controller.getTitle() ?? '';
        String url = (await controller.getUrl()).toString();
        bool canGoBack = await controller.canGoBack();
        if (!mounted || !_controllerInitialised) {
          return;
        }

        _titleNotifier.value = title;
        _urlNotifier.value = url;
        _backAvailableNotifier.value = canGoBack;

        if (!_isMokuroPageFoundNotifier.value) {
          MediaItem? item =
              await ReaderMokuroSource.instance.generateMediaItemFromWebView(
            appModel: appModel,
            controller: controller,
          );
          if (item != null) {
            await WakelockPlus.enable();
            await SystemChrome.setEnabledSystemUIMode(
                SystemUiMode.immersiveSticky);
            appModel.setCurrentMediaItem(item);

            _isMokuroPageFoundNotifier.value = true;
            _mediaItem = item;
            appModel.addMediaItem(item);
          }
        }

        if (_mediaItem != null) {
          if (!_firstLoadFlag) {
            _firstLoadFlag = true;

            if (Platform.isAndroid && widget.catalog != null) {
              // Catalogs keep their initial scale until a volume opens.
              // Let the volume's viewport determine the native scale.
              final settings = await controller.getSettings();
              if (settings != null) {
                settings.initialScale = 0;
                await controller.setSettings(settings: settings);
              }
            }

            if (mediaSource.useDarkTheme) {
              await injectDarkTheme();
            }
            await controller.evaluateJavascript(source: javascriptToExecute);
            await controller.evaluateJavascript(source: exitButtonJs);

            await updateSpread(initialPosition: _mediaItem!.position);

            await controller.evaluateJavascript(source: nativeZoomJs);
            unawaited(_startDriveProgress(archiveScope));

            Future.delayed(const Duration(milliseconds: 300), () {
              if (_controllerInitialised && mounted) {
                controller.evaluateJavascript(source: 'zoomFitToScreen();');
              }
            });
          }

          Future.delayed(const Duration(seconds: 1), _focusNode.requestFocus);
        }
      },
    );
  }

  /// Let the WebView compositor handle pinch and pan rather than repainting
  /// the page on JavaScript touch events. Mokuro still fits pages to screen.
  ///
  /// Double-tap zoom stays off so taps on text look up at once. Turning the
  /// page zooms back out. The menu stays fixed on screen while zoomed.
  String get nativeZoomJs => '''
(function (android) {
  if (window.jidoujishoNativeZoom) {
    return;
  }
  window.jidoujishoNativeZoom = true;

  var viewport = document.querySelector('meta[name=viewport]');
  if (!viewport) {
    viewport = document.createElement('meta');
    viewport.name = 'viewport';
    document.head.appendChild(viewport);
  }
  var zoomable = 'width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=8, user-scalable=yes';
  viewport.content = zoomable;
  document.documentElement.style.touchAction = 'manipulation';
  pz.pause();

  // Mokuro fits pages to window.innerWidth and innerHeight, which shrink
  // to the zoomed-in part while zoomed. Scaled back up they give the size
  // of the whole window. (Mokuro pages have no doctype, so the document
  // element's size is the page's, not the window's.)
  function windowSize(zoomedSize) {
    return window.visualViewport ? zoomedSize * visualViewport.scale : zoomedSize;
  }
  getScreenWidth = function () {
    return windowSize(window.visualViewport ? visualViewport.width : innerWidth) - getOffsetLeft() - getOffsetRight();
  };
  getScreenHeight = function () {
    return windowSize(window.visualViewport ? visualViewport.height : innerHeight) - getOffsetTop() - getOffsetBottom();
  };

  // WebViews zoom fixed elements with the page. The menu and the corner that
  // shows it again are moved into a layer that undoes the zoom and follows
  // the zoomed-in part, so they keep their place and size on screen. A
  // transformed layer contains its fixed children, so they stay laid out
  // as before at scale 1.
  var pinned = document.createElement('div');
  pinned.id = 'jidoujishoPinned';
  pinned.style.cssText = 'position: fixed; top: 0; left: 0; width: 100vw; height: 0; z-index: 1000; transform-origin: 0 0;';
  ['topMenu', 'showMenuA'].forEach(function (id) {
    var element = document.getElementById(id);
    if (element) {
      pinned.appendChild(element);
    }
  });
  document.body.appendChild(pinned);

  function pin() {
    var zoom = visualViewport;
    pinned.style.transform = zoom.scale > 1.001
        ? 'translate(' + zoom.offsetLeft + 'px, ' + zoom.offsetTop + 'px) scale(' + (1 / zoom.scale) + ')'
        : '';
  }
  var resetting = false;
  if (window.visualViewport) {
    visualViewport.addEventListener('resize', function () {
      pin();
      if (resetting && visualViewport.scale <= 1.01) {
        resetting = false;
        refit();
      }
    });
    visualViewport.addEventListener('scroll', pin);
    pin();
  }

  // Zooming back out, by turning the page or by the window resizing while
  // zoomed, settles after Mokuro has fitted the page, and panning while
  // zoomed scrolls the page, so the page is scrolled back and fitted again
  // once it has.
  function refit() {
    window.scrollTo(0, 0);
    if (window.jidoujishoApplySpread) {
      jidoujishoApplySpread();
    } else {
      zoomDefault();
    }
  }

  window.jidoujishoAfterUpdatePage = function (oldPage, oldSecondPage, layoutOnly) {
    if (!layoutOnly && oldPage !== state.page_idx &&
        window.jidoujishoDriveRevision !== undefined &&
        !window.jidoujishoApplyingDrivePage) {
      ++window.jidoujishoDriveRevision;
      if (!android) saveHandler();
    }
    if (android) {
      if (oldPage === state.page_idx && oldSecondPage === state.page2_idx) {
        return;
      }
      if (!layoutOnly) saveHandler();
      if (!resetting && window.visualViewport && visualViewport.scale > 1.01) {
        resetting = true;
        var finish = function () {
          if (resetting) {
            resetting = false;
            refit();
          }
        };
        window.flutter_inappwebview.callHandler('resetMokuroZoom', visualViewport.scale)
            .then(function () { setTimeout(finish, 150); }, finish);
      }
      return;
    }
    if (window.visualViewport && visualViewport.scale > 1.01) {
      viewport.content = zoomable.replace('maximum-scale=8', 'maximum-scale=1');
      setTimeout(function () {
        viewport.content = zoomable;
        refit();
      }, 150);
    }
  };

  window.addEventListener('resize', function () {
    setTimeout(refit, 500);
  });
})(${Platform.isAndroid});
''';

  /// Text of the speech bubble of the last lookup.
  String _bubbleText = '';

  @override
  bool get offersSentenceAssistant => true;

  /// The whole speech bubble is translated or broken down, not only the
  /// line around the looked-up word.
  @override
  String get assistantSentence => _bubbleText;

  Future<void> _startDriveProgress(MokuroArchiveWebScope? scope) async {
    final item = _mediaItem;
    if (scope == null || item == null || mediaSource.driveProgressAccountId == null) {
      return;
    }
    try {
      final fingerprint = await mokuroVolumeFingerprint(
          File.fromUri(Uri.parse(item.mediaIdentifier).removeFragment()));
      if (!mounted || !_controllerInitialised) {
        return;
      }
      final page = await _controller.evaluateJavascript(source: '''
window.jidoujishoDriveRevision = 0;
window.jidoujishoProgress.page_idx;
''');
      if (!mounted || page is! num || page < 0) {
        return;
      }
      _driveDisplayedPage = page.toInt();
      _driveVolume = fingerprint;
      await _refreshDriveProgress(seed: true);
    } catch (_) {
      debugPrint('Could not open cloud progress for this Mokuro volume.');
    }
  }

  Future<void> _refreshDriveProgress({bool seed = false}) async {
    final account = mediaSource.driveProgressAccountId;
    final volume = _driveVolume;
    final item = _mediaItem;
    if (_pullingDriveProgress || account == null || volume == null ||
        item == null || !_controllerInitialised) {
      return;
    }
    _pullingDriveProgress = true;
    try {
      final revision = await _controller.evaluateJavascript(
          source: 'window.jidoujishoDriveRevision;');
      if (revision is! num || !mounted) {
        return;
      }
      final sync = mediaSource.driveProgress;
      final cached = sync.local(account, volume);
      if (seed && cached != null) {
        await _applyDrivePage(cached.page, revision.toInt(), account);
      }
      final bookmark = await sync.refresh(account, volume,
          initialPage: seed && item.position > 0 ? item.position : null);
      if (bookmark != null) {
        // The reader's own page turns win over a late cloud response.
        await _applyDrivePage(bookmark.page, revision.toInt(), account);
      }
    } catch (_) {
      debugPrint('Could not refresh Mokuro progress; continuing from this device.');
    } finally {
      _pullingDriveProgress = false;
      mediaSource.flushDriveProgress(immediate: true);
    }
  }

  Future<void> _applyDrivePage(int page, int expectedRevision, String account) async {
    final item = _mediaItem;
    if (!mounted || !_controllerInitialised || item == null ||
        mediaSource.driveProgressAccountId != account || page >= item.duration ||
        page == _driveDisplayedPage) {
      return;
    }
    _applyingDrivePage = true;
    try {
      final actual = await _controller.evaluateJavascript(source: '''
(function () {
  if (window.jidoujishoDriveRevision !== $expectedRevision) return null;
  window.jidoujishoApplyingDrivePage = true;
  try {
    if (state.page_idx !== $page && state.page2_idx !== $page) updatePage($page);
    window.jidoujishoProgress = { page_idx: $page, page2_idx: -1 };
    return $page;
  } finally {
    window.jidoujishoApplyingDrivePage = false;
  }
})();
''');
      if (mounted && actual is num) {
        _driveDisplayedPage = actual.toInt();
        item.position = page;
        appModel.updateMediaItem(item);
      }
    } finally {
      _applyingDrivePage = false;
    }
  }

  Future<void> injectDarkTheme() async {
    await _controller.evaluateJavascript(source: '''
r.style.setProperty('--colorBackground', 'black')
r.style.setProperty('--color1', '#1E1E1E');
r.style.setProperty('--color2', 'gray');
r.style.setProperty('--color3', 'white');
document.getElementById('pageIdxInput').style.backgroundColor = 'black';
document.getElementById('pageIdxInput').style.color = 'white';
document.getElementById('pageIdxDisplay').style.color = 'white';
''');
  }

  DateTime? lastMessageTime;
  Orientation? lastOrientation;

  /// Spread layout last applied to the Mokuro page, as (spread, gutter).
  (bool, double)? _appliedSpread;

  Duration get consoleMessageDebounce => const Duration(milliseconds: 50);

  final FocusNode _focusNode = FocusNode();
  bool _isRecursiveSearching = false;

  @override
  void onSearch(String searchTerm, {String? sentence = ''}) async {
    _isRecursiveSearching = true;
    if (appModel.isMediaOpen) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      await Future.delayed(const Duration(milliseconds: 5), () {});
    }
    await appModel.openRecursiveDictionarySearch(
      searchTerm: searchTerm,
      killOnPop: false,
    );
    if (appModel.isMediaOpen) {
      await Future.delayed(const Duration(milliseconds: 5), () {});
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    _isRecursiveSearching = false;

    _focusNode.requestFocus();
  }

  /// Hide the dictionary and dispose of the current result.
  @override
  void clearDictionaryResult() async {
    super.clearDictionaryResult();
    if (_controllerInitialised) {
      unselectWebViewTextSelection(_controller);
    }
  }

  @override
  Widget build(BuildContext context) {
    Orientation orientation = MediaQuery.of(context).orientation;
    if (orientation != lastOrientation) {
      if (_controllerInitialised) {
        clearDictionaryResult();
      }
      lastOrientation = orientation;
    }

    /// Folding, unfolding or rotating changes the window; follow it with one
    /// or two pages once the volume has loaded.
    (bool, double) spread =
        (ReaderSpread.of(context), ReaderSpread.foldGutterOf(context));
    if (_controllerInitialised &&
        _appliedSpread != null &&
        spread != _appliedSpread) {
      WidgetsBinding.instance.addPostFrameCallback((_) => updateSpread());
    }

    return Focus(
      autofocus: true,
      focusNode: _focusNode,
      onFocusChange: (value) {
        if (mediaSource.volumePageTurningEnabled &&
            !(ModalRoute.of(context)?.isCurrent ?? false) &&
            !appModel.isCreatorOpen &&
            !_isRecursiveSearching) {
          _focusNode.requestFocus();
        }
      },
      canRequestFocus: true,
      onKey: (data, event) {
        if (ModalRoute.of(context)?.isCurrent ?? false) {
          if (mediaSource.volumePageTurningEnabled) {
            if (isDictionaryShown) {
              clearDictionaryResult();
              unselectWebViewTextSelection(_controller);
              mediaSource.clearCurrentSentence();

              return KeyEventResult.handled;
            }

            if (event.isKeyPressed(LogicalKeyboardKey.audioVolumeUp)) {
              unselectWebViewTextSelection(_controller);
              _controller.evaluateJavascript(source: leftArrowSimulateJs);

              return KeyEventResult.handled;
            }
            if (event.isKeyPressed(LogicalKeyboardKey.audioVolumeDown)) {
              unselectWebViewTextSelection(_controller);
              _controller.evaluateJavascript(source: rightArrowSimulateJs);

              return KeyEventResult.handled;
            }
          }

          return KeyEventResult.ignored;
        } else {
          return KeyEventResult.ignored;
        }
      },
      child: WillPopScope(
        onWillPop: onWillPop,
        child: Scaffold(
          appBar: _isMokuroPageFoundNotifier.value ? null : buildAppBar(),
          backgroundColor: Colors.black,
          resizeToAvoidBottomInset: false,
          body: ReaderSafeArea(
            top: !mediaSource.extendPageBeyondNavigationBar,
            bottom: false,
            child: Stack(
              fit: StackFit.expand,
              alignment: Alignment.center,
              children: <Widget>[
                buildBody(),
                if (!_rendererGone)
                  Padding(
                    padding: Spacing.of(context).insets.onlyTop.extraBig * 1.5,
                    child: buildDictionary(),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Future<void> onSourcePagePop() => _saveProgressOnExit();

  Future<void> _saveProgressOnExit() async {
    await saveMediaItem();
    mediaSource.flushDriveProgress(immediate: true);
  }

  Future<void> selectTextOnwards({
    required num cursorX,
    required num cursorY,
    required int offsetIndex,
    required int length,
    required int whitespaceOffset,
    required bool isSpaceDelimited,
  }) async {
    if (!_controllerInitialised) {
      return;
    }
    await _controller.setContextMenu(emptyContextMenu);
    await _controller.evaluateJavascript(
      source:
          'selectTextForTextLength($cursorX, $cursorY, $offsetIndex, $length, $whitespaceOffset, $isSpaceDelimited);',
    );
    await _controller.setContextMenu(contextMenu);
  }

  Future<void> saveMediaItem() async {
    if (!_controllerInitialised || _mediaItem == null) {
      return;
    }
    final account = mediaSource.driveProgressAccountId;
    final volume = _driveVolume;
    final syncing = account != null && volume != null;
    if (syncing && _applyingDrivePage) {
      return;
    }
    try {
      final dataJson = await _controller.evaluateJavascript(
          source: 'JSON.stringify(window.jidoujishoProgress);');
      if (!mounted || _applyingDrivePage || dataJson is! String) {
        return;
      }
      Map<String, dynamic> data = jsonDecode(dataJson);

      int page2Idx = int.tryParse(data['page2_idx'].toString()) ?? -1;
      int pageIdx = int.tryParse(data['page_idx'].toString()) ?? -1;

      /// Saved every few seconds; the database is only written when the
      /// page changed.
      int position = syncing || page2Idx == -1 ? pageIdx : page2Idx;
      if (position != -1 && position != _mediaItem!.position) {
        _mediaItem!.position = position;
        appModel.updateMediaItem(_mediaItem!);
      }
      if (syncing && position >= 0 && position < _mediaItem!.duration &&
          position != _driveDisplayedPage) {
        final previous = _driveDisplayedPage;
        _driveDisplayedPage = position;
        try {
          await mediaSource.driveProgress.record(account, volume, position);
        } catch (_) {
          if (_driveDisplayedPage == position) {
            _driveDisplayedPage = previous;
          }
          rethrow;
        }
      }
      if (syncing) {
        mediaSource.flushDriveProgress();
      }
    } catch (e) {
      debugPrint('Could not save the Mokuro page position.');
    }
  }

  void onConsoleMessage(
    InAppWebViewController controller,
    ConsoleMessage message,
  ) async {
    if (!mounted || !_controllerInitialised) {
      return;
    }

    /// The tap that presses the exit button also posts a lookup message,
    /// which would debounce the exit away.
    if (message.message == exitMessage) {
      if (Platform.isAndroid) {
        Navigator.of(context).maybePop();
      } else {
        exitSourcePage();
      }
      return;
    }
    if (message.message == '{"jidoujisho-message-type":"save"}') {
      saveMediaItem();
      return;
    }

    DateTime now = DateTime.now();
    if (lastMessageTime != null &&
        now.difference(lastMessageTime!) < consoleMessageDebounce) {
      return;
    }

    lastMessageTime = now;

    late Map<String, dynamic> messageJson;

    try {
      messageJson = jsonDecode(message.message);
    } catch (e) {
      debugPrint(message.message);
      return;
    }

    switch (messageJson['jidoujisho-message-type']) {
      case 'lookup':
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

        FocusScope.of(context).unfocus();
        _focusNode.requestFocus();

        int index = messageJson['index'];
        String text = messageJson['text'];
        num x = messageJson['x'];
        num y = messageJson['y'];
        num popupX = messageJson['popupX'] ?? x;
        num popupY = messageJson['popupY'] ?? y;
        String? imageUrl = messageJson['imageUrl'];
        String nextLine = messageJson['nextLine'];
        int rawIndex = messageJson['rawIndex'];
        String rawText = messageJson['rawText'];

        late JidoujishoPopupPosition position;
        if (MediaQuery.of(context).orientation == Orientation.portrait) {
          if (popupY < MediaQuery.of(context).size.height * 0.6) {
            position = JidoujishoPopupPosition.bottomHalf;
          } else {
            position = JidoujishoPopupPosition.topHalf;
          }
        } else {
          if (popupX < MediaQuery.of(context).size.width / 2) {
            position = JidoujishoPopupPosition.rightHalf;
          } else {
            position = JidoujishoPopupPosition.leftHalf;
          }
        }

        if (text.isEmpty || index == -1) {
          clearDictionaryResult();
          mediaSource.clearCurrentSentence();
          return;
        }

        _bubbleText = rawText.split('\n').map((line) => line.trim()).join();

        try {
          /// If we cut off at a lone surrogate, offset the index back by 1. The
          /// selection meant to select the index before
          RegExp loneSurrogate = RegExp(
            '[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?:[^\uD800-\uDBFF]|^)[\uDC00-\uDFFF]',
          );
          if (index != 0 && text.substring(index).startsWith(loneSurrogate)) {
            index = index - 1;
          }
          bool isSpaceDelimited = appModel.targetLanguage.isSpaceDelimited;

          String searchTerm = appModel.targetLanguage.getSearchTermFromIndex(
            text: text.trimRight() + nextLine.trim(),
            index: index,
          );
          int whitespaceOffset =
              searchTerm.length - searchTerm.trimLeft().length;

          int offsetIndex = appModel.targetLanguage
                  .getStartingIndex(text: text, index: index) +
              whitespaceOffset;

          int length = appModel.targetLanguage.getGuessHighlightLength(
            searchTerm: searchTerm,
          );

          if (mediaSource.highlightOnTap) {
            await selectTextOnwards(
              cursorX: x,
              cursorY: y,
              offsetIndex: offsetIndex,
              length: length,
              whitespaceOffset: whitespaceOffset,
              isSpaceDelimited: isSpaceDelimited,
            );
          }

          searchDictionaryResult(
            searchTerm: searchTerm,
            position: position,
          ).then((_) {
            length = appModel.targetLanguage.getFinalHighlightLength(
              result: currentResult,
              searchTerm: searchTerm,
            );

            if (mediaSource.highlightOnTap) {
              selectTextOnwards(
                cursorX: x,
                cursorY: y,
                offsetIndex: offsetIndex,
                length: length,
                whitespaceOffset: whitespaceOffset,
                isSpaceDelimited: isSpaceDelimited,
              );

              final range = TextRange(start: rawIndex, end: rawIndex + length);

              final rawSelection = JidoujishoTextSelection(
                text: rawText,
                range: range,
              );

              final sb = StringBuffer();
              sb.write(rawSelection.textBefore
                  .split('\n')
                  .map((e) => e.trim())
                  .join());

              int finalStart = sb.length;

              sb.write(rawSelection.textInside
                  .split('\n')
                  .map((e) => e.trim())
                  .join());

              int finalEnd = sb.length;
              sb.write(rawSelection.textAfter
                  .split('\n')
                  .map((e) => e.trim())
                  .join());

              String finalText = sb.toString();

              TextRange finalRange =
                  TextRange(start: finalStart, end: finalEnd);

              mediaSource.setCurrentSentence(
                selection: JidoujishoTextSelection(
                  text: finalText,
                  range: finalRange,
                ),
              );
            }
          });

          mediaSource.setExtraData(imageUrl);
        } catch (e) {
          clearDictionaryResult();
        }

        break;
    }
  }

  /// Posted by the exit button injected by [exitButtonJs].
  static const String exitMessage = '{"jidoujisho-message-type":"exit"}';

  /// Adds an explicit exit to the reader menu.
  static const String exitButtonJs = '''
if (!document.getElementById('jidoujishoExit')) {
  const exitButton = document.createElement('button');
  exitButton.id = 'jidoujishoExit';
  exitButton.className = 'menuButton';
  exitButton.innerHTML = '<svg width="21px" height="21px" viewBox="0 0 21 21"><path d="M13 4 L6.5 10.5 L13 17" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>';
  exitButton.setAttribute('aria-label', 'Exit');
  exitButton.addEventListener('click', (event) => {
    event.stopPropagation();
    console.log(JSON.stringify({ 'jidoujisho-message-type': 'exit' }));
  });
  const topMenu = document.getElementById('topMenu');
  if (topMenu) {
    topMenu.insertBefore(exitButton, topMenu.firstChild);
  }
}
''';

  Future<void> unselectWebViewTextSelection(
      InAppWebViewController webViewController) async {
    String source = '''
if (!window.getSelection().isCollapsed) {
  window.getSelection().removeAllRanges();
}
''';
    await webViewController.evaluateJavascript(source: source);
  }

  Future<String> getImageUrl() async {
    return await _controller.evaluateJavascript(source: '''
var pageContainer = window.getSelection().anchorNode.parentElement.closest('.pageContainer');
var backgroundStyle = pageContainer.style.backgroundImage;
backgroundStyle.substring(5, backgroundStyle.length - 2);
''');
  }

  /// Show two pages side by side on wide windows (see [ReaderSpread]) and
  /// one page otherwise. While a fold runs down the middle, the gap between
  /// the pages is widened to its width so no artwork falls into the crease.
  Future<void> updateSpread({int? initialPosition}) async {
    if (!mounted || !_controllerInitialised) {
      return;
    }
    bool spread = ReaderSpread.of(context);
    double gutter = ReaderSpread.foldGutterOf(context);
    _appliedSpread = (spread, gutter);

    /// Flutter learns of a fold before the WebView resizes, so the layout is
    /// applied now and again on the page's next resize, when fitting to the
    /// screen sees the new size. The gap is set in page units, which the
    /// pan-zoom transform scales; a few rounds of fitting converge on a gap
    final install = initialPosition == null
        ? ''
        : '($_installMokuroLayoutJs)($initialPosition, ${mediaSource.firstPageIsCover});';
    await _controller.evaluateJavascript(source: '''
window.jidoujishoSpread = { single: ${!spread}, gutter: $gutter };
$install
window.jidoujishoApplySpread();
''');
  }

  // The legacy Mokuro overlay uses menuHasCover and state.hasCover. Set
  // both before fitting the first spread, without triggering a menu event.
  static const _installMokuroLayoutJs = r'''
function (position, hasCover) {
  const cover = document.getElementById('menuHasCover');
  if (cover) {
    if (hasCover !== null) {
      state.hasCover = cover.checked = hasCover;
    }
    const saveCover = function () {
      window.flutter_inappwebview.callHandler('saveMokuroCoverPreference', cover.checked);
    };
    cover.addEventListener('change', saveCover);
    const reset = document.getElementById('menuReset');
    if (reset) reset.addEventListener('click', saveCover);
  }

  // Keep the bookmark independent of which page starts the displayed pair.
  // Regrouping pages must not look like a page turn to history or Drive.
  window.jidoujishoProgress = position > 0
      ? { page_idx: position, page2_idx: -1 }
      : { page_idx: state.page_idx, page2_idx: state.page2_idx };
  let lastCover = state.hasCover;
  let lastSingle = state.singlePageView;
  let lastState = state;
  let applyingSpread = false;
  const turnPage = updatePage;
  updatePage = function (index) {
    const oldPage = state.page_idx;
    const oldSecondPage = state.page2_idx;
    const layoutOnly = applyingSpread || lastState !== state ||
        lastCover !== state.hasCover || lastSingle !== state.singlePageView;
    lastCover = state.hasCover;
    lastSingle = state.singlePageView;
    lastState = state;
    turnPage(layoutOnly ? window.jidoujishoProgress.page_idx : index);
    if (!layoutOnly && (oldPage !== state.page_idx || oldSecondPage !== state.page2_idx)) {
      window.jidoujishoProgress.page_idx = state.page_idx;
      window.jidoujishoProgress.page2_idx = state.page2_idx;
    }
    if (window.jidoujishoAfterUpdatePage) {
      window.jidoujishoAfterUpdatePage(oldPage, oldSecondPage, layoutOnly);
    }
  };

  window.jidoujishoApplySpread = function () {
    const spread = window.jidoujishoSpread;
    state.singlePageView = spread.single;
    menuDoublePageView.checked = !spread.single;
    pc.style.columnGap = '0px';
    applyingSpread = true;
    try {
      updatePage(window.jidoujishoProgress.page_idx);
    } finally {
      applyingSpread = false;
    }
    if (spread.gutter > 0 && state.page2_idx >= 0) {
      for (let i = 0; i < 3; i++) {
        pc.style.columnGap = (spread.gutter / pz.getTransform().scale) + 'px';
        zoomDefault();
      }
    }
  };
  window.addEventListener('resize', function () {
    setTimeout(window.jidoujishoApplySpread, 100);
  });
}
''';

  /// This is executed upon page load and change.
  /// More accurate readability courtesy of
  /// https://github.com/birchill/10ten-ja-reader/blob/fbbbde5c429f1467a7b5a938e9d67597d7bd5ffa/src/content/get-text.ts#L314
  String javascriptToExecute = """
/*jshint esversion: 6 */
// yikes
setInterval(saveHandler, 6000);
function saveHandler() {
 console.log(JSON.stringify({
	    "jidoujisho-message-type": "save",
 }));
}

function tapToSelect(e) {
  if (e.target.tagName != 'P') {
    console.log(JSON.stringify({
				"index": -1,
				"text": '',
				"jidoujisho-message-type": "lookup",
        "x": e.clientX,
        "y": e.clientY,
        "sentence": "",
        "nextLine": "",
        "rawIndex": 0,
        "rawText": "",
			}));
    return;
  }

  if (getSelectionText()) {
    console.log(JSON.stringify({
				"index": -1,
				"text": getSelectionText(),
				"jidoujisho-message-type": "lookup",
        "x": e.clientX,
        "y": e.clientY,
        "sentence": "",
        "nextLine": "",
        "rawIndex": 0,
        "rawText": "",
			}));
    return;
  }

  var lineNumber = 0;
  var lastTextBox = e.target.closest('.textBox');
  if (lastTextBox == null) {
    return;
  }
  for (var i = 0; i < lastTextBox.children.length; i++) {
    if (lastTextBox.children[i] === e.target) {
      lineNumber = i;
    }
  } 
  var pageContainer = e.target.closest('.pageContainer');
  var backgroundStyle = pageContainer.style.backgroundImage;
  var imageUrl = backgroundStyle.substring(5, backgroundStyle.length - 2);

  var sentence = "";
  var result = document.caretRangeFromPoint(e.clientX, e.clientY);
  
  if (result != null) {
    sentence = lastTextBox.textContent;
  } else {
    console.log(JSON.stringify({
				"index": -1,
				"text": getSelectionText(),
				"jidoujisho-message-type": "lookup",
        "x": e.clientX,
        "y": e.clientY,
        "sentence": "",
        "nextLine": "",
        "rawIndex": 0,
        "rawText": "",
			}));
    return;
  }

  var selectedElement = result.startContainer;
  var paragraph = result.startContainer;
  var offsetNode = result.startContainer;
  var offset = result.startOffset;

  var adjustIndex = false;  

  if (!!offsetNode && offsetNode.nodeType === Node.TEXT_NODE && offset) {
      const range = new Range();
      range.setStart(offsetNode, offset - 1);
      range.setEnd(offsetNode, offset);

      const bbox = range.getBoundingClientRect();
      if (bbox.left <= e.x && bbox.right >= e.x &&
          bbox.top <= e.y && bbox.bottom >= e.y) {
          
          result.startOffset = result.startOffset - 1;
          adjustIndex = true;
      }
    }
  
  
  while (paragraph && paragraph.nodeName !== 'P') {
    paragraph = paragraph.parentNode;
  }
  if (paragraph === null) {
    paragraph = result.startContainer.parentNode;
  }
  var noFuriganaText = [];
  var noFuriganaNodes = [];
  var selectedFound = false;
  var index = 0;
  for (var value of paragraph.childNodes.values()) {
    if (value.nodeName === "#text") {
      noFuriganaText.push(value.textContent);
      noFuriganaNodes.push(value);
      if (selectedFound === false) {
        if (selectedElement !== value) {
          index = index + value.textContent.length;
        } else {
          index = index + result.startOffset;
          selectedFound = true;
        }
      }
    } else {
      for (var node of value.childNodes.values()) {
        if (node.nodeName === "#text") {
          noFuriganaText.push(node.textContent);
          noFuriganaNodes.push(node);
          if (selectedFound === false) {
            if (selectedElement !== node) {
              index = index + node.textContent.length;
            } else {
              index = index + result.startOffset;
              selectedFound = true;
            }
          }
        } else if (node.firstChild.nodeName === "#text" && node.nodeName !== "RT" && node.nodeName !== "RP") {
          noFuriganaText.push(node.firstChild.textContent);
          noFuriganaNodes.push(node.firstChild);
          if (selectedFound === false) {
            if (selectedElement !== node.firstChild) {
              index = index + node.firstChild.textContent.length;
            } else {
              index = index + result.startOffset;
              selectedFound = true;
            }
          }
        }
      }
    }
  }
  var text = noFuriganaText.join("");
  var offset = index;
  if (adjustIndex) {
    index = index - 1;
  }

  var nextLine = "";
  var nextElementSibling = e.target.nextElementSibling;

  if (nextElementSibling) {
    nextLine = nextElementSibling.textContent;
  }

  var rawText = "";
  for (var i = 0; i < lastTextBox.children.length; i++) {
    rawText += lastTextBox.children[i].textContent;
  }
  var rawIndex = 0;
  for (var i = 0; i < lastTextBox.children.length; i++) {
    if (i == lineNumber) {
      rawIndex += index;
      break;
    } else {
      rawIndex += lastTextBox.children[i].textContent.length;
    }
  } 
  
  var character = text[index];
  if (character) {
    // DOM selection uses CSS viewport coordinates; the Flutter popup uses
    // unzoomed screen points in the WebView.
    var zoom = ${Platform.isAndroid} && window.jidoujishoNativeZoom && window.visualViewport;
    console.log(JSON.stringify({
      "index": index,
      "text": text,
      "jidoujisho-message-type": "lookup",
      "x": e.clientX,
      "y": e.clientY,
      "popupX": zoom ? (e.clientX - zoom.offsetLeft) * zoom.scale : e.clientX,
      "popupY": zoom ? (e.clientY - zoom.offsetTop) * zoom.scale : e.clientY,
      "sentence": sentence,
      "imageUrl": imageUrl,
      "nextLine": nextLine,
      "rawIndex": rawIndex,
      "rawText": rawText,
    }));
    console.log(character);
  } else {
    console.log(JSON.stringify({
      "index": -1,
      "text": getSelectionText(),
      "jidoujisho-message-type": "lookup",
      "x": e.clientX,
      "y": e.clientY,
      "sentence": sentence,
      "imageUrl": imageUrl,
      "nextLine": nextLine,
      "rawIndex": 0,
      "rawText": "",
    }));
  }
}
function getSelectionText() {
  function getRangeSelectedNodes(range) {
      var node = range.startContainer;
      var endNode = range.endContainer;
      if (node == endNode) return [node];
      var rangeNodes = [];
      while (node && node != endNode) rangeNodes.push(node = nextNode(node));
      node = range.startContainer;
      while (node && node != range.commonAncestorContainer) {
        rangeNodes.unshift(node);
        node = node.parentNode;
      }
      return rangeNodes;
      function nextNode(node) {
        if (node.hasChildNodes()) return node.firstChild;
        else {
          while (node && !node.nextSibling) node = node.parentNode;
          if (!node) return null;
          return node.nextSibling;
        }
      }
    }
    var txt = "";
    var nodesInRange;
    var selection;
    if (window.getSelection) {
      selection = window.getSelection();
      if (!selection || !selection.rangeCount) {
        return '';
      }
      nodesInRange = getRangeSelectedNodes(selection.getRangeAt(0));
      nodes = nodesInRange.filter((node) => node.nodeName == "#text" && node.parentElement.nodeName !== "RT" && node.parentElement.nodeName !== "RP" && node.parentElement.parentElement.nodeName !== "RT" && node.parentElement.parentElement.nodeName !== "RP");
      if (selection.anchorNode === selection.focusNode) {
          txt = txt.concat(selection.anchorNode.textContent.substring(selection.baseOffset, selection.extentOffset));
      } else {
          for (var i = 0; i < nodes.length; i++) {
              var node = nodes[i];
              if (i === 0) {
                  txt = txt.concat(node.textContent.substring(selection.getRangeAt(0).startOffset));
              } else if (i === nodes.length - 1) {
                  txt = txt.concat(node.textContent.substring(0, selection.getRangeAt(0).endOffset));
              } else {
                  txt = txt.concat(node.textContent);
              }
          }
      }
    } else if (window.document.getSelection) {
      selection = window.document.getSelection();
      nodesInRange = getRangeSelectedNodes(selection.getRangeAt(0));
      nodes = nodesInRange.filter((node) => node.nodeName == "#text" && node.parentElement.nodeName !== "RT" && node.parentElement.nodeName !== "RP" && node.parentElement.parentElement.nodeName !== "RT" && node.parentElement.parentElement.nodeName !== "RP");
      if (selection.anchorNode === selection.focusNode) {
          txt = txt.concat(selection.anchorNode.textContent.substring(selection.baseOffset, selection.extentOffset));
      } else {
          for (var i = 0; i < nodes.length; i++) {
              var node = nodes[i];
              if (i === 0) {
                  txt = txt.concat(node.textContent.substring(selection.getRangeAt(0).startOffset));
              } else if (i === nodes.length - 1) {
                  txt = txt.concat(node.textContent.substring(0, selection.getRangeAt(0).endOffset));
              } else {
                  txt = txt.concat(node.textContent);
              }
          }
      }
    } else if (window.document.selection) {
      txt = window.document.selection.createRange().text;
    }
    return txt;
};

document.body.addEventListener('click', tapToSelect, true);

document.head.insertAdjacentHTML('beforebegin', `
<style>
rt {
  -webkit-touch-callout:none; /* iOS Safari */
  -webkit-user-select:none;   /* Chrome/Safari/Opera */
  -khtml-user-select:none;    /* Konqueror */
  -moz-user-select:none;      /* Firefox */
  -ms-user-select:none;       /* Internet Explorer/Edge */
  user-select:none;           /* Non-prefixed version */
}
rp {
  -webkit-touch-callout:none; /* iOS Safari */
  -webkit-user-select:none;   /* Chrome/Safari/Opera */
  -khtml-user-select:none;    /* Konqueror */
  -moz-user-select:none;      /* Firefox */
  -ms-user-select:none;       /* Internet Explorer/Edge */
  user-select:none;           /* Non-prefixed version */
}

::selection {
  color: white;
  background: rgba(255, 0, 0, 0.6);
}
</style>
`);

function selectTextForTextLength(x, y, index, length, whitespaceOffset, isSpaceDelimited) {
  var result = document.caretRangeFromPoint(x, y);

  var selectedElement = result.startContainer;
  var paragraph = result.startContainer;
  var offsetNode = result.startContainer;
  var offset = result.startOffset;

  var adjustIndex = false;

  if (isSpaceDelimited) {
    const range = new Range();
    range.setStart(offsetNode, index);
    range.setEnd(offsetNode, index);
    range.expand("word")

    var selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    return;
  } 

  if (!!offsetNode && offsetNode.nodeType === Node.TEXT_NODE && offset) {
      const range = new Range();
      range.setStart(offsetNode, offset - 1);
      range.setEnd(offsetNode, offset);

      const bbox = range.getBoundingClientRect();
      if (bbox.left <= x && bbox.right >= x &&
          bbox.top <= y && bbox.bottom >= y) {
          if (length == 1) {
            const range = new Range();
            range.setStart(offsetNode, result.startOffset - 1);
            range.setEnd(offsetNode, result.startOffset);

            var selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            return;
          }

          result.startOffset = result.startOffset - 1;
          adjustIndex = true;
      }
  }

  if (length == 1) {
    const range = new Range();
    range.setStart(offsetNode, result.startOffset);
    range.setEnd(offsetNode, result.startOffset + 1);

    var selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    return;
  }

  while (paragraph && paragraph.nodeName !== 'P') {
    paragraph = paragraph.parentNode;
  }
  if (paragraph === null) {
    paragraph = result.startContainer.parentNode;
  }
  var noFuriganaText = [];
  var lastNode;

  var endOffset = 0;
  var done = false;

  for (var value of paragraph.childNodes.values()) {
    if (done) {
      console.log(noFuriganaText.join());
      break;
    }
    
    if (value.nodeName === "#text") {
      endOffset = 0;
      lastNode = value;
      for (var i = 0; i < value.textContent.length; i++) {
        noFuriganaText.push(value.textContent[i]);
        endOffset = endOffset + 1;
        if (noFuriganaText.length >= length + index) {
          done = true;
          break;
        }
      }
    } else {
      for (var node of value.childNodes.values()) {
        if (done) {
          break;
        }

        if (node.nodeName === "#text") {
          endOffset = 0;
          lastNode = node;

          for (var i = 0; i < node.textContent.length; i++) {
            noFuriganaText.push(node.textContent[i]);
            endOffset = endOffset + 1;
            if (noFuriganaText.length >= length + index) {
              done = true;
              break;
            }
          }
        } else if (node.firstChild.nodeName === "#text" && node.nodeName !== "RT" && node.nodeName !== "RP") {
          endOffset = 0;
          lastNode = node.firstChild;
          for (var i = 0; i < node.firstChild.textContent.length; i++) {
            noFuriganaText.push(node.firstChild.textContent[i]);
            endOffset = endOffset + 1;
            if (noFuriganaText.length >= length + index) {
              done = true;
              break;
            }
          }
        }
      }
    }
  }

  const range = new Range();
  range.setStart(offsetNode, result.startOffset - adjustIndex + whitespaceOffset);
  range.setEnd(lastNode, endOffset);
  
  var selection = window.getSelection();
  selection.removeAllRanges();
  selection.addRange(range);
}
""";

  String get leftArrowSimulateJs => '''
    if (${mediaSource.volumePageTurningInverted}) {
      prevPage();
    } else {
      nextPage();
    }
    ''';

  String get rightArrowSimulateJs => '''
    if (${mediaSource.volumePageTurningInverted}) {
      nextPage();
    } else {
      prevPage();
    }
    ''';
}
