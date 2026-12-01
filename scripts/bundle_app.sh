#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DIR="$ROOT_DIR/DerivedData"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/MeetingAgent.app"
CONFIG="${1:-Debug}"

echo "[1/3] 使用 xcodebuild 编译 MeetingAgent (${CONFIG}，自动编译 MLX Metal Shaders)..."
xcodebuild \
  -scheme MeetingAgent \
  -destination 'platform=macOS,arch=arm64' \
  -configuration "$CONFIG" \
  -derivedDataPath "$DERIVED_DIR" \
  -skipMacroValidation \
  build

PRODUCTS_DIR="$DERIVED_DIR/Build/Products/$CONFIG"
BIN_PATH="$PRODUCTS_DIR/MeetingAgent"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "错误：未找到编译产物 $BIN_PATH" >&2
  exit 1
fi

echo "[2/3] 组装原生 macOS .app Bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$APP_BUNDLE/Contents/Frameworks"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/MeetingAgent"
cp "$ROOT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -f "$ROOT_DIR/Assets/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

# 拷贝所有 SwiftPM / MLX Metal Shader 资源 Bundle（包含 mlx-swift_Cmlx.bundle 的 default.metallib）
for bundle in "$PRODUCTS_DIR"/*.bundle; do
  if [[ -e "$bundle" ]]; then
    cp -R "$bundle" "$APP_BUNDLE/Contents/Resources/"
    # MLX 运行时同时支持从可执行文件同目录查找资源 bundle
    cp -R "$bundle" "$APP_BUNDLE/Contents/MacOS/"
  fi
done

# 拷贝动态库或 xcframework（如 NemoTextProcessing）
for fw in "$PRODUCTS_DIR"/*.framework "$PRODUCTS_DIR"/*.dylib; do
  if [[ -e "$fw" ]]; then
    cp -R "$fw" "$APP_BUNDLE/Contents/Frameworks/"
  fi
done

echo "[3/3] 执行 Ad-Hoc 本地签名..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "✅ 已生成原生离线应用：$APP_BUNDLE"
echo "启动方式：open \"$APP_BUNDLE\""
