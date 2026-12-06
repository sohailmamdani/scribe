# Online keyboard dictation

Build 69 introduced **Keyboard Settings → Transcription → OpenAI · Online**. Capture remains in the keyboard's WebKit view. After Stop, the keyboard uploads mono 16 kHz signed 16-bit PCM to `https://re.tail31901a.ts.net/scribe/v1/transcriptions`; the dedicated gateway wraps it as WAV and calls OpenAI's `gpt-transcribe`. The keyboard polls for the result and uses the existing document-affinity checks for insertion. Build 70 connects directly to `re` over Tailscale. The containing iOS app is not needed after setup. The `re` server must remain online; Tailscale must be connected on the iPhone. Keyboard Full Access, microphone permission, internet connectivity, and a visible keyboard are required. The 60-second recording limit remains. Opening Scribe or its settings does not download Large-v3; native model preparation now starts when you explicitly use the native dictation flow.

Online mode is explicit. Existing users stay on local Whisper. Each saved recording includes its provider; recordings from older builds default to local Whisper. A failed online recording can be retried online or explicitly switched to local Whisper Base from the keyboard's options menu. Base must be installed first. No network fallback is performed for local recordings.

## Connecting a phone

An operator runs `python3 scripts/online/create-invitation.py`. This creates an owner-only local HTML page at `~/.local/share/scribe/online-setup.html`. Open the page on the Mac and scan its QR with the iPhone Camera. Scribe opens its setup screen; tap **Connect and enable online dictation** after reviewing the disclosure. Alternatively paste the invitation into the setup-code field. The invitation expires after 24 hours and can be redeemed once. If pairing fails after the server has consumed the code, create a fresh invitation.

The script briefly stops the isolated Scribe service to update its invitation state; it refuses while a transcription is active. It does not restart MyArchive. Delete the private setup page after use; never commit or publicly upload it. The page contains a one-use credential, not the OpenAI key. Creating a new invitation does not revoke an existing device.

The server issues a random device-specific credential and stores only its hash. The app writes that credential to protected App Group storage (0700 directory, 0600 file, complete iOS Data Protection, excluded from backup). **Disconnect this keyboard** revokes the credential at the server before removing the local copy. Operators can also stop the Scribe service, run its binary with `-revoke DEVICE_ID`, and restart it. Do not run the state-writing CLI while the service is running.

## Server and secrets

The gateway source is `server/`, using Go's standard library with no external dependencies. It runs on **re** as Sohail's lingering systemd user service, `scribe-transcription`, listening only on `127.0.0.1:8094`. Tailscale Serve provides private HTTPS at `https://re.tail31901a.ts.net`, forwarding to that loopback listener. There is no Funnel/public listener on re. The existing user has lingering enabled, so the service starts without an interactive login. Systemd restarts crashes and limits memory to 256 MB. Every transcription requires a device credential.

The OpenAI key is the same credential as MyArchive's dedicated `OPENAI_TTS_API_KEY`. It was matched in memory against the 1Password **OpenAi → API key for Raycast** field; its label does not describe all its uses. The Scribe copy lives only on re at `~/.config/scribe-transcription/config.json` (mode 0600). No provider key or shared device token is included in the app, keyboard, source, or release artifact. MyArchive still keeps its own TTS credential for its existing feature.

Deploy with `scripts/online/deploy.sh PRIVATE_CONFIG_JSON`. The protected JSON needs `openai_api_key` and `daily_seconds` (`3600`). Deployment sets `listen` to `127.0.0.1:8094` and `state_path` to `/home/sohail/.local/share/scribe-transcription/state.json`. Keep the handoff file outside the repository and delete it after deployment. The script runs race tests and vet, cross-compiles for Linux amd64, refuses active transcriptions, installs the user service, checks local health, enables private HTTPS, and verifies its certificate and health from the deploying Mac. It refuses conflicting Serve/Funnel configuration. The deployment machine must be connected to Tailscale.

The binary is `~/.local/lib/scribe-transcription/scribe-transcription`; the unit is `~/.config/systemd/user/scribe-transcription.service`. Use `ssh re 'systemctl --user status scribe-transcription'` for status. The invitation helper defaults to `re` and uses this user service. For manual revocation, stop the user service, run the binary with `-config ~/.config/scribe-transcription/config.json -revoke DEVICE_ID`, and restart it. Never run the CLI while the service is active.

Deployment keeps private rollback files under `~/.local/share/scribe-transcription/backup-TIMESTAMP`. To roll back code/config, stop the user service, restore the previous binary/config/unit, run `systemctl --user daemon-reload`, and start it. Preserve the newest state file: rolling state backwards could lose device revocations or paid-attempt reservations.

### Migration from MyArchive VPS

The move quiesced the VPS gateway, copied its state over SSH, and started the gateway on re. Existing device credentials, unused invitations, usage reservations, and recording recovery records were preserved. The old VPS service is disabled and its Scribe-specific key/config removed after verification. MyArchive's application, database, and TTS key are unchanged.

For build 69 compatibility, `https://myarchive.ai/scribe/v1/` remains an authenticated reverse-proxy route to re over Tailscale, using the `scripts/online/nginx.conf` snippet. nginx verifies re's HTTPS certificate. This route does not run another gateway or hold a Scribe provider key; all transcription processing and state now live on re. Build 70 bypasses that route and connects directly to re. Remove the compatibility route only when older clients are no longer needed.

## Recovery, billing, and retention

- Recordings are identified by UUID plus device identity and audio hash. Reusing an ID with changed audio/language is rejected. Completed requests are recovered without another OpenAI call, including after a gateway restart.
- A paid attempt and its duration allowance are persisted atomically before dispatch. There are no automatic provider retries. An explicit user retry has a new attempt ID, so replaying that retry cannot charge twice. A failed/uncertain request can have at most three attempts. Restarted in-flight work requires an explicit retry.
- At most two provider requests run concurrently. The gateway reserves at most 3,600 audio seconds per UTC day, including failed attempts, across all connected devices. This is an audio-duration cap, not a dollar-denominated budget. Limits are configurable on the server.
- Audio stays in memory on the gateway and is not logged or written to disk. nginx streams the bounded request. Completed transcripts are retained in the service's private state file for roughly 24 hours (cleanup runs each minute) to support recovery. Expired results become content-free idempotency tombstones. Device hashes, recording hashes, attempt counts, and tombstones remain until operator cleanup; these are not transcripts.
- The iPhone retains interrupted recordings until successful transcription or explicit Discard, and retains successful transcripts in existing Scribe history. Stopping or hiding the keyboard cancels client activity; an already accepted server request can finish and be retrieved later.
- OpenAI processes the audio. Its [current data controls](https://developers.openai.com/api/docs/guides/your-data) list `/v1/audio/transcriptions` as not used for training and with no abuse-monitoring/application-state retention. Those provider terms are separate from the gateway's short recovery cache.

## Verification

Run `swift test`, `node --test scripts/test-keyboard-web-capture.cjs`, and `(cd server && go test -race ./... && go vet ./...)`, then build the iOS app and keyboard. Gateway tests cover one-use invitations, authentication, bounded audio, the provider multipart/WAV contract, duplicate and conflicting submissions, explicit retry deduplication, durable recovery/revocation, duration limits, result expiry, and cross-device isolation. Swift tests cover routing, credential setup, provider errors without automatic retry, audio bounds, and preference migration.

The production Swift client successfully paired with the deployed HTTPS service. On the iOS 26.2 iPhone 17 Pro simulator, the real keyboard sent the public 11-second JFK sample, received the correct OpenAI transcript, and inserted it into Safari with the Scribe main process absent. The service recorded exactly one attempt and 11 reserved audio seconds. Online selection, connection status, and activation were visually checked. The fixture was injected as a saved recording; live microphone capture was not exercised.

For the move to re, all 164 Swift tests, Go race tests and vet, and the iOS simulator build passed. The production Swift client recovered a pre-migration recording and transcribed a new public 11-second fixture directly through re. Direct and compatibility routes recovered the same result after a service restart, with exactly one paid attempt for the new fixture. The original setup invitation remained valid; the updated invitation helper, pairing, and device revocation were exercised with a separate temporary credential. MyArchive health remained healthy.

Build 70 was uploaded successfully on December 6, 2026, with signed App Group entitlements verified for both targets. Apple reported that package processing had begun. Processing completion and Internal Testers assignment could not be verified because App Store Connect access was blocked by the previously observed account lock.

The release procedure is `scripts/release-ios-testflight.sh` after incrementing both iOS targets. Upload success does not establish completed processing or Internal Testers assignment. Physical-device live microphone behavior and latency still require device verification; simulator fixtures do not establish those properties.

Sources: [OpenAI file transcription](https://developers.openai.com/api/docs/guides/speech-to-text), [Apple keyboard Full Access](https://developer.apple.com/documentation/uikit/configuring-open-access-for-a-custom-keyboard), and [direct capture implementation](direct-whisper-dictation.md).
