#!/bin/zsh
# Crea dist-release/MacOSUtil-X.Y.Z.dmg (app universal, firma ad hoc) y, con --publish, la publica como
# release vX.Y.Z en GitHub. La versión es la de VERSION en Scripts/build.sh.
# Uso: Scripts/release.sh [--publish]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' Scripts/build.sh)"
TAG="v${VERSION}"
OUT="dist-release"
DMG="${OUT}/MacOSUtil-${VERSION}.dmg"

if [[ " $* " == *" --publish "* ]]; then
  [[ -z "$(git status --porcelain)" ]] || { echo "✗ Hay cambios sin commit: haz commit antes de publicar."; exit 1; }
  ! gh release view "$TAG" >/dev/null 2>&1 || { echo "✗ La release $TAG ya existe: sube VERSION en Scripts/build.sh."; exit 1; }
fi

# Firma ad hoc: el certificado local solo vale en este Mac.
MACOSUTIL_UNIVERSAL=1 MACOSUTIL_SIGN_ID=- Scripts/build.sh
codesign --verify --deep --strict build/MacOSUtil.app

echo "→ Creando ${DMG}"
rm -rf "$OUT" && mkdir -p "$OUT/stage"
mv build/MacOSUtil.app "$OUT/stage/"
ln -s /Applications "$OUT/stage/Applications"
hdiutil create -quiet -volname "MacOSUtil ${VERSION}" -srcfolder "$OUT/stage" -fs HFS+ -format UDZO "$DMG"
rm -rf "$OUT/stage"
hdiutil verify -quiet "$DMG"
(cd "$OUT" && shasum -a 256 "${DMG:t}" > "${DMG:t}.sha256")
echo "✓ ${DMG} · $(du -h "$DMG" | cut -f1) · SHA-256 $(cut -d' ' -f1 "${DMG}.sha256")"

if [[ " $* " == *" --publish "* ]]; then
  echo "→ Publicando ${TAG} en GitHub"
  # Novedades (en inglés, como el resto): docs/release-notes/X.Y.Z.md, si existe.
  NEWS="docs/release-notes/${VERSION}.md"
  gh release create "$TAG" "$DMG" "${DMG}.sha256" --target "$(git rev-parse HEAD)" --title "MacOSUtil ${VERSION}" --notes-file - <<NOTES
$([[ -f "$NEWS" ]] && cat "$NEWS")

Universal app (Apple silicon and Intel), macOS 15 or later.

**Install:** open \`MacOSUtil-${VERSION}.dmg\` and drag MacOSUtil to Applications.

The app is not notarized by Apple, so the first time macOS says it can't verify it. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or run:

\`\`\`
xattr -dr com.apple.quarantine /Applications/MacOSUtil.app
\`\`\`

Check the download: \`shasum -a 256 MacOSUtil-${VERSION}.dmg\` must match \`MacOSUtil-${VERSION}.dmg.sha256\`.
NOTES
  echo "✓ $(gh release view "$TAG" --json url --jq .url)"
fi
