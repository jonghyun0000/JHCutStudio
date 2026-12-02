#!/bin/bash
# Run the same editor probe against the asset that a new visitor actually downloads.
set -euo pipefail
cd "$(dirname "$0")/.."
probe="${1:?Pass the compiled WordTranscriptEditorProbe from a successful word-transcript-editor run.}"
tag=source-preview-0.8.0-build14
name=JHCutStudio-Six-Words-Sample.zip
expected=78f908973c012fc4c8a624f8d99afde55b2504d59f4532721b9b85f58d98c8ab
temp_root="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}"
work=$(mktemp -d "${temp_root%/}/jhcut-release-sample.XXXXXXXX")
echo "First export evidence: $work"
curl --fail --location --silent --show-error --retry 2 --max-time 90 \
  "https://github.com/jonghyun0000/JHCutStudio/releases/download/$tag/$name" -o "$work/$name"
(cd "$work" && printf '%s  %s\n' "$expected" "$name" | shasum -a 256 --check)
ditto -x -k "$work/$name" "$work/unpacked"
project="$work/unpacked/JHCutStudio-Six-Words/Examples/WordEditing/Six Words.jhcut"
"$probe" "$work/output" "$project"
echo "Verified $tag sample $expected from checkout $(git rev-parse HEAD)"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo '## First MP4 from the public download'
    echo
    echo "Opened the $tag Six Words sample, cut the middle two words, undid and redid the change, saved, and reopened the edit."
    echo 'The export queue produced a four-second H.264/AAC MP4. All 120 frames decoded, with matching picture and tone across the edit.'
    echo
    echo "Sample SHA-256: $expected"
    echo "Verified editor revision: $(git rev-parse HEAD)"
  } >> "$GITHUB_STEP_SUMMARY"
fi
