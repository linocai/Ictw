#!/bin/zsh
set -euo pipefail

source_dir=${0:A:h}
validation_root=${ICTW_MAC_EDIT_TEST_ROOT:-${TMPDIR:-/tmp}}
mkdir -p "$validation_root"
validation_run=$(mktemp -d "$validation_root/ictw-mac-edit.XXXXXX")
source_file="$validation_run/mac-edit.swift"
executable="$validation_run/mac-edit"

cleanup() {
  python3 - "$validation_run" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
for filename in ("mac-edit.swift", "mac-edit"):
    (root / filename).unlink(missing_ok=True)
root.rmdir()
PY
}
trap cleanup EXIT

python3 - "$source_dir" "$source_file" <<'PY'
from pathlib import Path
import sys

tests, output = map(Path, sys.argv[1:])
app = tests.parent
models = (app / "LinoI/Models/ChapterModels.swift").read_text()
mac = (app / "LinoIMac/V2/V2MacDeskEditor.swift").read_text()

def declaration(source, marker):
    start = source.index(marker)
    end = source.index("\n}", start) + 2
    return source[start:end]

# Compile the production submit handler and shared paragraph implementation
# verbatim alongside the tests. No SwiftUI presentation or backend is needed.
output.write_text("\n\n".join([
    declaration(models, "struct V31DraftParagraph:"),
    declaration(models, "struct V31DraftEdit:"),
    declaration(mac, "private struct V2MacDraftDeletion"),
    (tests / "Build82MacEditTests.swift").read_text(),
]))
PY

xcrun swiftc -parse-as-library -swift-version 6 "$source_file" -o "$executable"
"$executable"
