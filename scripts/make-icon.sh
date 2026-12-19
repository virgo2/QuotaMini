#!/bin/zsh
# 앱 아이콘을 SVG 원본(assets/icon/AppIcon-{light,dark}.svg)에서 다시 만든다. 저장소 루트에서 실행.
# - assets/AppIcon.icon: Icon Composer 형식. 라이트·다크 두 층을 모양새(appearance)에 따라 숨겨 시스템 모드를 따른다.
#   scripts/build-app.sh가 actool로 Assets.car(라이트·다크)와 AppIcon.icns(macOS 14·15용, 라이트)로 굽는다.
# - assets/AppIcon-1024.png, assets/AppIcon-dark-1024.png: README 등에 쓰는 둥근 틀 포함 그림.
set -euo pipefail
cd "${0:A:h}/.."
mkdir -p assets/AppIcon.icon/Assets
swift scripts/render-svg.swift assets/icon/AppIcon-light.svg assets/AppIcon.icon/Assets/light.png 1024 --full-bleed
swift scripts/render-svg.swift assets/icon/AppIcon-dark.svg assets/AppIcon.icon/Assets/dark.png 1024 --full-bleed
swift scripts/render-svg.swift assets/icon/AppIcon-light.svg assets/AppIcon-1024.png 1024
swift scripts/render-svg.swift assets/icon/AppIcon-dark.svg assets/AppIcon-dark-1024.png 1024

cat > assets/AppIcon.icon/icon.json <<'JSON'
{
  "fill" : "automatic",
  "groups" : [
    {
      "layers" : [
        {
          "glass" : false,
          "hidden-specializations" : [
            { "value" : true },
            { "appearance" : "dark", "value" : false }
          ],
          "image-name" : "dark.png",
          "name" : "dark"
        },
        {
          "glass" : false,
          "hidden-specializations" : [
            { "value" : false },
            { "appearance" : "dark", "value" : true }
          ],
          "image-name" : "light.png",
          "name" : "light"
        }
      ],
      "shadow" : { "kind" : "neutral", "opacity" : 0.5 },
      "translucency" : { "enabled" : false, "value" : 0.5 }
    }
  ],
  "supported-platforms" : { "squares" : "shared" }
}
JSON
echo "wrote assets/AppIcon.icon, assets/AppIcon-1024.png, assets/AppIcon-dark-1024.png"
