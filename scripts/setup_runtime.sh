#!/bin/zsh
# Sets up MeetMind's local runtimes. Run once; downloads ~2 GB. Review before running.
set -euo pipefail
SUPPORT="$HOME/Library/Application Support/MeetMindAI"
mkdir -p "$SUPPORT/bin" "$SUPPORT/models/whisper" "$SUPPORT/python"
brew install whisper-cpp python@3.12
curl -L --fail -o "$SUPPORT/models/whisper/ggml-large-v3-turbo-q5_0.bin" \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin
/opt/homebrew/bin/python3.12 -m venv "$SUPPORT/python/venv"
"$SUPPORT/python/venv/bin/pip" install --upgrade pip
"$SUPPORT/python/venv/bin/pip" install pandas numpy scipy statsmodels scikit-learn plotly kaleido openpyxl python-docx \
  python-pptx pypdf reportlab beautifulsoup4 "psycopg[binary]" pymysql oracledb
ollama pull qwen3.5:9b
ollama pull qwen3-embedding:0.6b
echo "MeetMind runtimes ready."
