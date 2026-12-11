#!/bin/sh
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
HOST=${1:?Usage: scripts/deploy.sh root@router}
# Uses the caller's normal SSH configuration and authentication, never stored credentials.
ARCHIVE=$(mktemp -t hybrid-subscription.XXXXXX)
trap 'rm -f "$ARCHIVE"' EXIT HUP INT TERM
(cd "$HERE" && COPYFILE_DISABLE=1 tar -czf "$ARCHIVE" root htdocs po LICENSE NOTICE scripts/install-router.sh)
ssh "$HOST" '
 set -eu
 staging=$(mktemp -d)
 cleanup_staging() { rm -rf "$staging"; }
 trap cleanup_staging EXIT
 tar -xzf - -C "$staging"
 /bin/sh "$staging/scripts/install-router.sh"
' < "$ARCHIVE"
