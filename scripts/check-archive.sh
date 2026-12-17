#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

required=(
    INKCRE_FILES_TEST_DATABASE
    INKCRE_FILES_TEST_PASSWORD
    INKCRE_FILES_TEST_WEBDAV_ENDPOINT
    INKCRE_FILES_TEST_WEBDAV_USERNAME
    INKCRE_FILES_TEST_WEBDAV_PASSWORD
)
missing=()
for name in "${required[@]}"; do
    [[ -n "${!name:-}" ]] || missing+=("$name")
done
if (( ${#missing[@]} > 0 )); then
    printf 'Archive acceptance requires isolated PostgreSQL and WebDAV. Missing: %s\n' "${missing[*]}" >&2
    exit 2
fi

results="$(mktemp -d)"
trap 'rm -rf "$results"' EXIT
test_name=readsExplicitArchiveVersionsAfterTheOriginalIsRemoved
INKCRE_ARCHIVE_ACCEPTANCE=1 swift test --disable-automatic-resolution --disable-xctest \
    --filter "$test_name" --xunit-output "$results/archive.xml" --jobs "${SWIFT_JOBS:-2}"
python3 - "$results/archive.xml" "$test_name" <<'PY'
import sys
from xml.etree import ElementTree

try:
    cases = ElementTree.parse(sys.argv[1]).findall(".//testcase")
except (OSError, ElementTree.ParseError) as error:
    sys.exit(f"Archive acceptance could not read the test result: {error}")
if (
    len(cases) != 1
    or cases[0].get("name", "").removesuffix("()") != sys.argv[2]
    or any(cases[0].find(tag) is not None for tag in ("skipped", "failure", "error"))
):
    sys.exit("Archive acceptance expected one completed, passing recovery test.")
print("Archive acceptance passed (1 test): recovered both versions after removing the original.")
PY
