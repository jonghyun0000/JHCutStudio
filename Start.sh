#!/bin/bash
# Run with bash from any working directory after extracting the Mac Starter ZIP.
set -euo pipefail
cd "$(dirname "$0")"
root="$(pwd -P)"

if [[ "$(uname -s)" != Darwin ]]; then
  echo 'JH CUT Studio requires a Mac. / Mac에서 실행하세요.' >&2
  exit 1
fi
if [[ -n "${JHCUT_DEVELOPER_DIR:-}" ]]; then export DEVELOPER_DIR="$JHCUT_DEVELOPER_DIR"; fi
sdk_version="$(/usr/bin/xcrun --sdk "${JHCUT_SDK:-macosx}" --show-sdk-version 2>/dev/null || true)"
if ! [[ "$sdk_version" =~ ^([0-9]+)\. ]] || (( BASH_REMATCH[1] < 26 )); then
  cat >&2 <<'HELP'
Apple developer tools with macOS SDK 26 or later are required.
개발 도구가 없다면 터미널에 xcode-select --install 을 입력해 설치하세요.
If tools are missing, run: xcode-select --install
If already installed, update Command Line Tools or Xcode. Then run Start.sh again.
HELP
  exit 1
fi

echo 'Building JH CUT Studio. The first build may take several minutes. / 첫 빌드에는 몇 분 걸릴 수 있습니다.'
bash Scripts/build.sh
bundle="${JHCUT_BUILD_DIR:-Build}/JH CUT Studio.app"
sample_parent="$root/My Projects"
mkdir -p "$sample_parent"
sample="$(mktemp -d "$sample_parent/Six Words.XXXXXXXX")"
cp 'Examples/WordEditing/Six Words.jhcut' 'Examples/WordEditing/coded-source.mov' "$sample/"
echo "Opening your editable sample / 예제 열기: $sample/Six Words.jhcut"
/usr/bin/open -n "$bundle" --args --project "$sample/Six Words.jhcut"
