import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:yuuna/src/utils/misc/openai_chat_models.dart';

Future<void> main() async {
  final fallback = OpenAiChatModels.fallback;
  _expect(fallback.toSet().length == fallback.length, 'unique fallback IDs');
  _expect(
    fallback.toSet().containsAll([
      'gpt-6.2-astra',
      'gpt-6.2-sol',
      'gpt-6.1-terra',
      'gpt-6.1-sol',
      'gpt-6-luna',
      'gpt-5.6-luna',
      'gpt-5.4',
      'gpt-5.4-mini',
      'chat-latest',
      'gpt-4.1',
    ]),
    'new and previously selectable text models are available offline',
  );

  var requests = 0;
  final client = MockClient((request) async {
    requests++;
    _expect(request.method == 'GET', 'catalog uses GET');
    _expect(
      request.url.toString() == 'https://api.openai.com/v1/models',
      'catalog uses only the official endpoint',
    );
    _expect(request.body.isEmpty, 'no conversation or other request body');
    _expect(
      request.headers['authorization'] == 'Bearer catalog-test-key',
      'catalog uses the provided key only in the authorization header',
    );
    _expect(!request.followRedirects, 'no credential forwarding on redirects');
    return http.Response(
      jsonEncode({
        'data': [
          {'id': 'gpt-6.2-sol'},
          {'id': 'gpt-7-mini-2027-01-08'},
          {'id': 'gpt-6.2-sol'},
          {'id': 'chat-latest'},
          {'id': 'o3'},
          {'id': 'ft:gpt-4.1:org:demo:123'},
          {'id': 'ft:gpt-4o-mini-2024-07-18:org:demo:456'},
          {'id': 'ft:davinci-002:org:demo:789'},
          {'id': 'gpt-5.5-pro'},
          {'id': 'gpt-5.3-codex'},
          {'id': 'o3-deep-research'},
          {'id': 'gpt-6-cyber'},
          {'id': 'gpt-4o-audio-preview'},
          {'id': 'gpt-4o-realtime-preview'},
          {'id': 'gpt-4o-mini-transcribe'},
          {'id': 'gpt-4o-mini-tts'},
          {'id': 'gpt-4o-search-preview'},
          {'id': 'gpt-image-2.6-flare'},
          {'id': 'gpt-oss-120b'},
          {'id': 'text-embedding-3-small'},
          {'id': 'omni-moderation-latest'},
          {'id': 'whisper-1'},
          {'id': 'gpt-4.1-nano', 'shutdown_date': '2000-01-01'},
          {'id': 'gpt-4.1', 'shutdown_date': '2099-01-01'},
          {'id': 42},
          null,
        ],
      }),
      200,
    );
  });
  try {
    final absentKey = await OpenAiChatModels.fetch(client: client, apiKey: '');
    _expect(requests == 0 && absentKey.isEmpty, 'no discovery with no key');

    final models = await OpenAiChatModels.fetch(
      client: client,
      apiKey: 'catalog-test-key',
    );
    const eligible = {
      'gpt-6.2-sol',
      'gpt-7-mini-2027-01-08',
      'chat-latest',
      'o3',
      'ft:gpt-4.1:org:demo:123',
      'ft:gpt-4o-mini-2024-07-18:org:demo:456',
      'gpt-4.1',
    };
    _expect(
      requests == 1 &&
          models.length == eligible.length &&
          models.every(eligible.contains),
      'only distinct chat-capable text IDs are discovered: $models',
    );
  } finally {
    client.close();
  }

  for (final response in [
    http.Response('', 401),
    http.Response('', 302),
    http.Response('not JSON', 200),
    http.Response('{"data":{}}', 200),
  ]) {
    final unavailable = MockClient((_) async => response);
    try {
      final models = await OpenAiChatModels.fetch(
        client: unavailable,
        apiKey: 'catalog-test-key',
      );
      _expect(models.isEmpty, 'unavailable catalog leaves the offline choices');
    } finally {
      unavailable.close();
    }
  }

  final reasoningEffort = OpenAiChatModels.compatibleReasoningEffort;
  _expect(reasoningEffort('gpt-6-luna', 'low') == 'low', 'unchanged default');
  _expect(reasoningEffort('gpt-5.4', 'none') == 'none', 'supported opt-out');
  _expect(reasoningEffort('gpt-6.2-astra', 'none') == null, 'required reasoning');
  _expect(reasoningEffort('gpt-6.2-sol', 'high') == 'high', 'compatible effort');
  _expect(reasoningEffort('gpt-5-mini-2025-08-07', 'low') == 'low', 'snapshot');
  _expect(reasoningEffort('gpt-5-mini', 'none') == null, 'original GPT-5 levels');
  _expect(reasoningEffort('gpt-4.1', 'low') == null, 'non-reasoning model');
  _expect(reasoningEffort('chat-latest', 'low') == null, 'instant chat model');
  _expect(reasoningEffort('ft:gpt-4o:org:demo:123', 'low') == null, 'fine-tune');
  _expect(reasoningEffort('gpt-7-mini', 'low') == null, 'undocumented effort');
  _expect(reasoningEffort('gpt-6-luna', '') == null, 'use model default');
}

void _expect(bool condition, String message) {
  if (!condition) {
    throw StateError(message);
  }
}
