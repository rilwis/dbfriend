#!/bin/bash
# ./build.sh        builds ../dist/DBFriend.app
# ./build.sh test   builds and runs the core tests
# ./build.sh uitest builds a separate test app and drives it with mouse and key events
# ./build.sh dmg    builds the app, then .build/DBFriend.dmg, for people to download and for updates
# The tests need a THROWAWAY MySQL server loaded with ../shared/tests/seed.sql, on DBFRIEND_TEST_PORT.
set -eu
cd "$(dirname "$0")"
mkdir -p .build ../dist
flags="-swift-version 5 -target $(uname -m)-apple-macosx14.0 -module-cache-path .build/cache"

# Some Command Line Tools installs keep an old copy of a module file, which breaks every Swift build.
# Hide it from the compiler instead of changing the system.
inc=$(xcode-select -p)/usr/include/swift
if [ -f "$inc/module.modulemap" ] && [ -f "$inc/bridging.modulemap" ]; then
  : > .build/empty.modulemap
  echo "{\"version\":0,\"roots\":[{\"type\":\"file\",\"name\":\"$inc/module.modulemap\",\"external-contents\":\"$PWD/.build/empty.modulemap\"}]}" > .build/overlay.yaml
  flags="$flags -vfsoverlay .build/overlay.yaml -Xcc -ivfsoverlay -Xcc .build/overlay.yaml"
fi

if [ "${1:-}" = test ]; then
  swiftc $flags -O -wmo Sources/Core/*.swift Tests/main.swift -o .build/tests
  exec .build/tests
fi

app=../dist/DBFriend.app
id=com.rilwis.dbfriend
extra=
if [ "${1:-}" = uitest ]; then
  : "${DBFRIEND_TEST_PORT:?set it to the port of a throwaway MySQL server}"
  # Its own bundle id keeps its connections and passwords apart from the real app's.
  app=.build/dbfriend-uitest.app
  id=com.rilwis.dbfriend.uitest
  extra="-D UITEST Tests/ui.swift"
fi
swiftc $flags $extra -Osize -wmo -Xlinker -dead_strip Sources/Core/*.swift Sources/App/*.swift -o .build/dbfriend
[ -n "$extra" ] || strip -x .build/dbfriend
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/dbfriend "$app/Contents/MacOS/DBFriend"
sed "s/BUNDLE_ID/$id/; s/YEAR/$(date +%Y)/" Resources/Info.plist > "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/"

# One fixed self-signed certificate: updates must carry it, and macOS then keeps the access to saved passwords.
# KEEP A COPY of ../.signing. Without it, installed apps refuse every new version.
sign() {
  dir=$(dirname "$PWD")/.signing
  kc=$dir/dbfriend.keychain-db
  if [ ! -f "$kc" ]; then
    mkdir -p "$dir" && chmod 700 "$dir"
    pass=$(uuidgen); (umask 077; echo "$pass" > "$dir/password")
    (umask 077; /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -subj "/CN=DBFriend Local" -keyout "$dir/key.pem" -out "$dir/cert.pem" \
      -config <(printf '[req]\ndistinguished_name=d\nx509_extensions=e\n[d]\n[e]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\nbasicConstraints=critical,CA:false\n') 2>/dev/null
     /usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" -out "$dir/id.p12" -passout "pass:$pass")
    security create-keychain -p "$pass" "$kc"
    security import "$dir/id.p12" -k "$kc" -P "$pass" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple: -s -k "$pass" "$kc" >/dev/null
    rm "$dir/key.pem" "$dir/id.p12"
  fi
  security unlock-keychain -p "$(cat "$dir/password")" "$kc"
  hash=$(/usr/bin/openssl x509 -in "$dir/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)
  # codesign only sees keychains in the search list: add ours for a moment.
  old=()
  while IFS= read -r line; do old+=("$line"); done < <(security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/')
  trap 'security list-keychains -d user -s "${old[@]}"' EXIT
  security list-keychains -d user -s "${old[@]}" "$kc"
  codesign --force --sign "$hash" --keychain "$kc" "$app"
  security list-keychains -d user -s "${old[@]}"
  trap - EXIT
}
if [ -n "$extra" ]; then codesign --force --sign - "$app"; else sign; fi
echo "Built $app"

if [ "${1:-}" = uitest ]; then
  clean() {
    defaults delete $id >/dev/null 2>&1 || true
    while security delete-generic-password -s $id >/dev/null 2>&1; do :; done
  }
  clean
  # In the background, so that it does not take the screen from the person at the Mac.
  # Not inside the project: macOS would ask for permission to use the Documents folder.
  log=$(mktemp "${TMPDIR:-/tmp}/dbfriend-uitest.XXXXXX")
  cp ../shared/tests/seed.sql "$log.sql"
  open -g -n -W --env DBFRIEND_TEST_PORT="$DBFRIEND_TEST_PORT" --env DBFRIEND_SHOTS="${DBFRIEND_SHOTS:-}" --env DBFRIEND_LOG="$log" --env DBFRIEND_SEED="$log.sql" "$app"
  cat "$log"
  grep -q ' 0 failed' "$log" && ok=0 || ok=1
  clean
  rm -f "$log" "$log.sql"
  exit $ok
fi

if [ "${1:-}" = dmg ]; then
  # Resources/dmg-window is the .DS_Store with the size of the window and the place of the two icons.
  rm -rf .build/dmg .build/DBFriend.dmg
  mkdir .build/dmg
  ditto "$app" .build/dmg/DBFriend.app
  ln -s /Applications .build/dmg/Applications
  cp Resources/dmg-window .build/dmg/.DS_Store
  hdiutil create -quiet -volname DBFriend -srcfolder .build/dmg -fs HFS+ -format ULMO .build/DBFriend.dmg
  ls -l .build/DBFriend.dmg
fi
