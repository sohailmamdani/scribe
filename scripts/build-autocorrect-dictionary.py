#!/usr/bin/env python3
"""Reproduce Scribe's English corpus from pinned, MIT-licensed SymSpell data."""
import argparse
import hashlib
from pathlib import Path
import urllib.request

REVISION = '91fe939e9c1259813ee817e95239629c5badf8ec'
SOURCES = {
    'frequency_dictionary_en_82_765.txt': 'c604e1121e398ae7c7fbf777f11e0a0f2fa66eda932cb9fba1321466cf3acd7b',
    'frequency_bigramdictionary_en_243_342.txt': 'fd892a160184101dd7ae807ac5a302d01fcea1c47304181a8ed7ed9c94545bcd',
}


def build(source_dir=None):
    data = []
    for name, checksum in SOURCES.items():
        if source_dir:
            raw = (source_dir / name).read_bytes()
        else:
            url = f'https://raw.githubusercontent.com/wolfgarbe/SymSpell/{REVISION}/SymSpell/{name}'
            with urllib.request.urlopen(url, timeout=30) as response:
                raw = response.read()
        if hashlib.sha256(raw).hexdigest() != checksum:
            raise SystemExit(f'Unexpected source checksum: {name}')
        data.append(raw.decode('utf-8-sig').splitlines())

    # 50k covers ordinary inflections missing from the old 20k cutoff while
    # bounding the keyboard's resident word indexes. Retain the upstream
    # contraction supplement, including the manually appended covid/hi entries.
    entries = [(word, int(frequency)) for word, frequency in map(str.split, data[0])]
    words = dict(entries[:50_000])
    words.update((word, frequency) for word, frequency in entries
                 if "'" in word or word in {'covid', 'hi'})
    # Upstream's supplement has this misspelling; never suggest it to users.
    words["you've"] = words.pop("you'v")
    ordered = sorted(words.items(), key=lambda item: (-item[1], item[0]))
    pairs = []
    for line in data[1]:
        first, second, frequency = line.split()
        if first in words and second in words:
            pairs.append((first, second, int(frequency)))
    pairs.sort()
    return {
        'AutocorrectWords.txt': ''.join(f'{word} {frequency}\n' for word, frequency in ordered),
        'AutocorrectBigrams.txt': ''.join(f'{a} {b} {frequency}\n' for a, b, frequency in pairs),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-dir', type=Path, help='Use downloaded, checksum-verified upstream files')
    parser.add_argument('--check', action='store_true', help='Verify checked-in files without changing them')
    args = parser.parse_args()
    target = Path(__file__).resolve().parents[1] / 'ScribeKeyboard'
    for name, contents in build(args.source_dir).items():
        path = target / name
        if args.check:
            if path.read_text() != contents:
                raise SystemExit(f'Out-of-date generated dictionary: {name}')
        else:
            path.write_text(contents)
        print(f'{name}: {len(contents.splitlines()):,} entries')


if __name__ == '__main__':
    main()
