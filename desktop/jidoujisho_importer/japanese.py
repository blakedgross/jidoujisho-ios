"""Japanese text and exact-reading Kanjium pitch."""

import re
import unicodedata
from dataclasses import dataclass
from functools import lru_cache
from html import escape
from html.parser import HTMLParser
from pathlib import Path

SMALL_KANA = frozenset('ぁぃぅぇぉゃゅょゎ')
KANA = re.compile(r'[ぁ-ゖー]+')
RUBY = re.compile(r'([^\s{}\[\]]*?)\[([^\[\]]*)\]([^\s{}\[\]]*)\Z')
BRACKETS = re.compile(r'\[[^\[\]]*\]')
BOLD = re.compile(r'<(b|strong)\b[^>]*>(.*?)</\1\s*>', re.I | re.S)
JAPANESE = r'[\u3040-\u30ff\u3400-\u9fff々〆〇]'
SENTENCE_PART = re.compile(
    r"""(<!--[\s\S]*?-->|</?[A-Za-z](?:[^"'<>]|"[^"]*"|'[^']*')*>|\{[^{}]*\}|&[\w#]+;)|([^\s<>{}&]+)"""
)
PARTICLES = ('には', 'では', 'にも', 'から', 'まで', 'より', 'だけ',
             'が', 'に', 'の', 'は', 'を', 'へ', 'で', 'と', 'も', 'や', 'よ', 'ね', 'ぞ', 'さ', 'か')
ATTACHED_PARTICLES = (*PARTICLES, 'っ')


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


def _accent(readings, reading):
    morae = sum(kana not in SMALL_KANA for kana in reading)
    drops = [n for n in readings.get(reading, ()) if 0 <= n <= morae]
    return ','.join(_migaku_pitch(n, morae) for n in drops), drops


def _annotation(word, reading, pitch, original=''):
    _, separator, lemma = original.split(';', 1)[0].partition(',')
    return f'{escape(word)}[{reading}{separator}{escape(lemma)};{pitch}]'


def annotate_sentence(sentence: str) -> str:
    """Add lexical pitch to existing Migaku tokens, not sentence intonation."""
    dictionary = _pitches()

    def annotate(part):
        token = part[2]
        if token is None:
            return part[0]
        ruby = RUBY.fullmatch(token)
        if ruby is None:
            reading = _kana(token)
            # Standalone particles don't have the accent of their homophones.
            if len(reading) < 2 or reading in PARTICLES or not KANA.fullmatch(reading):
                return token
            pitch, _ = _accent(dictionary.get(_word(token), {}), reading)
            return _annotation(token, '', pitch) if pitch else token

        prefix, original, suffix = ruby.groups()
        base_reading = original.split(';', 1)[0].split(',', 1)[0]
        # Previously generated kana-only tokens omit ruby but have a reading.
        if not base_reading:
            base_reading = prefix
        reading = _kana(base_reading + suffix)
        if not KANA.fullmatch(reading):
            return token
        pitch, _ = _accent(dictionary.get(_word(prefix + suffix), {}), reading)
        if pitch:
            ruby_reading = reading if original.split(';', 1)[0] or suffix else ''
            return _annotation(prefix + suffix, ruby_reading, pitch, original)
        if ';' in original:
            return token
        # The exporter can attach a particle to a ruby token. Match the
        # longest attested surface and keep the unaccented particle separate.
        # Never transfer a dictionary form's pitch onto a conjugated word.
        for particle in ATTACHED_PARTICLES:
            if not suffix.endswith(particle):
                continue
            stem = suffix[:-len(particle)]
            surface = prefix + stem
            reading = _kana(base_reading + stem)
            pitch, _ = _accent(dictionary.get(_word(surface), {}), reading)
            if pitch:
                return f'{_annotation(surface, reading, pitch, original)} {particle}'
        return token

    return SENTENCE_PART.sub(annotate, sentence)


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
    pitch, drops = _accent(readings, reading)
    if not pitch:
        return Target(word, reading, None, 'No exact Kanjium pitch for this reading', query)
    annotated = _annotation(word, reading, pitch, match[2] if match else '')
    numbers = ', '.join(map(str, drops))
    return Target(word, reading, annotated, f'Kanjium: {numbers}', query)

def _is_mp3(raw):
    return len(raw) > 128 and (raw.startswith(b'ID3') or (raw[0] == 0xff and raw[1] & 0xe0 == 0xe0))
