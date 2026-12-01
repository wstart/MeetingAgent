#!/usr/bin/env bash
set -euo pipefail

# 使用 hfd + hf-mirror.com + aria2c 多线程高速下载 MeetingAgent 所需的纯离线语音模型：
# 1) FluidInference/sensevoice-small-coreml  (中英混杂 CoreML ANE 转写模型)
# 2) FluidInference/speaker-diarization-coreml (Pyannote/WeSpeaker CoreML ANE 说话人分离模型)

MODELS_DIR="${1:-$HOME/Library/Application Support/FluidAudio/Models}"
CONNECTIONS="${2:-8}"
export HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"

mkdir -p "$MODELS_DIR"

if ! command -v aria2c >/dev/null 2>&1; then
  echo "未检测到 aria2c，请先运行：brew install aria2" >&2
  exit 1
fi

HFD_SCRIPT="$MODELS_DIR/hfd.sh"
if [[ ! -x "$HFD_SCRIPT" ]]; then
  echo "正在获取 hfd.sh ($HF_ENDPOINT)..."
  curl -fsSL "$HF_ENDPOINT/hfd/hfd.sh" -o "$HFD_SCRIPT"
  chmod +x "$HFD_SCRIPT"
fi

cd "$MODELS_DIR"

echo "[1/2] 高速下载 SenseVoiceSmall (FP16 CoreML ANE 转写模型，约 472MB)..."
bash "$HFD_SCRIPT" FluidInference/sensevoice-small-coreml --exclude "*fp32*" --exclude "*int8*" -x "$CONNECTIONS"

echo "[2/2] 高速下载 Speaker Diarization (CoreML ANE 说话人分离模型)..."
bash "$HFD_SCRIPT" FluidInference/speaker-diarization-coreml -x "$CONNECTIONS"

echo "✅ 语音转写与说话人分离模型已全部就绪：$MODELS_DIR"
