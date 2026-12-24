#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

bash "$ROOT/tests/test_platform.sh"
bash "$ROOT/tests/test_install_sandbox.sh"
python3 -m unittest discover -s "$ROOT/tests" -p 'test_*.py' -v

echo "All tests passed."
