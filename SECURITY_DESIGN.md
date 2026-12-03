# Security Design

## Principles
1. Local-first: reasoning, ASR, RAG, analytics and vision never leave the Mac.
2. Least privilege: read-only data connectors; delegated Graph scopes unless the bridge is deployed.
3. No secrets in source, logs, the DMG or SQLite.
4. Human approval for every external action.

## Credentials
- Stored only in the macOS Keychain (`KeychainStore`, `kSecClassGenericPassword`,
  service `ai.meetmind.MeetMindAI`, accessibility `AfterFirstUnlockThisDeviceOnly`).
- Logical keys: `GOOGLE_CLOUD_TTS_API_KEY`, `MS_GRAPH_REFRESH_TOKEN`, `CONNECTOR_<uuid>`.
- The UI shows masked values only (`AIza••••••••3xQ`). Credentials can be replaced, removed and
  validated.
- The credential supplied earlier in the project brief is treated as compromised. It is
  never embedded, and the user must rotate it.
- A desktop API key can be extracted by a determined local user. Mitigations: restrict the
  key to the Cloud TTS API, set quotas and billing alerts, and support service-account OAuth later.

## Logging
`Log` passes every message through `Redactor` before it reaches `os.Logger` or the file log.
`Redactor` masks Google API keys (`AIza…`), bearer tokens, JWTs, `password=`/`key=` query
parameters and long secret-like strings. Transcripts and document content are never logged.
Only lengths, IDs and timings are logged.

## Data at rest
- SQLite is stored in the user's Application Support directory (FileVault-protected).
- Phase 11 adds encryption of sensitive columns (transcripts, observations) with a key held
  in the Keychain (CryptoKit AES-GCM).
- Configurable retention policy with purge jobs and user-initiated deletion.

## Network egress policy
| Destination | When | Data sent |
|---|---|---|
| 127.0.0.1:11434 (Ollama) | always | prompts (local only) |
| texttospeech.googleapis.com | only when Cloud TTS is on and privacy mode is off | the sentence being spoken |
| graph.microsoft.com / login.microsoftonline.com | Teams enabled | OAuth, calendar queries |
| Teams Media Bridge | bridge configured | TTS audio out; receives meeting media |
| Web research hosts | web research enabled | search queries |

The app never silently falls back from local to cloud. If Cloud TTS is unavailable while
privacy mode is on, the app falls back to `AVSpeechSynthesizer` or text only.

## Meeting privacy
- The bot's display name always contains "(AI Agent)". A disclosure banner is shown in the
  Live workspace.
- Media is persisted only after recording status is set and consent has been confirmed.
- Lobby and organiser policies are respected.

## AI safety boundaries
The agent cannot execute writes against data sources. Database connectors open read-only
sessions and reject non-`SELECT` statements at the parser level. Payments, customer-record
changes and production configuration changes are out of scope.

## Audit
The `audit_log` table records credential changes, connector queries (statement hash, row
count) and external publications, with a timestamp and actor.
