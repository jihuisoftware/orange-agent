#!/usr/bin/env python3
"""The Runtime is part of this checkout. Verify it before native compilation."""
import sys
from shared_inputs import verify

if __name__ == "__main__":
    if sys.argv[1:] != ["--verify"]:
        raise SystemExit("Use --verify. Runtime archive imports are retired.")
    print("PASS shared workspace Runtime", verify()["origin_commit"])
