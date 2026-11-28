from __future__ import annotations

from collections import deque
from concurrent.futures import Future
from dataclasses import dataclass
from pathlib import Path
from tempfile import TemporaryDirectory

from anki.collection import Collection
from anki.import_export_pb2 import (
    IMPORT_ANKI_PACKAGE_UPDATE_CONDITION_NEVER,
    ImportAnkiPackageOptions,
    ImportAnkiPackageRequest,
    ImportResponse,
)
from aqt import gui_hooks, mw
from aqt.main import AnkiQt
from aqt.operations import CollectionOp
from aqt.qt import (
    QAbstractItemView,
    QAction,
    QComboBox,
    QDialog,
    QFileDialog,
    QFormLayout,
    QHBoxLayout,
    QLabel,
    QCheckBox,
    QMessageBox,
    QPushButton,
    QTableWidget,
    QTableWidgetItem,
    Qt,
    QTimer,
    QVBoxLayout,
)

from .awesome import synthesize, voices
from .forvo import ADDON_NAME, Downloader, available as forvo_available
from .japanese import Target, annotate_sentence, lookup_target, speech_text
from .package import CardNote, Enrichment, Package, load_package, write_package


_TITLE = "Import jidoujisho package"
_PACKAGE_FILTER = "Anki packages (*.apkg)"
_NO_FORVO = f"Missing — install or enable {ADDON_NAME}"
_NO_VOICE = "Missing — no AwesomeTTS voice selected"
_NO_AWESOME = "Missing — install or configure AwesomeTTS, then reopen this dialog"


@dataclass(frozen=True)
class _Audio:
    status: str
    data: bytes | None = None


@dataclass(frozen=True)
class _NotePreview:
    note: CardNote
    target: Target
    sentence: str
    pitched_sentence: str


@dataclass(frozen=True)
class _Preview:
    package: Package
    notes: list[_NotePreview]


def _inspect(path: Path) -> _Preview:
    package = load_package(path)
    targets: dict[tuple[str, str], Target] = {}
    sentences: dict[str, tuple[str, str]] = {}
    notes = []
    for note in package.notes:
        # An identical spelling can have a different reading in context.
        lookup = (note.target, note.sentence)
        if lookup not in targets:
            targets[lookup] = lookup_target(*lookup)
        target = targets[lookup]
        if note.sentence not in sentences:
            sentences[note.sentence] = (speech_text(note.sentence), annotate_sentence(note.sentence))
        notes.append(_NotePreview(note, target, *sentences[note.sentence]))
    return _Preview(package, notes)


def _label(text: str = "") -> QLabel:
    label = QLabel(text)
    label.setTextFormat(Qt.TextFormat.PlainText)
    label.setWordWrap(True)
    label.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
    return label


class ImportDialog(QDialog):
    def __init__(self, mw: AnkiQt) -> None:
        super().__init__(mw)
        self.mw = mw
        self.path: Path | None = None
        self._preview: _Preview | None = None
        self._updates: dict[int, Enrichment] = {}
        self._busy = False
        self._writing = False
        self._closed = False
        self._pending: deque[str] = deque()
        self._forvo_queue: deque[str] = deque()
        self._forvo_audio: dict[str, _Audio] = {}
        self._forvo_total = 0
        self._downloader: Downloader | None = None
        self._has_forvo = forvo_available()
        self._sentences: dict[str, _Audio] = {}
        self._sentence_total = 0
        self._voice: dict | None = None
        self._voices: dict[str, dict] = {}
        voice_help = "Choose a Japanese voice for missing sentence audio."
        try:
            self._voices = voices()
        except Exception:
            voice_help = "AwesomeTTS voices could not be loaded. Check its setup and reopen this dialog."
        else:
            if not self._voices:
                voice_help = "For sentence audio, install or configure AwesomeTTS and reopen this dialog. Other enrichment is available now."

        self.setWindowTitle(_TITLE)
        self.resize(1080, 620)
        self.setAttribute(Qt.WidgetAttribute.WA_DeleteOnClose)
        form = QFormLayout()
        form.setFieldGrowthPolicy(QFormLayout.FieldGrowthPolicy.AllNonFixedFieldsGrow)
        self.source_label = _label("No package selected")
        self.choose_button = QPushButton("Choose .apkg…")
        self.choose_button.clicked.connect(self.choose_package)
        source_row = QHBoxLayout()
        source_row.addWidget(self.source_label, 1)
        source_row.addWidget(self.choose_button)
        form.addRow("Original package:", source_row)

        self.forvo_option = QCheckBox(f"Use {ADDON_NAME}")
        self.forvo_option.setChecked(self._has_forvo)
        self.forvo_option.toggled.connect(self._inputs_changed)
        form.addRow("Word audio:", self.forvo_option)
        if not self._has_forvo:
            form.addRow(_label("Enable the Forvo downloader add-on and restart Anki to look up word audio."))

        self.voice_combo = QComboBox()
        self.voice_combo.addItem("Do not generate sentence audio")
        self.voice_combo.addItems(list(self._voices))
        if self._voices:
            self.voice_combo.setCurrentIndex(1)
        self.voice_combo.currentIndexChanged.connect(self._inputs_changed)
        form.addRow("AwesomeTTS voice:", self.voice_combo)
        form.addRow(_label(voice_help))

        self.status = _label("Choose a Yuuna/jidoujisho Migaku .apkg to begin.")
        self.summary = _label()
        self.import_log = _label()
        self.table = QTableWidget(0, 7)
        self.table.setHorizontalHeaderLabels(
            ["Word", "Reading", "Pitch / review", "Target field", "Word audio", "Sentence audio", "Sentence (Migaku syntax)"]
        )
        self.table.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        self.table.horizontalHeader().setStretchLastSection(True)
        self.table.verticalHeader().setVisible(False)

        self.inspect_button = QPushButton("Inspect and Enrich")
        self.inspect_button.clicked.connect(self.inspect_package)
        self.save_button = QPushButton("Save Enriched Package…")
        self.save_button.clicked.connect(lambda: self.save_package())
        self.import_button = QPushButton("Import into this Profile")
        self.import_button.clicked.connect(self.import_package)
        self.close_button = QPushButton("Close")
        self.close_button.clicked.connect(self.reject)
        actions = QHBoxLayout()
        actions.addWidget(self.inspect_button)
        actions.addStretch()
        actions.addWidget(self.save_button)
        actions.addWidget(self.import_button)
        actions.addWidget(self.close_button)
        for button in (self.choose_button, self.inspect_button, self.save_button, self.import_button, self.close_button):
            button.setAutoDefault(False)

        layout = QVBoxLayout(self)
        layout.addLayout(form)
        layout.addWidget(_label("The original is never changed. Direct import does not overwrite existing notes or note types."))
        layout.addWidget(self.status)
        layout.addWidget(self.table, 1)
        layout.addWidget(self.summary)
        layout.addWidget(self.import_log)
        layout.addLayout(actions)
        self._update_controls()
        gui_hooks.profile_will_close.append(self.reject)
        self.finished.connect(self._finish)

    def reject(self) -> None:
        if not self._writing:
            super().reject()

    def _finish(self) -> None:
        self._closed = True
        gui_hooks.profile_will_close.remove(self.reject)
        self._close_downloader()
        self._pending.clear()

    def _update_controls(self) -> None:
        ready = self._preview is not None and not self._busy
        self.choose_button.setEnabled(not self._busy)
        self.forvo_option.setEnabled(not self._busy and self._has_forvo)
        self.voice_combo.setEnabled(not self._busy and bool(self._voices))
        self.inspect_button.setEnabled(not self._busy and self.path is not None)
        self.save_button.setEnabled(ready)
        self.import_button.setEnabled(ready and self.mw.col is not None)
        self.close_button.setEnabled(not self._writing)

    def _inputs_changed(self) -> None:
        if self._closed or self._busy:
            return
        self._preview = None
        self._updates.clear()
        self._sentences.clear()
        self._forvo_audio.clear()
        self.table.setRowCount(0)
        self.summary.clear()
        self.import_log.clear()
        if self.path is not None:
            self.status.setText("Inspect and enrich this package to review the proposed changes.")
        self._update_controls()

    def choose_package(self) -> None:
        filename, _ = QFileDialog.getOpenFileName(
            self, "Choose original jidoujisho package", str(self.path or Path.home()), _PACKAGE_FILTER
        )
        if filename:
            self.set_source(Path(filename))

    def set_source(self, path: Path) -> None:
        if self._busy or self._closed:
            return
        self.path = path.absolute()
        self.source_label.setText(str(self.path))
        self._inputs_changed()

    def inspect_package(self) -> None:
        if self.path is None or self._busy or self._closed:
            return
        self._inputs_changed()
        path = self.path
        self._voice = self._voices.get(self.voice_combo.currentText()) if self.voice_combo.currentIndex() else None
        self._busy = True
        self.status.setText("Inspecting package and checking Kanjium pitch…")
        self._update_controls()
        self.mw.taskman.run_in_background(lambda: _inspect(path), self._inspected, uses_collection=False)

    def _inspected(self, future: Future[_Preview]) -> None:
        if self._closed:
            return
        try:
            self._preview = future.result()
        except Exception as exc:
            self._busy = False
            self.status.setText(f"Could not inspect package: {exc}")
            self._update_controls()
            return
        if self.forvo_option.isChecked():
            self._forvo_queue.extend(dict.fromkeys(
                row.target.forvo_query for row in self._preview.notes
                if row.target.forvo_query and not row.note.word_audio.strip()
            ))
        self._forvo_total = len(self._forvo_queue)
        if self._forvo_queue:
            self._downloader = Downloader(self)
        self._lookup_next_word()

    def _close_downloader(self) -> None:
        if self._downloader is not None:
            self._downloader.close()
            self._downloader = None
        self._forvo_queue.clear()

    def _lookup_next_word(self) -> None:
        if self._closed:
            return
        if not self._forvo_queue:
            self._close_downloader()
            self._start_sentence_audio()
            return
        assert self._downloader is not None
        index = self._forvo_total - len(self._forvo_queue) + 1
        query = self._forvo_queue.popleft()
        self.status.setText(f"Looking up Forvo word {index} of {self._forvo_total}: {query}")

        def complete(data: bytes | None, error: str | None) -> None:
            if self._closed:
                return
            if error:
                result = _Audio(f"Failed — {error}")
            elif data:
                result = _Audio("Added — Forvo recording", data)
            else:
                result = _Audio("Missing — no matching Forvo recording")
            self._forvo_audio[query] = result
            QTimer.singleShot(0, self._lookup_next_word)

        self._downloader.lookup(query, complete)

    def _start_sentence_audio(self) -> None:
        assert self._preview is not None

        if self._voice is not None:
            self._pending.extend(dict.fromkeys(
                row.sentence for row in self._preview.notes
                if row.sentence and not row.note.sentence_audio.strip()
            ))
        self._sentence_total = len(self._pending)
        self._synthesize_next()

    def _synthesize_next(self) -> None:
        if self._closed:
            return
        if not self._pending:
            self._show_preview()
            return
        voice = self._voice
        assert voice is not None
        index = self._sentence_total - len(self._pending) + 1
        self.status.setText(f"Generating unique sentence audio {index} of {self._sentence_total} with AwesomeTTS…")
        sentence = self._pending.popleft()

        def complete(data: bytes | None, error: str | None) -> None:
            if self._closed:
                return
            self._sentences[sentence] = (
                _Audio("Added — AwesomeTTS", data) if data
                else _Audio(f"Failed — {error or 'AwesomeTTS returned no audio'}")
            )
            # Yield to Qt even when a provider resolves synchronously.
            QTimer.singleShot(0, self._synthesize_next)

        try:
            synthesize(sentence, voice, complete)
        except Exception:
            complete(None, "Could not start AwesomeTTS synthesis")

    def _show_preview(self) -> None:
        assert self._preview is not None
        rows = self._preview.notes
        self.table.setRowCount(len(rows))
        pitch_added = word_added = sentence_added = word_missing = sentence_missing = 0
        pitched_sentences = 0
        for index, row in enumerate(rows):
            note, target = row.note, row.target
            query = target.forvo_query
            if note.word_audio.strip():
                word_audio = _Audio("Kept existing audio")
            elif query is None:
                word_audio = _Audio("Missing — no unambiguous Forvo query")
            elif not self._has_forvo:
                word_audio = _Audio(_NO_FORVO)
            elif not self.forvo_option.isChecked():
                word_audio = _Audio("Missing — word lookup turned off")
            else:
                word_audio = self._forvo_audio[query]
            if note.sentence_audio.strip():
                sentence_audio = _Audio("Kept existing audio")
            elif not row.sentence:
                sentence_audio = _Audio("Missing — no speakable sentence")
            elif self._voice is None:
                sentence_audio = _Audio(_NO_VOICE if self._voices else _NO_AWESOME)
            else:
                sentence_audio = self._sentences[row.sentence]
            annotation = target.annotated if target.annotated and target.annotated != note.target else None
            pitched = row.pitched_sentence if row.pitched_sentence != note.sentence else None
            if annotation or pitched or word_audio.data or sentence_audio.data:
                self._updates[note.id] = Enrichment(
                    target=annotation, word_audio=word_audio.data, sentence_audio=sentence_audio.data, sentence=pitched,
                )
            pitched_sentences += int(pitched is not None)
            pitch_added += int(annotation is not None)
            word_added += int(word_audio.data is not None)
            sentence_added += int(sentence_audio.data is not None)
            word_missing += int(not note.word_audio.strip() and not word_audio.data)
            sentence_missing += int(not note.sentence_audio.strip() and not sentence_audio.data)
            values = (
                target.word or note.target, target.reading or "—", target.status,
                annotation or "Unchanged", word_audio.status, sentence_audio.status,
                row.pitched_sentence or "—",
            )
            for column, value in enumerate(values):
                item = QTableWidgetItem(value)
                item.setToolTip(value.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))
                self.table.setItem(index, column, item)
        self.table.resizeColumnsToContents()
        for column in range(self.table.columnCount() - 1):
            self.table.setColumnWidth(column, min(260, self.table.columnWidth(column)))
        self.table.resizeRowsToContents()
        self.summary.setText(
            f"{len(rows)} notes; pitch updated in {pitch_added} target fields and {pitched_sentences} sentence fields. "
            f"Word audio: {word_added} added, {word_missing} still missing. "
            f"Sentence audio: {sentence_added} added, {sentence_missing} still missing."
        )
        self.status.setText("Review the results before saving or importing. Missing fields will stay missing.")
        self._busy = False
        self._update_controls()

    def _set_writing(self, writing: bool, status: str) -> None:
        self._writing = self._busy = writing
        self.status.setText(status)
        self._update_controls()

    def save_package(self, destination: Path | None = None) -> None:
        if self._preview is None or self.path is None or self._busy or self._closed:
            return
        if destination is None:
            default = self.path.with_name(f"{self.path.stem}-migaku.apkg")
            filename, _ = QFileDialog.getSaveFileName(
                self, "Save enriched package", str(default), _PACKAGE_FILTER,
                # macOS native dialogs ignore DontConfirmOverwrite.
                options=QFileDialog.Option.DontUseNativeDialog | QFileDialog.Option.DontConfirmOverwrite,
            )
            if not filename:
                return
            destination = Path(filename)
        if destination.suffix.lower() != ".apkg":
            destination = destination.with_name(f"{destination.name}.apkg")
        try:
            exists = destination.exists()
            same = destination.resolve() == self.path.resolve() or (exists and destination.samefile(self.path))
        except (OSError, RuntimeError) as exc:
            self.status.setText(f"Could not check the destination: {exc}")
            return
        if same:
            self.status.setText("Choose a different destination. The original package cannot be replaced.")
            return
        if exists and QMessageBox.question(
            self, "Replace enriched package?", f"Replace {destination}?",
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No, QMessageBox.StandardButton.No,
        ) != QMessageBox.StandardButton.Yes:
            return
        preview, updates = self._preview, self._updates
        self._set_writing(True, "Writing the enriched package…")

        def done(future: Future[None]) -> None:
            try:
                future.result()
            except Exception as exc:
                self._set_writing(False, f"Could not save package: {exc}")
            else:
                self._set_writing(False, f"Saved {destination}. See the review for any missing fields.")

        self.mw.taskman.run_in_background(lambda: write_package(preview.package, destination, updates), done, uses_collection=False)

    def import_package(self) -> None:
        collection = self.mw.col
        if collection is None or self._preview is None or self._busy or self._closed:
            return
        preview, updates = self._preview, self._updates
        self.import_log.clear()
        self._set_writing(True, "Preparing an enriched copy and importing it into this profile…")

        def run(col: Collection) -> ImportResponse:
            if col is not collection:
                raise RuntimeError("The active collection changed; nothing was imported.")
            with TemporaryDirectory(prefix="jidoujisho-import-") as directory:
                path = Path(directory) / "jidoujisho-migaku.apkg"
                write_package(preview.package, path, updates)
                request = ImportAnkiPackageRequest(
                    package_path=str(path),
                    options=ImportAnkiPackageOptions(
                        merge_notetypes=False,
                        update_notes=IMPORT_ANKI_PACKAGE_UPDATE_CONDITION_NEVER,
                        update_notetypes=IMPORT_ANKI_PACKAGE_UPDATE_CONDITION_NEVER,
                        with_scheduling=True,
                        with_deck_configs=True,
                    ),
                )
                return col.import_anki_package(request)

        def success(response: ImportResponse) -> None:
            log = response.log
            details = [f"{log.found_notes} found", f"{len(log.new)} new", f"{len(log.updated)} updated"]
            for label, notes in (
                ("duplicates", log.duplicate), ("conflicts", log.conflicting),
                ("first-field matches", log.first_field_match), ("missing note type", log.missing_notetype),
                ("missing deck", log.missing_deck), ("empty first field", log.empty_first_field),
            ):
                if notes:
                    details.append(f"{len(notes)} {label}")
            self.import_log.setText("Anki import log: " + "; ".join(details) + ".")
            self._set_writing(False, "Anki finished importing. Review its log and any missing enrichment above.")

        def failure(exc: Exception) -> None:
            self._set_writing(False, f"Could not import the package: {exc}")

        CollectionOp(parent=self, op=run).success(success).failure(failure).run_in_background()


_dialog: ImportDialog | None = None


def _open_dialog() -> None:
    global _dialog
    if mw is None:
        return
    if _dialog is None:
        _dialog = ImportDialog(mw)
        _dialog.finished.connect(_clear_dialog)
    _dialog.show()
    _dialog.raise_()
    _dialog.activateWindow()


def _clear_dialog() -> None:
    global _dialog
    _dialog = None


if mw is not None:
    _action = QAction(_TITLE, mw)
    _action.triggered.connect(_open_dialog)
    mw.form.menuTools.addAction(_action)
