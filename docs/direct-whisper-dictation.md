# Direct Whisper dictation

Build 68 adds an opt-in preview in **Keyboard Settings → Dictate without opening Scribe**. Setup requests microphone access and downloads a pinned, SHA-256-verified 60 MB Whisper Base Q5_1 model. Enable the Scribe keyboard and Full Access in iOS Settings. After setup, the keyboard records and transcribes locally without waking or foregrounding the containing app. Keep the keyboard visible during transcription. Recordings are limited to 60 seconds.

This uses Whisper throughout. Direct mode uses the smaller Base model; it does not provide Large-v3 quality or Apple Foundation Models refinement. Turning it off restores the existing native Large-v3 session flow (including its existing Base background recovery). The failure panel also offers an explicit Large-v3 action. There is no automatic app switch, Apple Speech fallback, or cloud transcription in direct mode.

## Mechanism and evidence

Raycast's reported breakthrough is microphone capture through a small `WKWebView` in the keyboard. WebKit owns capture in separate processes. See [KeyboardKit's report](https://keyboardkit.com/blog/2026/11/20/raycast-has-solved-keyboard-dictation-without-main-app-round-trip) and [Stephan Cilliers' MIT example](https://github.com/stephancill/ios-keyboard-dictation). Their public evidence establishes the capture technique, not Raycast's proprietary inference implementation.

Scribe additionally compiles [whisper.cpp](https://github.com/ggml-org/whisper.cpp) to WebAssembly, so the model and inference allocations live in WebKit's content process. Only 256 KB model chunks cross the native bridge. The JS source is bundled, and its page disallows network access and navigation. The keyboard never loads WhisperKit/Core ML models.

A simulator experiment with `Button(intent:)` and `AudioRecordingIntent` on iOS 26.2 executed `perform()` in the keyboard process, rather than waking the main app. An iOS 27 execution-target experiment was compiled but not validated; no conclusion about that API is required by this implementation.

On the iOS 26.2 iPhone 17 Pro simulator, the actual keyboard and production `KeyboardWhisperEngine` correctly transcribed whisper.cpp's public JFK WAV while Safari stayed foregrounded and the Scribe main process was absent. Total engine setup and transcription took 15.1 seconds for the 11-second clip. The saved-recording Retry flow also completed with the main app terminated, offered explicit insertion for an unknown document, and inserted the expected text into Safari. One-time setup was visually verified. Simulator timings and memory behavior are not physical-device evidence. No physical iPhone was connected during implementation. The preview must be checked on device for microphone permissions, jetsam limits, latency, interruptions, and 60-second recordings.

## Lifecycle and recovery

Capture starts only after a tap and stops on cancellation, dismissal, interruption, or lost native heartbeat. Generation tokens reject stale callbacks. Stopping waits for the last PCM messages before inference. Saved PCM survives failed inference or keyboard dismissal; Retry transcribes that recording and Discard removes it. Successful results enter shared history. Automatic insertion requires the same known foreground document; otherwise an explicit Insert dictation action is required. No audio or transcript is logged by the production engine.

The preview is off by default and does not inherit build 67's reverted Apple Speech setting. Build 67 must be skipped if it appears in TestFlight; build 68 supersedes it with Whisper-only behavior.

## Rebuilding and validation

Activate Emscripten SDK **7.0.3**, then run `scripts/build-keyboard-whisper.sh`. The script pins whisper.cpp commit `197887742188b0ca0368e350b6815e57a80e1375`, builds SIMD with one thread (no cross-origin-isolated server or SharedArrayBuffer), and writes the bundled `whisper.js`. Source bindings and licenses are included. The model is pinned independently in `KeyboardWhisperModel.swift`; model weights are not committed.

- `swift test`: shared state, preference migration, result affinity and recovery.
- `node --test scripts/test-keyboard-web-capture.cjs`: exact shipped capture JS, including late permission/resume cancellation and heartbeat cleanup.
- `node scripts/test-keyboard-whisper.cjs MODEL.bin JFK.wav`: exact bundled WASM, known transcript, empty/oversized recording rejection. Obtain JFK.wav from the pinned whisper.cpp `samples` folder.
- Simulator build and the repository's signed TestFlight release script.

`scripts/whisper-web/IntegrationProbe.swift.example` preserves the temporary simulator harness. It is deliberately outside all app targets. Copy the pinned model and fixture PCM into the simulator App Group's `KeyboardWhisper` directory as `base-q5_1.bin` and `probe.pcm`; temporarily add the harness to the keyboard and its view as a 1-point background. Remove it before release. The production engine and capture code must be tested together with real microphone input on a physical device.
