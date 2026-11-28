"""Japanese text, exact-reading Kanjium pitch, and Forvo API recordings."""

import json
import re
import unicodedata
from dataclasses import dataclass
from functools import lru_cache
from html import escape, unescape
from html.parser import HTMLParser
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlsplit
from urllib.request import Request, urlopen

SMALL_KANA = frozenset('ぁぃぅぇぉゃゅょゎ')
KANA = re.compile(r'[ぁ-ゖー]+')
RUBY = re.compile(r'([^\s{}\[\]]*?)\[([^\[\]]*)\]([^\s{}\[\]]*)\Z')
BRACKETS = re.compile(r'\[[^\[\]]*\]')
BOLD = re.compile(r'<(b|strong)\b[^>]*>(.*?)</\1\s*>', re.I | re.S)
JAPANESE = r'[\u3040-\u30ff\u3400-\u9fff々〆〇]'


@dataclass(frozen=True)
class Target:
    word: str
    reading: str
    annotated: str | None
    status: str
    forvo_query: str | None


class _Text(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.hidden = []
        self.parts = []

    def handle_starttag(self, tag, attrs):
        if tag in ('rt', 'rp', 'script', 'style'):
            self.hidden.append(tag)
        elif tag in ('br', 'div', 'p') and not self.hidden:
            self.parts.append(' ')

    def handle_endtag(self, tag):
        if self.hidden and self.hidden[-1] == tag:
            self.hidden.pop()
        elif tag in ('div', 'p') and not self.hidden:
            self.parts.append(' ')

    def handle_data(self, data):
        if not self.hidden:
            self.parts.append(data)


def _plain(html):
    parser = _Text()
    parser.feed(html)
    parser.close()
    return ''.join(parser.parts)


def speech_text(sentence: str) -> str:
    """Keep the displayed Japanese and punctuation; remove ruby and token spaces."""
    text = BRACKETS.sub('', _plain(sentence)).translate(str.maketrans('', '', '{}'))
    text = re.sub(rf'(?<={JAPANESE})\s+(?={JAPANESE})', '', text)
    text = re.sub(r'\s+([、。！？；：，．！？…」』）])', r'\1', text)
    text = re.sub(r'([「『（])\s+', r'\1', text)
    return ' '.join(text.split())


def _word(text):
    return unicodedata.normalize('NFKC', text).strip()


def _kana(text):
    return ''.join(chr(ord(c) - 96) if 'ァ' <= c <= 'ヶ' else c for c in _word(text))


def _split_target(text):
    text = _plain(text).strip()
    match = RUBY.fullmatch(text)
    if not match:
        word = _word(text)
        reading = _kana(word)
        return word, reading if KANA.fullmatch(reading) else '', None
    prefix, annotation, suffix = match.groups()
    reading = annotation.split(';', 1)[0].split(',', 1)[0]
    return _word(prefix + suffix), _kana(reading + suffix), match


@lru_cache(maxsize=1)
def _pitches():
    entries = {}
    with Path(__file__).with_name('kanjium-accents.txt').open(encoding='utf-8-sig') as source:
        for line in source:
            columns = line.rstrip('\r\n').split('\t')
            if len(columns) != 3:
                continue
            word, reading, accent = columns
            values = tuple(int(n) for n in accent.split(',') if n.isascii() and n.isdecimal())
            if values:
                entries.setdefault(_word(word), {}).setdefault(_kana(reading), {}).update(dict.fromkeys(values))
    return entries


def _migaku_pitch(drop, morae):
    if drop == 0:
        return 'h'
    if drop == 1:
        return 'a'
    return 'o' if drop == morae else f'n{drop}'


def lookup_target(target: str, sentence: str) -> Target:
    word, reading, match = _split_target(target)
    if not word or not KANA.fullmatch(reading):
        return Target(word, reading, None, 'No usable target reading; not guessed', None)
    for bold in BOLD.finditer(sentence):
        surface, context_reading, _ = _split_target(bold[2])
        if word == surface and context_reading and reading != context_reading:
            return Target(word, reading, None, f'Review: sentence reads {context_reading}, target reads {reading}', None)

    # Compare dictionary forms only; an inflected surface need not share the
    # same accent as the target, and a homograph must never inherit its pitch.
    readings = _pitches().get(word, {})
    query = word if set(readings) == {reading} else reading
    morae = sum(kana not in SMALL_KANA for kana in reading)
    drops = [n for n in readings.get(reading, ()) if 0 <= n <= morae]
    if not drops:
        return Target(word, reading, None, 'No exact Kanjium pitch for this reading', query)
    pitch = ','.join(_migaku_pitch(n, morae) for n in drops)
    lemma = ''
    if match:
        _, annotation, _ = match.groups()
        _, separator, lemma = annotation.split(';', 1)[0].partition(',')
        lemma = separator + escape(lemma)
    # Include okurigana in the graph; Migaku distributes the full reading
    # against the full spelling instead of graphing just the kanji prefix.
    annotated = f'{escape(word)}[{reading}{lemma};{pitch}]'
    numbers = ', '.join(map(str, drops))
    return Target(word, reading, annotated, f'Kanjium: {numbers}', query)


def download_forvo(query: str, key: str) -> bytes | None:
    """Look up Japanese recordings through the official API, not public pages."""
    endpoint = (
        f'https://apifree.forvo.com/key/{quote(key, safe="")}/format/json/'
        f'action/word-pronunciations/word/{quote(query, safe="")}/'
        'language/ja/order/rate-desc/limit/10'
    )
    try:
        with urlopen(Request(endpoint, headers={'Accept': 'application/json'}), timeout=15) as response:
            data = json.loads(response.read(512 * 1024))
        items = data.get('items') if isinstance(data, dict) else None
        if not isinstance(items, list):
            raise ValueError('Forvo did not return pronunciations. Check the API key and plan.')
        for item in items:
            if not isinstance(item, dict) or _word(unescape(str(item.get('word', '')))) != _word(query):
                continue
            url = item.get('pathmp3')
            if not isinstance(url, str):
                continue
            if url.startswith('//'):
                url = 'https:' + url
            if url.startswith('http://'):
                url = 'https://' + url[len('http://'):]
            parsed = urlsplit(url)
            if parsed.scheme != 'https' or not parsed.hostname or not parsed.hostname.endswith('.forvo.com'):
                continue
            with urlopen(url, timeout=15) as response:
                raw = response.read(8 * 1024 * 1024 + 1)
            if len(raw) <= 8 * 1024 * 1024 and _is_mp3(raw):
                return raw
            raise ValueError('Forvo returned an invalid or oversized MP3.')
        return None
    except HTTPError as error:
        raise ValueError(f'Forvo returned HTTP {error.code}. Check the API key, plan, or quota.') from None
    except (URLError, TimeoutError):
        raise ValueError('Could not connect to Forvo.') from None
    except (json.JSONDecodeError, UnicodeError):
        raise ValueError('Forvo returned an invalid response.') from None


def _is_mp3(raw):
    return len(raw) > 128 and (raw.startswith(b'ID3') or (raw[0] == 0xff and raw[1] & 0xe0 == 0xe0))
