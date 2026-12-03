# Technical Requirements

_Environment inspected 2026-11-21_

## 1. Development machine (measured)

| Item | Value | Status |
|---|---|---|
| Hardware | Apple M4 Pro, arm64, 24 GB unified memory | ✅ |
| macOS | 15.6 (24G84) | ✅ deployment target: macOS 15.0 |
| Xcode | 26.2 (17C52) | ✅ |
| Swift | 6.2.3 | ✅ Swift 6 language mode |
| XcodeGen | 2.48.0 | ✅ used to generate the Xcode project |
| Disk | 477 GB free | ✅ |
| Python | 3.15.2 (default), 3.12 (Homebrew) | ⚠️ use 3.12 venv for ML wheels |
| Ollama | 0.40.17, running on 127.0.0.1:11434 | ✅ |
| Installed models | `qwen3.5:9b` (completion, vision, tools, thinking; 262k ctx) | ✅ |
| Embedding model | none | ❌ Phase 5 — `ollama pull qwen3-embedding:0.6b` (needs approval) |
| whisper.cpp | not installed | ❌ Phase 4 — `brew install whisper-cpp` + model download |
| Qdrant | not installed | ❌ Phase 5 — official arm64 macOS release binary |
| Python libs | pandas, numpy, scipy, statsmodels, sklearn, plotly: none | ❌ Phase 6 — app-managed venv |
| tesseract / poppler / ffmpeg / sqlite | installed (Homebrew) | ✅ |
| Docker | not installed | n/a (not required) |

Note: on this machine `head` resolves to libwww-perl's `HEAD` because the filesystem is
case-insensitive. Scripts should call `/usr/bin/head`.

## 2. Google Cloud Text-to-Speech

- Endpoints: `POST https://texttospeech.googleapis.com/v1/text:synthesize`,
  `GET https://texttospeech.googleapis.com/v1/voices[?languageCode=xx-XX]`.
- Auth: API key sent in the `X-Goog-Api-Key` header (not in the query string, so it stays
  out of URL logs). OAuth service-account tokens are a later option.
- Required from the user: a Google Cloud project with Text-to-Speech API enabled and a
  **newly rotated** API key that is restricted to "Cloud Text-to-Speech API", with quotas set.
- Encodings: `LINEAR16`, `MP3`, `OGG_OPUS` (also `MULAW`, `ALAW`). The response field
  `audioContent` is Base64.
- Arabic: availability is checked at runtime through `voices?languageCode=ar-XA`.
- Limits: requests are capped at 5,000 bytes of input, so text is split at sentence boundaries.

## 3. Python analytics runtime (Phase 6)

App-managed venv at `Application Support/MeetMindAI/python/venv`, created only with the
user's consent from `python3.12`. Packages: pandas, numpy, scipy, statsmodels, scikit-learn,
plotly, kaleido, openpyxl, python-docx, python-pptx, pypdf. The worker talks JSON-RPC over
stdin/stdout and has no network access.

## 4. Microsoft Teams prerequisites

### 4.1 What works from the Mac alone (delegated Graph)
| Capability | API | Permission (delegated) | Admin consent |
|---|---|---|---|
| Sign-in | Entra ID OAuth 2.0 auth code + PKCE (public client) | `openid profile offline_access User.Read` | No |
| Upcoming meetings | `GET /me/calendarView` | `Calendars.Read` | No |
| Meeting details by join URL | `GET /me/onlineMeetings?$filter=JoinWebUrl eq '…'` | `OnlineMeetings.Read` | No |
| Transcripts after the meeting (if enabled) | `/me/onlineMeetings/{id}/transcripts` | `OnlineMeetingTranscript.Read.All` | Yes |

### 4.2 What requires extra infrastructure
| Capability | Requirement |
|---|---|
| Join a meeting as an AI participant | Azure Bot registration with Teams channel and calling enabled; Graph application permissions `Calls.JoinGroupCall.All`, `Calls.InitiateGroupCall.All` (admin consent); public HTTPS callback endpoint |
| Receive raw meeting audio / screen-share (VBSS) | **Application-hosted media bot**: C#/.NET, `Microsoft.Graph.Communications.Calls.Media`, **Windows Server VM in Azure** with a public IP, TLS certificate and open media ports; `Calls.AccessMedia.All` (admin consent) |
| Speak into the meeting | Same media bot (sends PCM audio frames) |
| Persist media | Bot must call `updateRecordingStatus` (recording indicator) before saving media; organisational/legal consent required |
| Present charts on the meeting stage | Teams meeting app (manifest + HTTPS-hosted static web page using Teams JS SDK `shareAppContentToStage`). This is a small web surface hosted for Teams. It is not the main app. |
| Lobby | The bot cannot bypass the lobby; it waits to be admitted according to meeting policy |

The bot always appears as an application/bot, never as a human user. Browser automation of
the Teams client is explicitly out of scope.

## 5. Signing and distribution (Phase 12)
Apple Developer ID Application certificate, `notarytool` credentials and hardened runtime are
required. Entitlements: `com.apple.security.device.audio-input`,
`com.apple.security.network.client`. The App Sandbox is off for now because the app runs
local helper processes (whisper.cpp, Python, Qdrant); this will be revisited before release.
