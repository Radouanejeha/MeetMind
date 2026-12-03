# Installing MeetMind AI

1. Drag **MeetMind AI.app** into **Applications** and open it.
2. The first-run screen shows what is ready. MeetMind needs:
   - **Ollama** (https://ollama.com/download) with a chat model, e.g. `ollama pull qwen3.5:9b`.
   - For knowledge bases: `ollama pull qwen3-embedding:0.6b` and the Qdrant binary in
     `~/Library/Application Support/MeetMindAI/bin/qdrant`.
   - For listening to meetings: `brew install whisper-cpp` and the speech model
     `ggml-large-v3-turbo-q5_0.bin` in `~/Library/Application Support/MeetMindAI/models/whisper/`.
   - For analytics/reports: a Python 3.12 environment at `~/Library/Application Support/MeetMindAI/python/venv`
     with pandas, numpy, scipy, statsmodels, scikit-learn, plotly, kaleido, openpyxl, python-docx, python-pptx,
     pypdf, reportlab (see `scripts/setup_runtime.sh`). Static chart images use the installed Google Chrome.
   - Optional voice: a Google Cloud API key restricted to Cloud Text-to-Speech (Voice & Speech).
3. Grant **Microphone** and **Screen & System Audio Recording** when asked (needed to hear meetings),
   then quit and reopen MeetMind once.

Model weights are not bundled. Check each model's license (Ollama library page / Hugging Face) before commercial use.
