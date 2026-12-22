"""Run a verified platform distribution with the locked local CPU model and private versioned storage."""
import argparse
from contextlib import contextmanager
from pathlib import Path
import re
import subprocess
import sys

from verified_platform_archive import binaries, unpack_archive

ROOT = Path(__file__).resolve().parents[1]


@contextmanager
def installed(archive, digest):
    if archive is None:
        with binaries(None) as directory:
            yield directory
    else:
        with unpack_archive(archive.resolve(strict=True), digest) as release:
            yield release / "bin"


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--archive", type=Path)
    cli.add_argument("--sha256", help="Expected digest of the supplied archive")
    cli.add_argument("--fixtures", type=Path, default=ROOT / ".local", help="Private local development fixtures")
    args = cli.parse_args()
    if bool(args.archive) != bool(args.sha256) or (args.sha256 and not re.fullmatch("[0-9a-f]{64}", args.sha256)):
        cli.error("Provide the archive and its full SHA-256 together")
    fixtures = args.fixtures.resolve(strict=True)
    with installed(args.archive, args.sha256) as directory:
        subprocess.run([
            sys.executable, ROOT / "scripts/check-s3-source.py", "--artifact-versions", "--worker-input",
            "--worker-cpu-package", directory, "--model-runtime-root", fixtures / "model-runtime",
            "--weed-binary", fixtures / "seaweedfs/weed", "--database-url-file", fixtures / "database-url",
            "--identity-config", fixtures / "identity/user-config.json",
        ], cwd=ROOT, check=True, timeout=1200)


if __name__ == "__main__":
    main()
