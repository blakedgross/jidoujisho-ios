"""Adapter for the installed AwesomeTTS Anki add-on (1436550454)."""

import sys
from collections.abc import Callable
from pathlib import Path

from .japanese import _is_mp3

ADDON = '1436550454.awesometts'
MAX_MP3 = 8 * 1024 * 1024


def _addon():
    # Don't activate another add-on ourselves, or depend on its import order.
    module = sys.modules.get(ADDON)
    if module is not None and hasattr(module, 'router') and hasattr(module, 'config'):
        return module
    return None


def voices() -> dict[str, dict]:
    module = _addon()
    if module is None:
        return {}
    options = {}
    if sys.platform == 'darwin':
        try:
            voice_list = next(item['values'] for item in module.router.get_options('say') if item['key'] == 'voice')
        except (EnvironmentError, KeyError, StopIteration, ValueError):
            voice_list = []
        for name, label in sorted(voice_list, key=lambda item: item[0] != 'Kyoko'):
            if label.endswith('(ja-JP)'):
                options[f'On this Mac · {name}'] = {'service': 'say', 'voice': name, 'speed': 175}
    for name, preset in module.config['presets'].items():
        if isinstance(preset, dict) and preset.get('service'):
            options[f'AwesomeTTS preset · {name}'] = dict(preset)
    options['Google Translate · Japanese (online)'] = {'service': 'google', 'voice': 'ja'}
    return options


def synthesize(text: str, voice: dict, on_done: Callable[[bytes | None, str | None], None]) -> None:
    """Call from the Anki GUI thread, like the AwesomeTTS browser generator."""
    module = _addon()
    if module is None:
        on_done(None, 'Enable AwesomeTTS and restart Anki.')
        return

    def okay(path):
        try:
            with Path(path).open('rb') as audio:
                raw = audio.read(MAX_MP3 + 1)
            if len(raw) > MAX_MP3 or not _is_mp3(raw):
                raise ValueError('Invalid or oversized MP3')
        except (OSError, ValueError):
            on_done(None, 'AwesomeTTS did not produce a usable MP3.')
            return
        on_done(raw, None)

    def fail(error, _text):
        # Some backends include request URLs and credentials in their errors.
        on_done(None, f'AwesomeTTS failed ({type(error).__name__}). Check the voice in AwesomeTTS.')

    try:
        module.router(
            svc_id=voice['service'], text=text, options=dict(voice),
            callbacks={'okay': okay, 'fail': fail},
        )
    except (AttributeError, KeyError, RuntimeError, ValueError) as error:
        fail(error, text)
