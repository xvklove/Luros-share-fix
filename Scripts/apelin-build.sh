#!/bin/bash
set -eu
: "${APELIN_PACKAGE_DIR:?run through apelin_project_build}"
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
: "${APELIN_BUILD_ID:?}" "${APELIN_CONFIGURATION:?}" "${TMPDIR:?}"
: "${APELIN_PREFIX?}"
cd "${APELIN_PROJECT_ROOT:?}"
missing=0
for tool in make xcodebuild xcrun swift swiftc python3 perl ldid; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf 'error: required build tool unavailable: %s\n' "$tool" >&2
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    printf '%s\n' 'error: Luros requires its supported Xcode build host; no package was produced.' >&2
    exit 69
fi
case "$APELIN_CONFIGURATION" in
    debug) configuration=Debug ;;
    release) configuration=Release ;;
    *) printf '%s\n' 'error: unknown build configuration' >&2; exit 64 ;;
esac
case "$APELIN_BOOTSTRAP" in
    roothide|rootless) ;;
    *) printf '%s\n' 'error: unknown bootstrap target' >&2; exit 64 ;;
esac
exec make deb "CONFIGURATION=$configuration" "FLAVOR=$APELIN_BOOTSTRAP" "DEB_OUTPUT=${APELIN_PACKAGE_DIR:?}/Luros_${APELIN_ARCHITECTURE:?}.deb"
