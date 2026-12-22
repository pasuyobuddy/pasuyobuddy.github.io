# Massage Buddy – setup steps (v1.00)

Web addresses once uploaded:
- Customers: `https://pasuyobuddy.com/mirawellness/`
- Therapists: `https://pasuyobuddy.com/mirawellness/therapist.html`
- Admin (you): `https://pasuyobuddy.com/mirawellness/admin.html`

---

## Part A – Database (Supabase) ~10 minutes

1. Go to **supabase.com** → **New project** (top right).
   - Name: `massagebuddy`, Region: **Singapore**, make a strong database password (keep it safe).
   - Use a NEW project (not the PasuyoBuddy one), so login emails say Massage Buddy, not PasuyoBuddy.
2. Wait until the project is ready (about 2 minutes).
3. Left menu → **SQL Editor** → **New query**.
4. Open `mirawellness/sql/massagebuddy_setup_v1.00_20261122.sql`, copy **everything**, paste, press **Run**.
   - At the bottom you should see **ok = 1**.
5. Left menu → **Project Settings** (gear) → **API**. Copy:
   - **Project URL**
   - **anon public** key (NOT the service_role key)
6. Open `mirawellness/config.js` and paste them into `supabaseUrl` and `supabaseAnonKey`.
7. Left menu → **Authentication** → **URL Configuration**:
   - Site URL: `https://pasuyobuddy.com/mirawellness/`
   - Redirect URLs → Add: `https://pasuyobuddy.com/mirawellness/**`

## Part B – Upload to the website

Upload the whole `massage` folder into the `pasuyobuddy.github.io` repo (keep the folder name `massage`).
Commit changes → wait 1–10 minutes → open `pasuyobuddy.com/mirawellness/`.

## Part C – Make yourself admin

1. Open `pasuyobuddy.com/mirawellness/admin.html` → **Create an account** with your email.
2. The page shows a small SQL with your email. Copy it → Supabase → **SQL Editor** → **Run**.
3. Refresh the admin page. Done.

## Part D – Test it (5 minutes)

1. On your phone open `.../massage/therapist.html` → create a therapist account → fill profile, photo, ID → **Submit**.
2. Set **Services** (turn on + price) and **Schedule** (days + hours).
3. Admin → **Therapists** → **Approve**.
4. Another phone/browser: `.../massage/` → choose therapist → massage → date/time → address → **Confirm booking**.
5. Therapist → **Accept**. Customer sees **Confirmed**.

---

## Optional

### Google login
Supabase → **Authentication** → **Sign In / Providers** → **Google** → turn on.
Needs a Google Cloud "OAuth client" (Client ID + Secret). Ask Claude for click-by-click steps when ready.

### Phone (SMS code) login
Supabase → **Authentication** → **Sign In / Providers** → **Phone** → needs an SMS provider (e.g. Twilio, Semaphore via Twilio-compatible). SMS costs money per message. Email login works without it.

### Phone notifications (Firebase, free)
The app already shows notifications inside the app (bell icon). Phone pop-up alerts need:
1. **console.firebase.google.com** → Add project `massagebuddy` (Analytics off).
2. Project settings (gear) → General → **Your apps** → Web `</>` → register → copy the config values into `config.js` → `firebase: { ... }`.
3. Project settings → **Cloud Messaging** → Web Push certificates → **Generate key pair** → copy into `vapidKey`.
4. Project settings → **Service accounts** → **Generate new private key** → downloads a JSON file. **Keep it secret, never upload it to GitHub.**
5. Supabase → **Edge Functions** → **Deploy a new function** → **Via Editor** → name `mb-push` → paste `mirawellness/supabase/functions/mb-push/index.ts` → Deploy.
6. Supabase → **Edge Functions** → **Secrets** → add `FIREBASE_SERVICE_ACCOUNT` = paste the whole JSON file content yourself.
7. Supabase → **Database** → **Webhooks** → **Create** → table `mb_notifications`, event **Insert**, type **Supabase Edge Functions**, function `mb-push` → turn on "Add auth header with service key" → Create.
8. Upload the new `config.js`. Users tap **Turn on notifications** in the app.

iPhone: works only after the customer taps Share → **Add to Home Screen** (iOS 16.4+).

---

## Settings you can change (Admin → Settings)
Commission % (default 20), travel time between bookings (30 min), minimum notice (120 min),
accept time limit (60 min), customer cancel limit (3 hours), days ahead (14), support GCash number & email.

## How money works (v1 = cash)
Customer pays the therapist cash after the massage → therapist owes Massage Buddy the commission →
therapist sends it by GCash → you record it in Admin → **Money** → **Record payment**.
Online payment (GCash / card) can be added in version 2.

---

## GCash payments (PayMongo) – v1.11

1. Supabase → SQL Editor → run `mirawellness/sql/massagebuddy_payments_update_v1.13_20261127.sql` → `ok = 1`.
2. PayMongo dashboard → Developers → API keys → copy the **test secret key** (`sk_test_...`).
   Supabase → Edge Functions → Secrets → add `PAYMONGO_SECRET_KEY` = that key. (Never paste it in chat or GitHub.)
3. Supabase → Edge Functions → Deploy a new function → Via Editor, three times:
   - `mb-pay` ← `mirawellness/supabase/functions/mb-pay/index.ts`
   - `mb-paymongo-webhook` ← `mirawellness/supabase/functions/mb-paymongo-webhook/index.ts`
     → then open its settings and turn **OFF "Verify JWT"** (PayMongo can't send a Supabase login; the function checks PayMongo's signature instead).
   - `mb-refund` ← `mirawellness/supabase/functions/mb-refund/index.ts`
4. Supabase → Database Webhooks → Create: name `mb_refund`, table `mb_refunds`, event **Insert**, type Supabase Edge Functions → `mb-refund`.
5. Merge the GitHub PR → open Admin → Settings → **Connect PayMongo** (registers the payment webhook; the secret is stored automatically).
6. Test: book with GCash → PayMongo test page → authorize → app shows "Payment received".
   Cash bookings pay a GCash **deposit** first (default ₱200; Admin → Settings, 0 = no deposit).
   Switch Admin → Settings → GCash payments to **live** only after PayMongo approves the account and the live key is saved (see "Test and live keys" below).

### Test and live keys (v1.99)
Two secrets, so you can switch from Admin without touching Supabase again:
- `PAYMONGO_TEST_KEY` = `sk_test_...` (used when Admin → Settings → GCash payments = **test**)
- `PAYMONGO_LIVE_KEY` = `sk_live_...` (used when it = **live**; only after PayMongo approves the business)
The old `PAYMONGO_SECRET_KEY` still works as a fallback.
Redeploy `mb-pay`, `mb-paymongo-webhook`, `mb-refund` (new code). Then, once per mode: pick the mode in Admin → Save → **Connect PayMongo**.
Refunds try the current key and then the other one, so a test payment can still be refunded after going live.

---

## Therapist wallet – v1.12

1. Supabase → SQL Editor → run `mirawellness/sql/massagebuddy_wallet_update_v1.14_20261129.sql` → `ok = 1`.
   Approved therapists get the welcome free credit (default ₱200); old balances move into the wallets once.
2. Supabase → Edge Functions → **mb-pay** → Code → replace with the new `mirawellness/supabase/functions/mb-pay/index.ts` → Deploy.
3. Same for **mb-paymongo-webhook** (new `index.ts`) → Deploy → check Settings: **Verify JWT** still **OFF**.
4. Merge the GitHub PR (app v1.12).
5. Admin → Settings → **Therapist wallet**: minimum to accept cash bookings (₱200), welcome credit (₱200, 30 days,
   monthly budget), smallest withdrawal (₱500), top-up limits (₱100–₱10,000).
6. Admin → Money: withdrawal requests (send by GCash → **Mark sent** with the reference), wallets, history, Add / take.

## Top-up GCash fee – v1.13
1. SQL Editor → run `mirawellness/sql/massagebuddy_topup_fee_update_v1.15_20261129.sql` → `ok = 1`.
2. Edge Functions → **mb-pay** → Code → paste the new `index.ts` → **Deploy updates** (check "deployed … ago" changes).
3. Merge the PR. Admin → Settings → Therapist wallet → "GCash fee on top-ups (%)" (default 2.5, 0 = you pay).

## Changing the alert sounds (v1.84, Android app 1.61+)
The sounds are no longer fixed in the app. They come from `mirawellness/sounds.json`:
```
{ "version": 1, "booking": "mira-jingle.mp3", "message": "mira-message.mp3", "general": "mira-general.mp3" }
```
To change a sound:
1. Upload the new sound file (MP3 or OGG, under 2 MB, about 5-10 seconds) to the `mirawellness` folder on GitHub.
   Use a NEW file name (e.g. `mira-jingle2.mp3`) so phones do not use an old saved copy.
2. Edit `sounds.json`: put the new file name, and raise `"version"` by 1 (1 -> 2). Commit.
3. Done. The in-app sound changes right away. Phones get the new push sound the next time they open the app
   (the app downloads it, makes new channels `mira_<kind>_v<N>`, and tells the server its version).
Phones that have not opened the app yet keep their old sound. Android 9 and older always use the built-in sounds.

## Choosing the alert sounds in Admin (v1.86)
1. SQL Editor → run `mirawellness/sql/mirawellness_sounds_update_v1.42_20261212.sql` → `ok = 1`.
2. Admin → Settings → **🔔 Notification sounds**: pick a sound for New booking, Chat message and Everything else, tap ▶ to listen, then **Save sounds**.
3. Phones with the new app take the change the next time they open it. The website plays it right away.
Sounds in the library: Jingle, Message ding-ding, Soft bell, Mira voice, Singing bowl, Wind chimes, Harp, Marimba, Calm piano (files `mira-<name>.mp3`).
`sounds.json` stays as a backup for phones that cannot reach the database.

## Repeat unpaid customers (v1.45)
1. SQL Editor → run `mirawellness/sql/mirawellness_repeat_unpaid_update_v1.45_20261212.sql` → `ok = 1`.
2. **Admin → Customers → "Repeat-unpaid rules"** is an ON / OFF switch. It starts **OFF** (closed testing): no pauses, no alerts, blocked numbers not checked. Turn it ON before you go live.
3. The pauses stay as set in Admin → Settings (30 min, 1 h, 1 day). From the 3rd pause on, every admin gets a "⚠️ Repeat unpaid customer" notification.
4. Admin → Customers has a **⚠️ Repeat unpaid** filter. **Block** now also blocks the customer's mobile number (a new account with the same number is blocked); **Unblock** frees the number.


---

## Evening / rush-hour / in-demand charges – v1.46 (app 2.01)

1. Supabase → SQL Editor → run `mirawellness/sql/mirawellness_surge_update_v1.46_20261214.sql` → `ok = 1` (needs v1.45).
2. Merge the PR. Admin → Settings → **⏰ Evening, rush-hour & in-demand charges**: master switch, up to 4 time windows
   (name, from, to, +₱) and the **In demand** switch (one extra amount on every new booking). All OFF by default.
3. Customers see the times grouped Morning / Afternoon / Evening, "+₱" on the buttons, and each charge as its own line in the Booking Summary.
4. The charge is decided by the booking START time (Philippine time), locked at booking, added to the total (GCash/deposit use the total).
   The therapist keeps 100% of it (commission is only on the massage price). The "Any available" request page does not show it before sending.

## Booking emails (v1.56, 2026-12-22)
On every new booking an email goes to the therapist (or the spa), the customer and the admins, besides the app notification.
1. Run `sql/mirawellness_booking_emails_update_v1.56_20261222.sql` (shows ok = 1). Emails now wait in `mb_emails`.
2. resend.com: make a free account, add the domain `mirawellnessph.com`, put the DNS records it shows into Cloudflare, wait for "Verified". Create an API key (sending access).
3. Supabase → Edge Functions → Secrets: add `RESEND_API_KEY` (the owner types it). Optional: `MB_EMAIL_FROM` (default `Mira Wellness <bookings@mirawellnessph.com>`).
4. Supabase → Edge Functions → Deploy a new function → name `mb-email` → paste `supabase/functions/mb-email/index.ts` → Deploy. Keep "Verify JWT" ON.
5. Supabase → Database → Webhooks → Create: name `mb_email`, table `mb_emails`, event **Insert**, type Supabase Edge Functions → `mb-email`, turn on "Add auth header with service key".
Turn the emails off: `update mb_settings set value = '0' where key = 'booking_emails';`. Check them: `select id, kind, to_email, status, error from mb_emails order by id desc limit 20;`
