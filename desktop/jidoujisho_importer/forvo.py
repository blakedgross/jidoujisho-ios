"""Reuse the installed Shige Forvo add-on's Japanese pronunciation parser."""

import sys
from importlib import import_module
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from urllib.parse import urlsplit

from aqt.qt import QObject, QTimer, QUrl
from PyQt6.QtWebEngineCore import QWebEngineDownloadRequest, QWebEnginePage, QWebEngineProfile

ADDON_ID = '1784714388'
ADDON_NAME = 'Forvo Pronunciation Downloader (Fixed by Shige)'
MAX_RECORDING = 8 * 1024 * 1024


def _plugin():
    plugin = sys.modules.get(ADDON_ID)
    if plugin and all(hasattr(plugin, name) for name in ('Forvo', 'BeautifulSoup', 'NoResultsException')):
        return plugin
    return None


def available():
    return _plugin() is not None


class Downloader(QObject):
    """Look up one word at a time without writing to the user's collection."""

    def __init__(self, parent):
        super().__init__(parent)
        self.plugin = _plugin()
        # The page must be destroyed before its off-the-record profile.
        self.profile = QWebEngineProfile()
        self.page = QWebEnginePage(self.profile)
        self.page.destroyed.connect(self.profile.deleteLater)
        # Reuse the installed add-on's blocker so unrelated ad requests don't stall a batch.
        try:
            blocker = import_module(f'{ADDON_ID}.shige_patch_v2.ad_blocker')
        except ImportError:
            pass
        else:
            blocker.set_ad_blocker(self.profile)
        self.page.loadFinished.connect(self._loaded)
        self.profile.downloadRequested.connect(self._download_requested)
        self.timer = QTimer(self)
        self.timer.setSingleShot(True)
        self.timer.timeout.connect(lambda: self._finish(None, 'Timed out contacting Forvo'))
        self.callback = None
        self.request = None
        self.directory = None
        self.query = ''
        self.audio_url = None
        self.sequence = 0

    def lookup(self, query, callback):
        assert self.callback is None
        self.query = query
        self.sequence += 1
        self.callback = callback
        url = QUrl('https://forvo.com')
        url.setPath(f'/word/{query}/')
        self.timer.start(30000)
        self.page.load(url)

    def _loaded(self, ok):
        if self.callback is None or self.audio_url is not None:
            return
        if not ok:
            self._finish(None, 'The keyless Forvo page did not load')
            return
        url = self.page.url()
        if url.host() not in ('forvo.com', 'www.forvo.com') or url.path().rstrip('/') != f'/word/{self.query}':
            self._finish(None, 'Forvo did not open the requested spelling')
            return
        sequence = self.sequence
        self.page.toHtml(lambda html: self._parse_page(sequence, html))

    def _parse_page(self, sequence, html):
        if self.callback is None or sequence != self.sequence:
            return
        try:
            soup = self.plugin.BeautifulSoup(html, 'html.parser')
            if not soup.select_one('[id^="language-container-"]') and not soup.select_one('link[rel="canonical"]'):
                self._finish(None, 'Forvo did not return a pronunciation page')
                return
            # The plugin's parser only needs these fields. Its regular constructor
            # installs a global urllib opener and its downloader writes into Anki media.
            search = SimpleNamespace(html=soup, language='ja', word=self.query, mw=None, pronunciations=[])
            pronunciations = self.plugin.Forvo.get_pronunciations(search).pronunciations
            recordings = [item for item in pronunciations if item.language == 'ja' and item.word == self.query]
            top = max(recordings, key=lambda item: (not item.is_ogg, item.votes), default=None)
            if top is None:
                self._finish(None, None)
                return
            url = urlsplit(top.download_url)
            if url.scheme != 'https' or not url.hostname or not url.hostname.endswith('.forvo.com'):
                self._finish(None, 'The Forvo add-on returned an unexpected audio URL')
                return
        except self.plugin.NoResultsException:
            self._finish(None, None)
            return
        except (AttributeError, IndexError, KeyError, TypeError, ValueError):
            self._finish(None, 'The Forvo add-on could not read this pronunciation page')
            return
        self.audio_url = QUrl(top.download_url)
        self.timer.start(20000)
        self.page.download(self.audio_url)

    def _download_requested(self, request):
        if self.callback is None or self.audio_url is None or request.url() != self.audio_url:
            return
        self.request = request
        self.directory = TemporaryDirectory(prefix='jidoujisho-forvo-')
        request.setDownloadDirectory(self.directory.name)
        request.setDownloadFileName('pronunciation')
        request.receivedBytesChanged.connect(self._check_size)
        request.isFinishedChanged.connect(self._downloaded)
        request.accept()

    def _check_size(self):
        if self.request is not None and self.request.receivedBytes() > MAX_RECORDING:
            self._finish(None, 'Forvo recording exceeded the download limit')

    def _downloaded(self):
        if self.request is None or not self.request.isFinished():
            return
        if self.request.state() != QWebEngineDownloadRequest.DownloadState.DownloadCompleted:
            self._finish(None, 'The Forvo recording could not be downloaded')
            return
        try:
            with (Path(self.directory.name) / 'pronunciation').open('rb') as file:
                raw = file.read(MAX_RECORDING + 1)
            if not 128 < len(raw) <= MAX_RECORDING:
                raise ValueError()
            if not (raw.startswith((b'ID3', b'OggS')) or (raw[0] == 0xff and raw[1] & 0xe0 == 0xe0)):
                raise ValueError()
        except (OSError, ValueError):
            self._finish(None, 'Forvo did not return playable audio')
            return
        self._finish(raw, None)

    def _finish(self, audio, error):
        callback, self.callback = self.callback, None
        self.timer.stop()
        request, self.request = self.request, None
        if request is not None and not request.isFinished():
            request.cancel()
        if self.directory:
            self.directory.cleanup()
            self.directory = None
        self.audio_url = None
        self.page.triggerAction(QWebEnginePage.WebAction.Stop)
        if callback:
            callback(audio, error)

    def close(self):
        self.callback = None
        self._finish(None, None)
        self.page.deleteLater()
        self.deleteLater()
