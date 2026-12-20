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
curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --max-time 60 \
  https://api.github.com/repos/pengchujin/aerial-tv/releases/tags/v2.33 -o "$tmp/meta.json"
python3 - "$tmp/meta.json" >"$tmp/guard-info" <<'PY'
import json,sys,re
m=json.load(open(sys.argv[1]))
assert m['tag_name']=='v2.33'
a,=[x for x in m['assets'] if x['name']=='aerial-guard.apk']
h=a['digest']
assert re.fullmatch('sha256:[0-9a-f]{64}',h) and 100000<a['size']<30000000
print(a['size'],h[7:])
PY
read -r size sha <"$tmp/guard-info"
fetch aerial-guard "$size" "$sha"
cp "$tmp/guard-info" "$app/guard-info.txt"
