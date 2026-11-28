#!/usr/bin/env python3
"""Build the standalone Anki add-on from the repo, including offline pitch data."""

import argparse
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path, help='destination .ankiaddon file')
    options = parser.parse_args()
    if options.output.suffix.lower() != '.ankiaddon':
        parser.error('output must end in .ankiaddon')

    desktop = Path(__file__).resolve().parent
    source = desktop / 'jidoujisho_importer'
    files = sorted(source.glob('*.py')) + [source / 'manifest.json', source / 'Kanjium-NOTICE.txt']
    dictionary = desktop.parent / 'chisa' / 'assets' / 'kanjium' / 'accents.txt'
    with ZipFile(options.output, 'w', compression=ZIP_DEFLATED) as output:
        for file in files:
            output.write(file, arcname=file.name)
        output.write(dictionary, arcname='kanjium-accents.txt')


if __name__ == '__main__':
    main()
