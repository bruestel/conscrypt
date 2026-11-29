#!/bin/sh
#
# Turns the m2repo-uber artifact of a CI run into a bundle ZIP for the
# Maven Central Publisher Portal (https://central.sonatype.com):
# signs every file with GPG, adds checksums and zips the Maven layout.
#
# Usage:
#   scripts/prepare-central-bundle.sh <run-id> [gpg-key-id]
#
#   run-id      GitHub Actions run of bruestel/conscrypt, e.g. 46174823434
#   gpg-key-id  key to sign with (default: gpg's default key)
#
# Only conscrypt-openjdk-uber goes into the bundle. Set INCLUDE_OPENJDK=1 to
# also publish the conscrypt-openjdk module with its per-platform jars.
#
# Result: central-bundle-<version>.zip in the current directory. Upload it in
# the portal under "Publish Component", then press "Publish" once it is validated.

set -eu

die() { echo "error: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: $0 <run-id> [gpg-key-id]"
RUN_ID=$1
GPG_KEY=${2:-}
REPO=${REPO:-bruestel/conscrypt}

for tool in gh gpg zip sha1sum md5sum sha256sum sha512sum; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' not found"
done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "==> Downloading m2repo-uber from run $RUN_ID"
gh run download "$RUN_ID" -R "$REPO" -n m2repo-uber -D "$WORK/m2"

# Local Maven metadata does not belong into a Central deployment.
find "$WORK/m2" -name 'maven-metadata-local.xml' -delete

if [ "${INCLUDE_OPENJDK:-0}" != 1 ]; then
    rm -rf "$WORK/m2/net/bruestel/conscrypt-openjdk"
fi

POM=$(find "$WORK/m2" -path '*conscrypt-openjdk-uber*' -name '*.pom' | head -n 1)
[ -n "$POM" ] || die "no conscrypt-openjdk-uber POM in the artifact"
VERSION=$(basename "$(dirname "$POM")")

echo "==> Version $VERSION, files:"
(cd "$WORK/m2" && find . -type f | sort | sed 's/^\.\//    /')

echo "==> Signing (gpg may ask for the passphrase)"
find "$WORK/m2" -type f \( -name '*.jar' -o -name '*.pom' \) | sort | while read -r f; do
    if [ -n "$GPG_KEY" ]; then
        gpg --batch --yes --armor --detach-sign --local-user "$GPG_KEY" "$f"
    else
        gpg --batch --yes --armor --detach-sign "$f"
    fi
done

echo "==> Checksums"
find "$WORK/m2" -type f \( -name '*.jar' -o -name '*.pom' \) | while read -r f; do
    md5sum "$f" | cut -d' ' -f1 | tr -d '\n' > "$f.md5"
    sha1sum "$f" | cut -d' ' -f1 | tr -d '\n' > "$f.sha1"
    sha256sum "$f" | cut -d' ' -f1 | tr -d '\n' > "$f.sha256"
    sha512sum "$f" | cut -d' ' -f1 | tr -d '\n' > "$f.sha512"
done

echo "==> Verifying signatures"
find "$WORK/m2" -name '*.asc' | while read -r sig; do
    gpg --batch --verify "$sig" "${sig%.asc}" 2>/dev/null || die "bad signature: $sig"
done

OUT=$PWD/central-bundle-$VERSION.zip
rm -f "$OUT"
(cd "$WORK/m2" && zip -qr "$OUT" net)
echo "==> Done: $OUT"
echo "    Upload at https://central.sonatype.com/publishing/deployments (Publish Component)."
