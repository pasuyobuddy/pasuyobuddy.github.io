---
name: transcribe-buddy-dev
description: Use when changing, building, releasing or debugging Transcribe Buddy, the Android transcription/translation/recorder APK in android/TranscribeBuddy (Kotlin + Jetpack Compose + whisper.cpp JNI) - including APK download links, recordings the file picker can't see, slow or failing transcription, and "App not installed" on update.
---

# Transcribe Buddy (Android)

Offline-first Android app: live dictation (Android SpeechRecognizer, needs internet), on-device Whisper transcription of files and recordings, Whisper's built-in translate-to-English, a voice recorder, and history with .txt/.srt export. Package `com.pasuyobuddy.transcribe`, minSdk 26, arm64-v8a only.

## Building: only GitHub Actions can build the APK

This cloud container cannot download the Android SDK (`dl.google.com` is blocked), so never try a local Gradle build. Push to `claude/skills-access-0spucy` or `main` (paths `android/TranscribeBuddy/**`) and `.github/workflows/build-android.yml` builds, runs `testReleaseUnitTest`, checks that the CPU variant libraries are in the APK, and publishes to the prerelease **transcribe-latest**.

- APK link for the owner: `https://github.com/pasuyobuddy/pasuyobuddy.github.io/releases/download/transcribe-latest/TranscribeBuddy.apk`
- Watch a run without polling loops in the foreground: get the run id from `https://api.github.com/repos/pasuyobuddy/pasuyobuddy.github.io/actions/workflows/build-android.yml/runs?per_page=1`, then a background `until … completed …; do sleep 60; done`. On failure read the job log (`gh api repos/{owner}/{repo}/actions/jobs/{id}/logs`) and fix.
- Only report "ready" after the run concluded `success`; say it was not tested on a real phone.

What you **can** check locally:
- Native code: whisper.cpp v1.8.2 is cloned by CI into `app/src/main/cpp/whisper.cpp` (gitignored). Clone it into the scratchpad, build with cmake on the host (`-DBUILD_SHARED_LIBS=ON -DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=ON -DGGML_NATIVE=OFF`), and compile `whisper_jni.cpp` with `g++ -shared -fPIC -I$JAVA_HOME/include -I$JAVA_HOME/include/linux …` to catch JNI errors.
- Pure Kotlin helpers (`data/Formats.kt`, `audio/PcmUtils.kt`) have unit tests in `app/src/test/`.

## Map

| Path (under `app/src/main/`) | Role |
|---|---|
| `cpp/whisper_jni.cpp`, `cpp/CMakeLists.txt` | JNI bridge: `loadBackends`, `initContext`, `transcribe(ptr, samples, lang, threads, keepContext, translate)` returning `"LANG|xx"` then `"t0ms|t1ms|text"` lines |
| `whisper/WhisperLib.kt` | Kotlin side; **call `ensureBackends(ctx)` before `initContext`** |
| `whisper/TranscribeService.kt` | Foreground service: download model → decode to 16 kHz PCM → Whisper in 2-min chunks → save transcript. `start(ctx, path, title, source, keepAudio, audioRef)` |
| `whisper/ModelManager.kt` | Hugging Face `ggml-base-q5_1.bin` (57 MB) / `ggml-small-q5_1.bin` (181 MB, better for Tagalog/translation) |
| `audio/RecordService.kt` | Recorder (pause/resume); Stop = save only, never auto-transcribe |
| `audio/AudioPlayer.kt` | `AudioPlayer(ctx, ref)` + `Recordings` (shared-folder storage) |
| `audio/AudioDecoder.kt` | MediaExtractor/MediaCodec → 16 kHz mono PCM |
| `ui/Screens.kt` | All Compose screens (Home, Live, Record, Job, History, Detail, Recordings, Settings) |
| `data/` | Transcript JSON store, prefs (incl. `translateToEnglish`), Formats |

## Rules that came from real bugs

- **Recordings live in the phone's shared folder** (`Recordings/Transcribe Buddy`, or `Music/Transcribe Buddy` on Android 10–11) via MediaStore, so "Transcribe a file", the Files app and other apps can see them. Older phones keep `filesDir/recordings`. An audio reference is a file path **or** a `content://` URI: use `isContentRef`, `Recordings.toLocalFile` (copy before Whisper), `Recordings.exists/delete/durationOf`. Never call `File(ref)` on a reference.
- **Engine speed:** ggml ships CPU variants (`libggml-cpu-android_armv8.0_1…8.6_1.so`) loaded at runtime from `nativeLibraryDir`. That requires `useLegacyPackaging = true` in `app/build.gradle.kts`. Don't compile one library with `-march=armv8.2-a+…`: it crashes older budget phones.
- **Translate** = Whisper `params.translate` (any language → English only; files and recordings only, not Live).
- **Signing:** the CI debug keystore is not kept between builds, so every APK has a new key and Android refuses updates ("App not installed"). Until the owner chooses between a committed keystore and GitHub secrets (`SIGNING_KEYSTORE_BASE64`, `SIGNING_STORE_PASSWORD`, `SIGNING_KEY_ALIAS`, `SIGNING_KEY_PASSWORD`, already read by the workflow), tell them to uninstall first, and warn that this deletes History and the downloaded model.

## Talking to the owner

Non-technical, Taglish. Give the download link, numbered install steps, and what to test. When they report "hard to transcribe", ask: very slow / error text / stuck downloading model / crash, plus phone model.
