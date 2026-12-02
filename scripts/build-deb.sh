#!/bin/bash
# Builds Debian packages of this fork of Files.
#
#   scripts/build-deb.sh "What changed"   bump the version (+localN -> +localN+1), add a changelog
#                                          entry and build
#   scripts/build-deb.sh --rebuild        build the current version again
#
# The packages end up in ../elementary-files-dist and the command to install them is printed.
# The changelog entry is signed with the git user name and email of this repository (dch would
# otherwise fall back to user@hostname).
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")/.."
DIST_DIR="$(readlink -f ..)/elementary-files-dist"

if [ $# -ne 1 ] || [ -z "$1" ]; then
    sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi

for tool in dch dpkg-buildpackage dpkg-parsechangelog fakeroot; do
    command -v "$tool" >/dev/null || { echo "Missing $tool (sudo apt install devscripts dpkg-dev fakeroot)"; exit 1; }
done

version="$(dpkg-parsechangelog -S Version)"
if [ "$1" != "--rebuild" ]; then
    name="$(git config user.name || true)"
    email="$(git config user.email || true)"
    if [ -z "$name" ] || [ -z "$email" ]; then
        echo "Set git user.name and user.email first: they sign the changelog entry"
        exit 1
    fi

    if [[ "$version" =~ ^(.*\+local)([0-9]+)$ ]]; then
        new_version="${BASH_REMATCH[1]}$((BASH_REMATCH[2] + 1))"
    else
        new_version="${version}+local1"
    fi

    distribution="$(lsb_release -cs 2>/dev/null || echo noble)"
    DEBFULLNAME="$name" DEBEMAIL="$email" \
        dch --newversion "$new_version" --distribution "$distribution" --force-distribution "$1"
    version="$new_version"
    echo "Version $version"
fi

dpkg-buildpackage -us -uc -b
fakeroot debian/rules clean

mkdir -p "$DIST_DIR"
shopt -s nullglob
built=(../*_"${version}"_*.deb ../*_"${version}"_*.ddeb ../*_"${version}"_*.buildinfo ../*_"${version}"_*.changes)
mv "${built[@]}" "$DIST_DIR/"

echo
echo "Packages in $DIST_DIR. Install with:"
echo "  sudo apt install --allow-change-held-packages \\"
echo "    $DIST_DIR/pantheon-files_${version}_amd64.deb \\"
echo "    $DIST_DIR/libpantheon-files-core0_${version}_amd64.deb"
