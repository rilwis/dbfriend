#!/bin/sh
# ./build.sh        builds ../dist/DBFriend.app
# ./build.sh test   builds and runs the core tests
# ./build.sh uitest builds a separate test app and drives it with mouse and key events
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
codesign --force --sign - "$app"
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
