import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Model choices for the text-only OpenAI Chat Completions client.
class OpenAiChatModels {
  OpenAiChatModels._();

  static final Uri _endpoint = Uri.https('api.openai.com', '/v1/models');
  static final RegExp _snapshot = RegExp(r'-\d{4}-\d{2}-\d{2}$');
  static final RegExp _chatFamily = RegExp(
    r'^(?:gpt-(?:3\.5|[4-9]|[1-9]\d+)(?:\.\d+|o)?|o[1-9]\d*|chatgpt-4o|chat-latest)(?:-|$)',
  );
  static final RegExp _specializedVariant = RegExp(
    r'-(?:audio|realtime|live|tts|transcrib[a-z]*|translat[a-z]*|instruct|'
    r'embedding|moderation|image|search|codex|pro|deep-research|cyber|completions)(?:-|$)',
  );

  static const _standard = {'low', 'medium', 'high'};
  static const _originalGpt5 = {'minimal', ..._standard};
  static const _gpt51 = {'none', ..._standard};
  static const _extended = {'none', ..._standard, 'xhigh'};
  static const _requiredReasoning = {..._standard, 'xhigh', 'max'};
  static const _fullRange = {'none', ..._requiredReasoning};

  // General-purpose aliases with Chat Completions support in the OpenAI
  // catalog, including deprecated models that have not shut down. Snapshots
  // and fine-tunes come from the account rather than this offline list.
  // https://developers.openai.com/api/docs/models/all
  // https://developers.openai.com/api/docs/guides/reasoning#reasoning-effort
  static const Map<String, Set<String>> _publicModels = {
    'gpt-6.2-astra': _requiredReasoning,
    'gpt-6.2-sol': _requiredReasoning,
    'gpt-6.1-sol': _requiredReasoning,
    'gpt-6.1-terra': _fullRange,
    'gpt-6-astra': _requiredReasoning,
    'gpt-6-sol': _fullRange,
    'gpt-6-luna': _fullRange,
    'gpt-5.6-sol': _fullRange,
    'gpt-5.6-terra': _fullRange,
    'gpt-5.6-luna': _fullRange,
    'gpt-5.5': _extended,
    'gpt-5.4': _extended,
    'gpt-5.4-mini': _extended,
    'gpt-5.4-nano': _extended,
    'gpt-5.2': _extended,
    'gpt-5.1': _gpt51,
    'gpt-5': _originalGpt5,
    'gpt-5-mini': _originalGpt5,
    'gpt-5-nano': _originalGpt5,
    'o3': _standard,
    'chat-latest': {},
    'gpt-4.1': {},
    'gpt-4.1-mini': {},
    'gpt-4o': {},
    'gpt-4o-mini': {},
  };

  /// Public text models available as choices if account discovery fails.
  static Iterable<String> get fallback => _publicModels.keys;

  /// Returns an explicitly supported effort or leaves it to the model.
  static String? compatibleReasoningEffort(String model, String effort) {
    if (effort.isEmpty) {
      return null;
    }
    final base = _baseModel(model).replaceFirst(_snapshot, '');
    final supported = _publicModels[base] ??
        switch (base) {
          'o1' || 'o3-mini' || 'o4-mini' => _standard,
          _ => const <String>{},
        };
    return supported.contains(effort) ? effort : null;
  }

  /// Lists likely text chat models visible to this key, or returns no choices
  /// if discovery fails. The caller owns [client]. No conversation is sent.
  static Future<List<String>> fetch({
    required http.Client client,
    required String apiKey,
  }) async {
    if (apiKey.isEmpty) {
      return const [];
    }

    final request = http.Request('GET', _endpoint)
      ..headers['Authorization'] = 'Bearer $apiKey'
      ..followRedirects = false;
    try {
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) {
        return const [];
      }

      final json = jsonDecode(utf8.decode(response.bodyBytes));
      if (json is! Map<String, dynamic> || json['data'] is! List) {
        return const [];
      }
      final now = DateTime.now().toUtc();
      final models = <String>{};
      for (final item in json['data'] as List) {
        if (item is! Map<String, dynamic>) {
          continue;
        }
        final id = item['id'];
        if (id is! String || !_isTextChatModel(id)) {
          continue;
        }
        final shutdown = item['shutdown_date'];
        final date =
            shutdown is String ? DateTime.tryParse('${shutdown}T00:00:00Z') : null;
        if (date == null || date.isAfter(now)) {
          models.add(id);
        }
      }
      return models.toList()..sort((a, b) => b.compareTo(a));
    } on http.ClientException {
      return const [];
    } on TimeoutException {
      return const [];
    } on FormatException {
      return const [];
    }
  }

  // The Models API supplies IDs but no endpoint or modality capabilities.
  // Recognize general chat families and reject known specialized variants.
  static bool _isTextChatModel(String id) {
    final base = _baseModel(id);
    return _chatFamily.hasMatch(base) && !_specializedVariant.hasMatch(base);
  }

  static String _baseModel(String id) {
    if (!id.startsWith('ft:')) {
      return id;
    }
    final end = id.indexOf(':', 3);
    return end < 0 ? '' : id.substring(3, end);
  }
}
