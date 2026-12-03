# MeetMind AI

MeetMind AI is a private AI business analyst for Microsoft Teams, running on your Mac. It joins as a labelled guest, stays silent until called by name, then answers aloud from the meeting, shared slides, documents, websites and past meetings. It writes minutes with actions and risks. Its AI runs locally.

A native macOS app (SwiftUI, Swift 6, Apple Silicon). Local intelligence: Ollama/Qwen reasoning and vision, Whisper speech recognition, hybrid search (SQLite FTS5 + vectors in the same SQLite database), website crawling and Python analytics. Google Cloud Text-to-Speech is the only cloud service (the spoken sentence only; off in local-only mode).

> Status: Phases 1–7, 9–11 complete; Phase 10 and 12 partial; Phase 8 (Teams bot) blocked on Microsoft/Azure prerequisites. See [DEVELOPMENT_STATUS.md](DEVELOPMENT_STATUS.md).

## Requirements
- Apple Silicon Mac, macOS 15+, Xcode 26+, [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- [Ollama](https://ollama.com/download) running locally with at least one chat model (e.g. `ollama pull qwen3.5:9b`)

## Build and run
```bash
xcodegen generate
open MeetMindAI.xcodeproj            # ⌘R in Xcode
# or from the command line:
xcodebuild -project MeetMindAI.xcodeproj -scheme MeetMindAI -configuration Debug -derivedDataPath build build
open "build/Build/Products/Debug/MeetMind AI.app"
```

## Runtimes
`scripts/setup_runtime.sh` installs whisper.cpp, the Whisper model, Qdrant, the Python analytics environment and the Ollama models (review it first). `scripts/make_dmg.sh` builds `dist/MeetMind AI.dmg`. Installation guide: [docs/INSTALL.md](docs/INSTALL.md).

## Tests
```bash
cd Packages/MeetMindCore
swift test                              # unit tests
MEETMIND_INTEGRATION=1 swift test       # + real Ollama integration
```

## Where data lives
`~/Library/Application Support/MeetMindAI/`: SQLite database, logs, backups, and later knowledge bases
and meetings. Credentials are stored only in the macOS Keychain (service `ai.meetmind.MeetMindAI`).

## Configuration
Settings live in the app (⌘, or the sidebar). They cover the Ollama endpoint, timeouts, context window,
thinking, privacy (local-only mode), retention and log level.

## Documentation
- [ARCHITECTURE.md](ARCHITECTURE.md): modules, topology, Teams architecture
- [TECHNICAL_REQUIREMENTS.md](TECHNICAL_REQUIREMENTS.md): measured environment, Google TTS, Microsoft permissions, infrastructure
- [SECURITY_DESIGN.md](SECURITY_DESIGN.md): credentials, redaction, egress policy, privacy
- [DEVELOPMENT_PLAN.md](DEVELOPMENT_PLAN.md): phases and dependencies
- [TESTING.md](TESTING.md): test suites, benchmark results, manual checks
