#!/usr/bin/env bash
# Release packaging only. No Android code is executed on iOS or by this script.
set -euo pipefail
app="$1"
test -f "$app/Info.plist"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fetch() {
    local name="$1" size="$2" digest="$3" file="$tmp/$1.apk"
    curl --proto '=https' --proto-redir '=https' -fLsS --max-time 90 --retry 2 \
        -o "$file" "https://github.com/pengchujin/aerial-tv/releases/download/v2.33/$name.apk"
    test "$(wc -c < "$file" | tr -d ' ')" = "$size"
    echo "$digest  $file" | shasum -a 256 -c
    unzip -tq "$file"
    cp "$file" "$app/$name.apk"
}
fetch aerial-standard 3273085 91e8ed8e9c68d0351b6f4fcad0a0f16b8471cc9896923138b5172858d40d8ad9
fetch aerial-lite 1020401 5c3b13dd679d2376117d673e189bc84cb6efae05f0ff00214707299a2ae59ac7
cp TVTools/AerialNotices.txt "$app/AerialNotices.txt"
sha=ea36dfee2c192eb4bc4aa006a52ec1d1f1c9740cfa132a1fb29df1d068bc3ee6
curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --max-time 90 -o "$tmp/guard.apk" https://github.com/pengchujin/aerial-tv/releases/download/v2.33/aerial-guard.apk
echo "$sha  $tmp/guard.apk" | shasum -a 256 -c
unzip -tq "$tmp/guard.apk"
cp "$tmp/guard.apk" "$app/aerial-guard.apk"
echo "$(wc -c < "$tmp/guard.apk" | tr -d ' ') $sha" > "$app/guard-info.txt"
