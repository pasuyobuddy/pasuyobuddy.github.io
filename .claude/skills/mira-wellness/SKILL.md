---
name: mira-wellness
description: Use for any Mira Wellness work (pasuyobuddy.com/mirawellness, Android app com.pasuyolabs.massage, Supabase + PayMongo). Holds how Toni likes to work, how releases go, and the key technical facts from past sessions.
---

# Mira Wellness – working notes

## How to talk to Toni (always)
- Call him "bro". Warm, short. Numbered steps with the exact button names.
- Answer the question first. **Build ONLY when he says "build" / "do it".** "Please remove…", "use this", "number 2" are not "build".
- Every message: PR number + link. Do not re-link an already merged PR as pending (check with `gh api repos/pasuyobuddy/pasuyobuddy.github.io/pulls/N --jq '[.state,.merged]'`). Say "no PR is open right now" when true.
- SQL: always paste inline in chat, and give the Supabase SQL editor link when asked: https://supabase.com/dashboard/project/ffzkblztfmdzdycndyaz/sql/new
- No repeated apologies. Be careful and verify before claiming.
- Never ask for or accept secrets in chat (PayMongo keys etc.). Keys go only into Supabase → Edge Functions → Secrets, typed by Toni.
- Toni merges PRs, runs SQL, deploys Supabase functions and uploads to Play himself.

## Repo and release
- Repo `pasuyobuddy/pasuyobuddy.github.io`, dev branch `claude/massage-booking-app-xjh3g7`. Web files in `mirawellness/`; Android Capacitor shell in `mirawellness-android/` (package `com.pasuyolabs.massage`).
- Website-only changes go live on merge (1–2 min, GitHub Pages). Toni closes the app fully and reopens it (twice if needed); Account shows the version. No Play upload for website-only changes.
- Cache-busting on every web change: `config.js` appVersion, `sw.js` CACHE, `?v=` in the html files, common.js fallback (sed the old version to the new one).
- Android build: workflow "Build Mira Wellness Android (signed)" (id 442783228, workflow_dispatch) → artifact `mira-wellness-signed` (.aab). Only Toni (or his "Mira agent") uploads to Play. Bump versionCode/versionName in `mirawellness-android/android/app/build.gradle` only for native changes (e.g. permissions). Last: 162 / 1.62. Web version at last note: 1.99.
- GitHub: no GraphQL; use `gh api` REST. Creating a PR fails if one is open for the branch (PATCH instead).
- Backend: Supabase project `ffzkblztfmdzdycndyaz`, Firebase "massagebuddy".

## Technical facts
- Transport fee: `mb_travel_calc` / `mb_quote_v3` / `mb_travel_fee`; tiers 5/10/20/30 km → ₱0/100/200/300; >30 km "too far". Fee locked at booking creation. Customer pin saved by `mb_create_booking_v5`. Customer-facing map shows no km/fee, only the red too-far warning; the fee appears only on the final Booking Summary.
- `mb_therapists_near(lat,lng,type)` for "Near me" (granted to anon + authenticated).
- `MB.pickMap` in common.js is the shared map picker (options title, hint, saveText, lat, lng, city, address, check, onNear, onSave).
- Repeat-unpaid rules (SQL v1.45): setting `unpaid_rules_on` (default OFF while in closed testing). Pause lengths editable in Admin → Settings.
- Massage types: table `mb_massage_types`; Home lists a type only if an approved therapist has an active service for it. Photos via `MB.typeImg` / `img/`.
- Android location needs ACCESS_FINE/COARSE_LOCATION in the manifest (added in 1.62).
- PayMongo (v1.99): Admin → Settings → GCash payments off/test/live chooses the key: `PAYMONGO_TEST_KEY` (test) or `PAYMONGO_LIVE_KEY` (live); old `PAYMONGO_SECRET_KEY` is a fallback. Webhook secrets saved per mode; run "Connect PayMongo" once per mode. Functions: `mb-pay`, `mb-paymongo-webhook` (Verify JWT OFF), `mb-refund`. Refund tries current key then the other. Only switch Admin to live after the live key is saved; test live with a small real booking and refund it.

## Open to-dos on Toni's side (as of Dec 13)
- Merge PR #95, deploy the 3 functions, add `PAYMONGO_TEST_KEY`.
- Add `PAYMONGO_LIVE_KEY` after PayMongo approves PrintInspire's business; do a small live test.
- Bless and Gracia set base location; therapists add the 3 new services; turn repeat-unpaid rules ON before launch.
- Not started: pay-first for new customers; "Any available" transport fee.
