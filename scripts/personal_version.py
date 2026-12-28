"""Read the personal desktop version from the same manifest as Flutter."""
from pathlib import Path
import re


def desktop_version():
    manifest = Path(__file__).resolve().parents[1] / 'apps/desktop/apps/desktop/pubspec.yaml'
    fields = re.findall(r'^version:([^\n]*)$', manifest.read_text(), re.M)
    if len(fields) != 1 or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+\+[1-9][0-9]*', fields[0].strip()):
        raise ValueError('Expected one desktop version in major.minor.patch+build format')
    return fields[0].strip()
