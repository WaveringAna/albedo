#!/usr/bin/env bash
# Check, test, or re-lock every workspace package: each directory under
# packages/ or extensions/ with a gleam.toml (robot-docs/workspace-packages.md#checks).
#   check  static checks, a format check, and builds that fail on any warning
#   test   the tests of each package that has a test/ directory
#   sync   re-lock refused manifests from the root manifest
# Name packages after the mode to run only those. test/packages.py has the rest.
set -euo pipefail
"$(dirname "$0")/../scripts/codegen.sh" --gleam
exec python3 "$(dirname "$0")/packages.py" "$@"
