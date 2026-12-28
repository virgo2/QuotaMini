#!/bin/zsh
# QuotaMini.app을 굽는다: Release 유니버설 빌드(arm64 + x86_64) → dist/QuotaMini.app → Developer ID 서명(Hardened Runtime) → 서명 검사.
# 저장소 루트 어디서 불러도 된다.
#
#   scripts/build-app.sh              굽기만 한다(이 Mac에서 만든 앱은 격리 표시가 없어 그대로 열림)
#   scripts/build-app.sh --notarize   굽기 → Apple 공증 → 공증표 붙이기(staple) → Gatekeeper 확인
#                                     → 배포용 dist/QuotaMini-<판>-universal.zip 과 .sha256 생성
#
# 서명 인증서: QUOTAMINI_SIGN_IDENTITY(이름 또는 SHA-1). 없으면 키체인의 "Developer ID Application" 인증서가
#             정확히 1개일 때 그것을 쓴다.
# 공증 자격 증명: QUOTAMINI_NOTARY_PROFILE(기본 QuotaMini-notary). 한 번만 만들어 둔다:
#   xcrun notarytool store-credentials QuotaMini-notary --apple-id <Apple ID> --team-id <팀 ID>
set -euo pipefail
cd "${0:A:h}/.."

VERSION="1.2.3"
BUILD="10"
BUNDLE_ID="com.eungillee.QuotaMini"
APP="dist/QuotaMini.app"
NOTARIZE=0
for arg in "$@"; do
    case "$arg" in
        --notarize) NOTARIZE=1 ;;
        *) echo "알 수 없는 인자: $arg" >&2; exit 64 ;;
    esac
done

if [[ -n "${QUOTAMINI_SIGN_IDENTITY:-}" ]]; then
    IDENTITY="$QUOTAMINI_SIGN_IDENTITY"
else
    ids=("${(@f)$(security find-identity -v -p codesigning | awk '/"Developer ID Application: /{print $2}')}")
    ids=(${ids:#})
    if (( ${#ids} != 1 )); then
        echo "오류: Developer ID Application 인증서가 ${#ids}개입니다. QUOTAMINI_SIGN_IDENTITY로 지정하세요." >&2
        exit 1
    fi
    IDENTITY="${ids[1]}"
fi

swift build -c release --arch arm64 --arch x86_64 --product QuotaMiniApp
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
BIN="$BIN_DIR/QuotaMiniApp"
ARCHS="$(lipo -archs "$BIN")"
if [[ "$(tr ' ' '\n' <<< "$ARCHS" | sort | tr '\n' ' ')" != "arm64 x86_64 " ]]; then
    echo "오류: 유니버설(arm64 + x86_64) 빌드가 아닙니다: $ARCHS" >&2
    exit 1
fi

rm -rf -- "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/QuotaMini"
cp THIRD_PARTY_NOTICES.md LICENSE "$APP/Contents/Resources/"

# 앱 아이콘: Icon Composer 아이콘(라이트·다크)을 Assets.car로, macOS 14·15용 AppIcon.icns를 함께 굽는다.
ICON_TMP="$(mktemp -d)"
xcrun actool assets/AppIcon.icon --compile "$ICON_TMP" --platform macosx --minimum-deployment-target 14.0 \
    --app-icon AppIcon --output-partial-info-plist "$ICON_TMP/partial.plist" >/dev/null
cp "$ICON_TMP/Assets.car" "$ICON_TMP/AppIcon.icns" "$APP/Contents/Resources/"
rm -rf -- "$ICON_TMP"

# SwiftPM 타깃 리소스 번들(다국어 문자열 등)을 앱 번들 안에 반드시 포함한다.
for bundle_name in QuotaMini_QuotaCore.bundle QuotaMini_QuotaMiniUI.bundle; do
    if [[ ! -d "$BIN_DIR/$bundle_name" ]]; then
        echo "오류: SwiftPM 리소스 번들이 없습니다: $BIN_DIR/$bundle_name" >&2
        exit 1
    fi
    cp -R "$BIN_DIR/$bundle_name" "$APP/Contents/Resources/$bundle_name"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>ko</string>
    </array>
    <key>CFBundleDisplayName</key><string>QuotaMini</string>
    <key>CFBundleExecutable</key><string>QuotaMini</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>QuotaMini</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD}</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHumanReadableCopyright</key><string>© 2026 Eungil Lee. MIT License. Not affiliated with OpenAI, Anthropic, or Google.</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"
echo "만듦: $APP ($VERSION, 빌드 $BUILD, $BUNDLE_ID)"

if (( NOTARIZE )); then
    PROFILE="${QUOTAMINI_NOTARY_PROFILE:-QuotaMini-notary}"
    SUBMIT_ZIP="$(mktemp -d)/QuotaMini-submit.zip"
    ditto -c -k --keepParent "$APP" "$SUBMIT_ZIP"
    echo "공증 제출 중(보통 수 분)…"
    xcrun notarytool submit "$SUBMIT_ZIP" --keychain-profile "$PROFILE" --wait --timeout 30m
    rm -rf -- "${SUBMIT_ZIP:h}"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl -a -vv -t exec "$APP" 2>&1 | tee /dev/stderr | grep -q "source=Notarized Developer ID"

    DIST_ZIP="dist/QuotaMini-${VERSION}-universal.zip"
    rm -f -- "$DIST_ZIP" "$DIST_ZIP.sha256"
    ditto -c -k --keepParent "$APP" "$DIST_ZIP"
    (cd dist && shasum -a 256 "${DIST_ZIP:t}" > "${DIST_ZIP:t}.sha256")
    echo "배포본: $DIST_ZIP"
    cat "$DIST_ZIP.sha256"
fi
