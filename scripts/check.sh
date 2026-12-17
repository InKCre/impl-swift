#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

for script in scripts/*.sh; do
    bash -n "$script"
done
python3 -B -m unittest discover -s scripts/tests
git ls-files --cached --others --exclude-standard -z -- \
    Package.swift 'Sources/**/*.swift' 'Tests/**/*.swift' \
    'Packages/**/*.swift' 'extensions/**/*.swift' \
    | xargs -0 swift format lint --strict
unset INKCRE_ARCHIVE_ACCEPTANCE INKCRE_FILES_TEST_DATABASE
swift test --disable-automatic-resolution "$@"
echo "Default SwiftPM tests passed. PostgreSQL and WebDAV acceptance were skipped."
echo "Run bash scripts/check-archive.sh with isolated services to verify original-file recovery."
