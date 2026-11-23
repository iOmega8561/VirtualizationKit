#!/bin/bash
#
#  Copyright 2026 Giuseppe Rocco
#
#  Licensed under the Apache License, Version 2.0 (the "License");
#  you may not use this file except in compliance with the License.
#  You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
#  limitations under the License.
#
#
#  Build phase for host applications that embed the framework.
#
#  The framework carries the QEMU helper service, which in turn carries the
#  launcher and the emulator libraries. When the framework is copied into an
#  application, that nested code keeps whatever signature it came with: a
#  foreign team, an ad hoc signature, or none. App Store validation and the
#  sandbox both reject that, and a plain re-sign of the framework (or a --deep
#  one) drops the entitlements the helper and the launcher depend on.
#
#  The helper is also moved out of the framework, into the application's own
#  Contents/XPCServices folder. launchd registers the services in that folder
#  when the application starts; a service inside a framework is only
#  registered when the framework is loaded, and App Store and TestFlight
#  builds were found not to get it registered at all ("failed lookup ...
#  error = 3: No such process"), while development and Developer ID builds
#  did.
#
#  The helper's bundle identifier, which is the name its service is looked up
#  under and the name of its sandbox container, is changed to one of the
#  application's own: QEMU_HELPER_BUNDLE_IDENTIFIER if the target defines it,
#  otherwise "$(PRODUCT_BUNDLE_IDENTIFIER).QEMUHelper". Without that, every
#  application embedding the framework ships a service named
#  com.example.QEMUHelper, and all of them share one container while being
#  signed by different teams.
#
#  This script moves and re-identifies the helper, reseals the framework
#  without it (no entitlements, no --deep), then re-signs the helper's code
#  inside-out with the application's identity, each component with its own
#  entitlements:
#
#      1. the emulator libraries        (no entitlements)
#      2. the software TPM, if present   (QEMUTPM.entitlements)
#         and the launcher              (QEMULauncher.entitlements)
#      3. the helper service bundle     (QEMUHelper.entitlements)
#
#  The application itself is signed by Xcode after this phase, which seals
#  Contents/XPCServices together with the rest of the bundle.
#
#  The framework carries this script and the entitlements files in its
#  Resources/QEMUSupport folder. Add a "Run Script" phase to the application
#  target, after the phase that embeds the framework, that runs the embedded
#  copy:
#
#      /bin/bash "${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}/VirtualizationKit.framework/Resources/QEMUSupport/resign-embedded-helper.sh"
#
#  The entitlements files are looked up next to this script. With user script
#  sandboxing enabled, declare the embedded framework and the application's
#  XPCServices folder as inputs and outputs of the phase, or disable
#  sandboxing for it.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
LAUNCHER_ENTITLEMENTS="${SCRIPT_DIR}/QEMULauncher.entitlements"
TPM_ENTITLEMENTS="${SCRIPT_DIR}/QEMUTPM.entitlements"
HELPER_ENTITLEMENTS="${SCRIPT_DIR}/QEMUHelper.entitlements"

if [ "${CODE_SIGNING_ALLOWED:-YES}" = "NO" ]; then
    echo "note: code signing is disabled; nothing to re-sign"
    exit 0
fi

IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"

if [ -z "${IDENTITY}" ]; then
    # "Sign to Run Locally" leaves the expanded identity empty.
    IDENTITY="-"
fi

for FILE in "${LAUNCHER_ENTITLEMENTS}" "${HELPER_ENTITLEMENTS}" "${TPM_ENTITLEMENTS}"; do
    [ -f "${FILE}" ] || { echo "error: missing ${FILE}"; exit 1; }
done

# A secure timestamp only for archives with a real identity; it needs network
# access and is pointless for local builds.
if [ "${IDENTITY}" != "-" ] && [ "${ACTION:-build}" = "install" ]; then
    TIMESTAMP="--timestamp"
else
    TIMESTAMP="--timestamp=none"
fi

sign() {
    /usr/bin/codesign --force --options runtime "${TIMESTAMP}" --sign "${IDENTITY}" "$@"
}

FRAMEWORKS_DIR="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
APP_XPC_DIR="${TARGET_BUILD_DIR}/${XPCSERVICES_FOLDER_PATH}"
HELPER="${APP_XPC_DIR}/QEMUHelper.xpc"

for FRAMEWORK in "${FRAMEWORKS_DIR}"/*.framework; do

    [ -d "${FRAMEWORK}" ] || continue

    # The real version directory, so that the move does not go through the
    # Current symlink. Unversioned frameworks have none.
    VERSION_DIR=$(cd "${FRAMEWORK}/Versions/Current" 2>/dev/null && pwd -P) || VERSION_DIR="${FRAMEWORK}"
    EMBEDDED="${VERSION_DIR}/XPCServices/QEMUHelper.xpc"
    [ -d "${EMBEDDED}" ] || continue

    echo "Moving the QEMU helper of $(basename "${FRAMEWORK}") into the application"

    mkdir -p "${APP_XPC_DIR}"
    rm -rf "${HELPER}"
    /usr/bin/ditto "${EMBEDDED}" "${HELPER}"
    rm -rf "${VERSION_DIR}/XPCServices"

    if [ -L "${FRAMEWORK}/XPCServices" ]; then
        rm -f "${FRAMEWORK}/XPCServices"
    fi

    # The framework's seal covered the helper: reseal it without it, and
    # without --deep.
    sign "${FRAMEWORK}"
done

# A host that runs this phase embeds the framework on purpose. Incremental
# builds may skip "Embed Frameworks", in which case the helper moved by an
# earlier build is already in place and only needs signing. Finding it
# nowhere means the phase ran before the framework was embedded, or user
# script sandboxing hid the build products from it; either way the
# application would be unusable, so the build fails here rather than at the
# first start.
if [ ! -d "${HELPER}" ]; then
    echo "error: no QEMU helper in the frameworks of ${FRAMEWORKS_DIR} or in ${APP_XPC_DIR}."
    echo "error: Run this phase after \"Embed Frameworks\" and set ENABLE_USER_SCRIPT_SANDBOXING = NO for the target."
    exit 1
fi

# A new identifier for the helper, taken from the application's. The
# framework reads it back from the embedded bundle, so nothing else changes.
HELPER_IDENTIFIER="${QEMU_HELPER_BUNDLE_IDENTIFIER:-}"

if [ -z "${HELPER_IDENTIFIER}" ] && [ -n "${PRODUCT_BUNDLE_IDENTIFIER:-}" ]; then
    HELPER_IDENTIFIER="${PRODUCT_BUNDLE_IDENTIFIER}.QEMUHelper"
fi

if [ -n "${HELPER_IDENTIFIER}" ]; then
    echo "Identifying the QEMU helper as ${HELPER_IDENTIFIER}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${HELPER_IDENTIFIER}" "${HELPER}/Contents/Info.plist"
else
    echo "warning: no PRODUCT_BUNDLE_IDENTIFIER; the QEMU helper keeps its identifier"
fi

echo "Re-signing the QEMU helper with ${IDENTITY}"

if [ -d "${HELPER}/Contents/Frameworks" ]; then
    find "${HELPER}/Contents/Frameworks" -type f -name '*.dylib' -print0 \
        | while IFS= read -r -d '' LIBRARY; do
            sign "${LIBRARY}"
        done
fi

# The software TPM, present when the payload was built with it.
TPM="${HELPER}/Contents/MacOS/QEMUTPM"

if [ -f "${TPM}" ]; then
    sign --entitlements "${TPM_ENTITLEMENTS}" "${TPM}"
fi

LAUNCHER="${HELPER}/Contents/MacOS/QEMULauncher"

if [ -f "${LAUNCHER}" ]; then
    sign --entitlements "${LAUNCHER_ENTITLEMENTS}" "${LAUNCHER}"
else
    echo "warning: no launcher in ${HELPER}"
fi

sign --entitlements "${HELPER_ENTITLEMENTS}" "${HELPER}"
