#!/bin/bash
set -euo pipefail
resources="$1"
catalogs="$(dirname "$0")/../Resources/Localization"
for language in ko en zh-Hans; do
  mkdir -p "$resources/$language.lproj"
  rsync -a --delete "$catalogs/$language.lproj/" "$resources/$language.lproj/"
done
# Both SwiftUI and explicit Bundle lookups read this table. PlistBuddy's Merge
# keeps existing Chinese entries and adds only missing English keys.
chinese="$(cd "$resources/zh-Hans.lproj" && pwd)/Localizable.strings"
/usr/bin/plutil -convert xml1 "$chinese"
(
  cd "$catalogs"
  /usr/libexec/PlistBuddy -c 'Merge en.lproj/Localizable.strings' "$chinese" > /dev/null
)
