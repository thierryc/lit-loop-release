#!/bin/sh
set -eu
# Resolve the audio runtime in its own project. Both MLX versions include a Metal
# library of the same name, so keep the complete helper app bundle intact.
case " ${ARCHS:-arm64} " in
  *" arm64 "*) ;;
  *) exit 0 ;;
esac
audio_build="$SRCROOT/.build/Audio"
helper="$audio_build/Build/Products/Release/LitTranscriber.app"
/usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$TMPDIR" USER="$USER" DEVELOPER_DIR="$DEVELOPER_DIR" /usr/bin/xcodebuild -quiet -project "$SRCROOT/AudioHelper/LitTranscriber.xcodeproj" \
    -scheme LitTranscriber -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$audio_build" -disableAutomaticPackageResolution \
    -skipMacroValidation ONLY_ACTIVE_ARCH=YES ARCHS=arm64 CODE_SIGN_STYLE=Manual \
    "DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM:-}" "CODE_SIGN_IDENTITY=${EXPANDED_CODE_SIGN_IDENTITY:--}" build
destination="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/LitTranscriber.app"
mkdir -p "$(dirname "$destination")"
/usr/bin/ditto "$helper" "$destination"
/usr/bin/codesign --verify --deep --strict "$destination"
