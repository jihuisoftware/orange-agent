#!/usr/bin/env python3
"""Check the monorepo SDK, personal enrollment contract and optional Git provenance."""
import argparse
from pathlib import Path
from shared_inputs import verify_network

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", type=Path)
    print("PASS shared network SDK", verify_network(parser.parse_args().server))
