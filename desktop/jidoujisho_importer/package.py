"""Read and enrich Yuuna's schema-11 Migaku Japanese Targeted Sentence exports."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import sqlite3
import stat
import unicodedata
import zipfile
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import BinaryIO, Iterator

_DB = "collection.anki2"
_MEDIA = "media"
_MODEL_ID = 1687936123297
_MODEL_NAME = "Migaku Japanese Targeted Sentence"
_FIELDS = (
    "Sentence", "Translation", "Target Word", "Definitions", "Screenshot",
    "Sentence Audio", "Word Audio", "Images", "Example Sentences",
    "Is Vocabulary Card", "Is Audio Card",
)
_SENTENCE, _TARGET, _SENTENCE_AUDIO, _WORD_AUDIO = 0, 2, 5, 6
_SEP = "\x1f"
_CHUNK = 128 * 1024
_TABLE_COLUMNS = {
    "col": "id crt mod scm ver dty usn ls conf models decks dconf tags",
    "notes": "id guid mid mod usn tags flds sfld csum flags data",
    "cards": "id nid did ord mod usn type queue due ivl factor reps lapses left odue odid flags data",
    "revlog": "id cid usn ease ivl lastIvl factor time type",
    "graves": "usn oid type",
}
_INVALID_FILENAME = re.compile(r'[<>:"/\\|?*\x00-\x1f\x7f]')
_DEVICE_NAME = re.compile(r"(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])", re.I)


@dataclass(frozen=True, slots=True)
class CardNote:
    id: int
    sentence: str
    target: str
    word_audio: str
    sentence_audio: str


@dataclass(frozen=True, slots=True)
class Enrichment:
    target: str | None = None
    word_audio: bytes | None = None
    sentence_audio: bytes | None = None
    sentence: str | None = None


@dataclass(frozen=True, slots=True)
class Package:
    notes: list[CardNote]
    _source: Path
    _signature: tuple[int, int, int, int, int]


def _signature(info: os.stat_result) -> tuple[int, int, int, int, int]:
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _unique_object(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key: {key!r}")
        result[key] = value
    return result


def _media_key(name: str) -> str:
    return unicodedata.normalize("NFC", name).casefold()


def _manifest(archive: zipfile.ZipFile) -> dict[str, str]:
    members = set()
    for member in archive.infolist():
        name = member.orig_filename
        kind = stat.S_IFMT(member.external_attr >> 16) if member.create_system == 3 else 0
        if (
            name != member.filename
            or name in members
            or (name not in (_DB, _MEDIA) and not re.fullmatch(r"0|[1-9][0-9]*", name))
            or kind not in (0, stat.S_IFREG)
            or member.flag_bits & 1
            or member.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
        ):
            raise ValueError(f"Unsupported or duplicate archive member: {name!r}")
        members.add(name)
    if not {_DB, _MEDIA} <= members:
        raise ValueError("Expected a legacy Yuuna package with collection.anki2 and media")

    media = json.loads(archive.read(_MEDIA), object_pairs_hook=_unique_object)
    if not isinstance(media, dict) or media.keys() != members - {_DB, _MEDIA}:
        raise ValueError("Media map does not match the numeric archive members")
    filenames = set()
    for name in media.values():
        if (
            not isinstance(name, str)
            or not name
            or name.endswith((".", " "))
            or _INVALID_FILENAME.search(name)
            or _DEVICE_NAME.fullmatch(name.partition(".")[0].rstrip())
            or len(name.encode("utf-8")) > 255
        ):
            raise ValueError(f"Unsafe media filename: {name!r}")
        key = _media_key(name)
        if key in filenames:
            raise ValueError(f"Colliding media filename: {name!r}")
        filenames.add(key)
    return media


def _copy_member(archive: zipfile.ZipFile, name: str, destination: BinaryIO) -> None:
    with archive.open(name) as source:
        shutil.copyfileobj(source, destination, _CHUNK)


def _copy_database(archive: zipfile.ZipFile, database: Path) -> None:
    with database.open("xb") as output:
        _copy_member(archive, _DB, output)


def _schema(connection: sqlite3.Connection) -> int:
    # No virtual tables, triggers, views, or hidden columns may participate in
    # reading or updating the copied database. Never open the original via SQLite.
    connection.execute("PRAGMA trusted_schema = OFF")
    objects = connection.execute("SELECT name, type, tbl_name FROM sqlite_schema").fetchall()
    if any(
        table not in _TABLE_COLUMNS or kind not in ("table", "index")
        for _, kind, table in objects
    ):
        raise ValueError("Unexpected objects in legacy collection")
    tables = {
        name: kind for schema, name, kind, *_ in connection.execute("PRAGMA table_list")
        if schema == "main" and name != "sqlite_schema"
    }
    if tables != dict.fromkeys(_TABLE_COLUMNS, "table"):
        raise ValueError("Expected ordinary schema-11 collection tables")
    for table, expected in _TABLE_COLUMNS.items():
        columns = connection.execute(f"PRAGMA table_xinfo({table})").fetchall()
        if [row[1] for row in columns] != expected.split() or any(row[6] for row in columns):
            raise ValueError(f"Unexpected legacy collection columns: {table}")

    rows = connection.execute("SELECT id, ver, models FROM col").fetchall()
    if len(rows) != 1 or rows[0][:2] != (1, 11) or not isinstance(rows[0][2], str):
        raise ValueError("Expected one schema-11 collection row")
    models = json.loads(rows[0][2], object_pairs_hook=_unique_object)
    if not isinstance(models, dict) or models.keys() != {str(_MODEL_ID)}:
        raise ValueError(f"Expected exactly the {_MODEL_NAME} note type")
    model = models[str(_MODEL_ID)]
    if (
        not isinstance(model, dict)
        or type(model.get("id")) is not int
        or model["id"] != _MODEL_ID
        or model.get("name") != _MODEL_NAME
        or type(model.get("type")) is not int
        or model["type"] != 0
    ):
        raise ValueError(f"Expected the {_MODEL_NAME} note type")

    for key, names in (("flds", _FIELDS), ("tmpls", ("Standard",))):
        items = model.get(key)
        if not isinstance(items, list) or len(items) != len(names) or any(
            not isinstance(item, dict)
            or item.get("name") != name
            or type(item.get("ord")) is not int
            or item["ord"] != ordinal
            for ordinal, (item, name) in enumerate(zip(items, names))
        ):
            raise ValueError(f"Unexpected {_MODEL_NAME} {key} schema")
    sort_field = model.get("sortf")
    if type(sort_field) is not int or not 0 <= sort_field < len(_FIELDS):
        raise ValueError("Invalid model sort field")
    return sort_field


def _note_rows(connection: sqlite3.Connection) -> Iterator[tuple[int, list[str], str | int | float, int]]:
    previous_id = 0
    guids = set()
    for note_id, guid, mid, raw, sfld, csum in connection.execute(
        "SELECT id, guid, mid, flds, sfld, csum FROM notes ORDER BY id"
    ):
        if (
            type(note_id) is not int or note_id <= previous_id
            or not isinstance(guid, str) or not guid or "\x00" in guid or guid in guids
            or type(mid) is not int or mid != _MODEL_ID
            or not isinstance(raw, str) or "\x00" in raw
            or not isinstance(sfld, (str, int, float))
            or type(csum) is not int or not 0 <= csum <= 0xFFFFFFFF
        ):
            raise ValueError(f"Invalid or mixed-model note row: {note_id!r}")
        fields = raw.split(_SEP)
        if len(fields) != len(_FIELDS):
            raise ValueError(f"Unexpected field count in note {note_id}")
        previous_id = note_id
        guids.add(guid)
        yield note_id, fields, sfld, csum


def _same_source(stream: BinaryIO, package: Package) -> None:
    if (
        _signature(os.fstat(stream.fileno())) != package._signature
        or _signature(package._source.stat()) != package._signature
    ):
        raise ValueError("The source package changed; select it again before saving")


def load_package(path: Path) -> Package:
    """Read the notes without extracting on-disk media or changing the source."""
    source = path.resolve(strict=True)
    with source.open("rb") as stream, zipfile.ZipFile(stream) as archive, TemporaryDirectory() as work:
        signature = _signature(os.fstat(stream.fileno()))
        _manifest(archive)
        database = Path(work) / _DB
        _copy_database(archive, database)
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro&immutable=1", uri=True)) as connection:
            _schema(connection)
            notes = [
                CardNote(note_id, fields[_SENTENCE], fields[_TARGET], fields[_WORD_AUDIO], fields[_SENTENCE_AUDIO])
                for note_id, fields, _, _ in _note_rows(connection)
            ]
        package = Package(notes, source, signature)
        _same_source(stream, package)
    return package


class _AudioFiles:
    def __init__(self, source: zipfile.ZipFile, manifest: dict[str, str]) -> None:
        self.source = source
        self.manifest = manifest
        self.original = {_media_key(name): number for number, name in manifest.items()}
        self.pending: dict[str, bytes] = {}
        self.added: dict[str, str] = {}
        self.next_number = len(manifest)

    def sound_tag(self, audio: bytes) -> str:
        if not isinstance(audio, bytes) or not audio:
            raise ValueError("Expected nonempty audio bytes")
        digest = hashlib.sha256(audio).hexdigest()
        if digest in self.added:
            return f"[sound:{self.added[digest]}]"

        extension = "ogg" if audio.startswith(b"OggS") else "mp3"
        name = f"jidoujisho-{digest}.{extension}"
        suffix = 0
        while (number := self.original.get(_media_key(name))) is not None:
            if name == self.manifest[number] and self._matches(number, audio):
                break
            suffix += 1
            name = f"jidoujisho-{digest}-{suffix}.{extension}"
        else:
            while str(self.next_number) in self.manifest:
                self.next_number += 1
            number = str(self.next_number)
            self.manifest[number] = name
            self.pending[number] = audio
            self.next_number += 1
        self.added[digest] = name
        return f"[sound:{name}]"

    def _matches(self, number: str, audio: bytes) -> bool:
        if self.source.getinfo(number).file_size != len(audio):
            return False
        view = memoryview(audio)
        with self.source.open(number) as member:
            return all(
                member.read(_CHUNK) == view[offset : offset + _CHUNK]
                for offset in range(0, len(audio), _CHUNK)
            )


def _apply_updates(
    connection: sqlite3.Connection, updates: dict[int, Enrichment], audio: _AudioFiles
) -> None:
    from anki.utils import field_checksum, strip_html_media

    sort_field = _schema(connection)
    remaining = set(updates)
    # Collect only changes, then update after the scan so the cursor never
    # iterates over the table it is modifying.
    changes = []
    for note_id, fields, sfld, csum in _note_rows(connection):
        if note_id not in remaining:
            continue
        remaining.remove(note_id)
        update = updates[note_id]
        previous_sort = fields[sort_field]
        changed = False
        for index, field in ((_TARGET, update.target), (_SENTENCE, update.sentence)):
            if field is not None and field != fields[index]:
                if not isinstance(field, str) or _SEP in field or "\x00" in field:
                    raise ValueError(f"Invalid enriched field in note {note_id}")
                fields[index] = field
                changed = True
                if index == _SENTENCE:
                    csum = field_checksum(field)
        for index, recording in ((_WORD_AUDIO, update.word_audio), (_SENTENCE_AUDIO, update.sentence_audio)):
            if recording is not None and not fields[index].strip():
                fields[index] = audio.sound_tag(recording)
                changed = True
        if changed:
            if fields[sort_field] != previous_sort:
                sfld = strip_html_media(fields[sort_field])
            changes.append((_SEP.join(fields), sfld, csum, note_id))
    if remaining:
        raise ValueError(f"Updates refer to unknown notes: {sorted(remaining)}")
    with connection:
        connection.executemany("UPDATE notes SET flds=?, sfld=?, csum=? WHERE id=?", changes)


def _protect_source(destination: Path, package: Package) -> None:
    try:
        existing = destination.stat()
    except FileNotFoundError:
        return
    if (existing.st_dev, existing.st_ino) == package._signature[:2]:
        raise ValueError("The destination must not be the source package")


def write_package(package: Package, destination: Path, updates: dict[int, Enrichment]) -> None:
    """Write an atomically replaced enriched copy for Anki's normal importer."""
    destination = destination.absolute()
    _protect_source(destination, package)
    with (
        package._source.open("rb") as stream,
        zipfile.ZipFile(stream) as source,
        TemporaryDirectory(dir=destination.parent) as work,
    ):
        _same_source(stream, package)
        media = _manifest(source)
        audio = _AudioFiles(source, media)
        database = Path(work) / _DB
        _copy_database(source, database)
        with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True)) as connection:
            _apply_updates(connection, updates, audio)

        staged = Path(work) / "enriched.apkg"
        with zipfile.ZipFile(staged, "w", compression=zipfile.ZIP_DEFLATED) as output:
            output.write(database, _DB)
            for number in media:
                if number in audio.pending:
                    output.writestr(number, audio.pending[number], compress_type=zipfile.ZIP_STORED)
                else:
                    original = source.getinfo(number)
                    member = zipfile.ZipInfo(number)
                    member.file_size = original.file_size
                    member.compress_type = original.compress_type
                    with output.open(member, "w") as writer:
                        _copy_member(source, number, writer)
            output.writestr(_MEDIA, json.dumps(media, ensure_ascii=False, separators=(",", ":")))
        _same_source(stream, package)
        _protect_source(destination, package)
        os.replace(staged, destination)
