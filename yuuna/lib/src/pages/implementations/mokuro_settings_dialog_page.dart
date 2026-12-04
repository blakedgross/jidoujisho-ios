import 'package:flutter/material.dart';
import 'package:spaces/spaces.dart';
import 'package:yuuna/media.dart';
import 'package:yuuna/pages.dart';
import 'package:yuuna/utils.dart';

/// The content of the dialog used for managing Mokuro reader web settings.
class MokuroSettingsDialogPage extends BasePage {
  /// Create an instance of this page.
  const MokuroSettingsDialogPage({super.key});

  @override
  BasePageState createState() => _MokuroSettingsDialogPageState();
}

class _MokuroSettingsDialogPageState extends BasePageState {
  ReaderMokuroSource get source => ReaderMokuroSource.instance;
  bool _driveAccountBusy = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      contentPadding: MediaQuery.of(context).orientation == Orientation.portrait
          ? Spacing.of(context).insets.exceptBottom.big
          : Spacing.of(context).insets.exceptBottom.normal.copyWith(
                left: Spacing.of(context).spaces.semiBig,
                right: Spacing.of(context).spaces.semiBig,
              ),
      actionsPadding: Spacing.of(context).insets.exceptBottom.normal.copyWith(
            left: Spacing.of(context).spaces.normal,
            right: Spacing.of(context).spaces.normal,
            bottom: Spacing.of(context).spaces.normal,
            top: Spacing.of(context).spaces.extraSmall,
          ),
      content: buildContent(),
      actions: actions,
    );
  }

  List<Widget> get actions => [
        buildCloseButton(),
      ];

  Widget buildCloseButton() {
    return TextButton(
      child: Text(t.dialog_close),
      onPressed: () => Navigator.pop(context),
    );
  }

  Widget buildContent() {
    ScrollController contentController = ScrollController();

    return SizedBox(
      width: double.maxFinite,
      child: RawScrollbar(
        thickness: 3,
        thumbVisibility: true,
        controller: contentController,
        child: SingleChildScrollView(
          controller: contentController,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              buildHighlightOnTapSwitch(),
              buildEnablePageTurningSwitch(),
              buildInvertPageTurningSwitch(),
              buildUseDarkThemeSwitch(),
              buildExtendPageSwitch(),
              const Divider(),
              buildDriveProgress(),
            ],
          ),
        ),
      ),
    );
  }

  Widget buildDriveProgress() {
    final email = source.driveProgressEmail;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Google Drive reading progress'),
        Text(!source.driveProgressAvailable
            ? 'This build is not configured for Google Drive sign-in.'
            : email == null
                ? 'Connect to sync the page you last read in imported Mokuro volumes. Manga files stay on your device.'
                : 'Syncing bookmarks with $email.'),
        if (source.driveProgressAvailable)
          Wrap(
            children: [
              TextButton(
                onPressed: _driveAccountBusy
                    ? null
                    : () => _changeDriveAccount(source.connectDriveProgress),
                child: Text(email == null ? 'Connect Google Drive' : 'Reconnect'),
              ),
              if (email != null)
                TextButton(
                  onPressed: _driveAccountBusy
                      ? null
                      : () => _changeDriveAccount(source.disconnectDriveProgress),
                  child: const Text('Disconnect'),
                ),
            ],
          ),
        if (_driveAccountBusy) const LinearProgressIndicator(),
      ],
    );
  }

  Future<void> _changeDriveAccount(Future<void> Function() change) async {
    setState(() => _driveAccountBusy = true);
    try {
      await change();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Could not change the Drive connection. Try again.'),
        ));
      }
    } finally {
      if (mounted) {
        setState(() => _driveAccountBusy = false);
      }
    }
  }

  Widget buildEnablePageTurningSwitch() {
    ValueNotifier<bool> notifier =
        ValueNotifier<bool>(source.volumePageTurningEnabled);

    return Row(
      children: [
        Expanded(
          child: Text(t.volume_button_page_turning),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: notifier,
          builder: (_, value, __) {
            return Switch(
              value: value,
              onChanged: (value) {
                source.toggleVolumePageTurningEnabled();
                notifier.value = source.volumePageTurningEnabled;
              },
            );
          },
        )
      ],
    );
  }

  Widget buildInvertPageTurningSwitch() {
    ValueNotifier<bool> notifier =
        ValueNotifier<bool>(source.volumePageTurningInverted);

    return Row(
      children: [
        Expanded(
          child: Text(t.invert_volume_buttons),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: notifier,
          builder: (_, value, __) {
            return Switch(
              value: value,
              onChanged: (value) {
                source.toggleVolumePageTurningInverted();
                notifier.value = source.volumePageTurningInverted;
              },
            );
          },
        )
      ],
    );
  }

  Widget buildUseDarkThemeSwitch() {
    ValueNotifier<bool> notifier = ValueNotifier<bool>(source.useDarkTheme);

    return Row(
      children: [
        Expanded(
          child: Text(t.use_dark_theme),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: notifier,
          builder: (_, value, __) {
            return Switch(
              value: value,
              onChanged: (value) {
                source.toggleUseDarkTheme();
                notifier.value = source.useDarkTheme;
              },
            );
          },
        )
      ],
    );
  }

  Widget buildExtendPageSwitch() {
    ValueNotifier<bool> notifier =
        ValueNotifier<bool>(source.extendPageBeyondNavigationBar);

    return Row(
      children: [
        Expanded(
          child: Text(t.extend_page_beyond_navbar),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: notifier,
          builder: (_, value, __) {
            return Switch(
              value: value,
              onChanged: (value) {
                source.toggleExtendPageBeyondNavigationBar();
                notifier.value = source.extendPageBeyondNavigationBar;
              },
            );
          },
        )
      ],
    );
  }

  Widget buildHighlightOnTapSwitch() {
    ValueNotifier<bool> notifier = ValueNotifier<bool>(source.highlightOnTap);

    return Row(
      children: [
        Expanded(
          child: Text(t.highlight_on_tap),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: notifier,
          builder: (_, value, __) {
            return Switch(
              value: value,
              onChanged: (value) {
                source.toggleHighlightOnTap();
                notifier.value = source.highlightOnTap;
              },
            );
          },
        )
      ],
    );
  }
}
