import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:spaces/spaces.dart';
import 'package:yuuna/media.dart';
import 'package:yuuna/pages.dart';
import 'package:yuuna/src/utils/misc/openai_chat_models.dart';
import 'package:yuuna/utils.dart';

/// The content of the dialog used for managing ChatGPT settings.
class ChatgptSettingsDialogPage extends BasePage {
  /// Create an instance of this page.
  const ChatgptSettingsDialogPage({super.key});

  @override
  BasePageState createState() => _ChatgptSettingsDialogPageState();
}

class _ChatgptSettingsDialogPageState extends BasePageState {
  late final TextEditingController _apiKeyController;
  final ScrollController _contentController = ScrollController();
  late String _selectedModel;
  List<String> _accountModels = const [];
  http.Client? _modelClient;

  @override
  void initState() {
    super.initState();

    _apiKeyController =
        TextEditingController(text: ReaderChatgptSource.instance.apiKey ?? '');
    _selectedModel = ReaderChatgptSource.instance.model;
    unawaited(_refreshModels());
  }

  @override
  void dispose() {
    _apiKeyController.dispose();
    _contentController.dispose();
    _modelClient?.close();
    super.dispose();
  }

  void _saveApiKey(String value) {
    final source = ReaderChatgptSource.instance;
    final apiKey = value.trim();
    if (apiKey == (source.apiKey ?? '')) {
      return;
    }
    unawaited(source.setApiKey(apiKey));
    _modelClient?.close();
    setState(() {
      _modelClient = null;
      _accountModels = const [];
    });
  }

  Future<void> _refreshModels() async {
    final apiKey = ReaderChatgptSource.instance.apiKey;
    if (apiKey == null || apiKey.isEmpty || _modelClient != null) {
      return;
    }
    final client = http.Client();
    setState(() => _modelClient = client);
    try {
      final models = await OpenAiChatModels.fetch(client: client, apiKey: apiKey);
      if (mounted && identical(_modelClient, client)) {
        _accountModels = models;
      }
    } finally {
      if (mounted && identical(_modelClient, client)) {
        client.close();
        setState(() => _modelClient = null);
      }
    }
  }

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
    return RawScrollbar(
      thickness: 3,
      thumbVisibility: true,
      controller: _contentController,
      child: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          controller: _contentController,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              buildApiKeyField(),
              const Space.normal(),
              buildModelPicker(),
              const Space.normal(),
              buildReasoningEffortDropdown(),
            ],
          ),
        ),
      ),
    );
  }

  Widget buildApiKeyField() {
    return TextField(
      onChanged: _saveApiKey,
      onSubmitted: (_) => unawaited(_refreshModels()),
      controller: _apiKeyController,
      obscureText: true,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        floatingLabelBehavior: FloatingLabelBehavior.always,
        labelText: t.api_key,
        suffixIcon: IconButton(
          tooltip:
              MaterialLocalizations.of(context).refreshIndicatorSemanticLabel,
          onPressed: _modelClient != null ||
                  ReaderChatgptSource.instance.apiKey == null
              ? null
              : _refreshModels,
          icon: _modelClient == null
              ? const Icon(Icons.refresh)
              : const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
        ),
      ),
    );
  }

  Widget buildModelPicker() {
    final options = <String>{
      if (_accountModels.isEmpty) ...[
        ReaderChatgptSource.defaultModel,
        ...OpenAiChatModels.fallback,
      ] else
        ..._accountModels,
      _selectedModel,
    };
    return InputDecorator(
      decoration: InputDecoration(labelText: t.openai_model),
      child: JidoujishoDropdown<String>(
        options: options.toList(),
        initialOption: _selectedModel,
        generateLabel: (model) => model,
        onChanged: (model) {
          if (model != null) {
            setState(() => _selectedModel = model);
            unawaited(ReaderChatgptSource.instance.setModel(model));
          }
        },
      ),
    );
  }

  /// Reasoning efforts to pick from. The empty string leaves the effort to
  /// the model, for models without reasoning.
  static const List<String> reasoningEfforts = [
    '',
    'none',
    'low',
    'medium',
    'high',
  ];

  Widget buildReasoningEffortDropdown() {
    String effort = ReaderChatgptSource.instance.reasoningEffort;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: Spacing.of(context).insets.onlyLeft.small,
          child: Text(
            t.openai_reasoning_effort,
            style: TextStyle(
              fontSize: 10,
              color: theme.unselectedWidgetColor,
            ),
          ),
        ),
        JidoujishoDropdown<String>(
          options: reasoningEfforts,
          initialOption: reasoningEfforts.contains(effort) ? effort : 'low',
          generateLabel: (effort) => effort.isEmpty
              ? t.openai_reasoning_model_default
              : effort[0].toUpperCase() + effort.substring(1),
          onChanged: (effort) {
            ReaderChatgptSource.instance.setReasoningEffort(effort!);
          },
        ),
      ],
    );
  }
}
