---
name: pasuyobuddy-ads
description: Use when making PasuyoBuddy marketing material - ad videos (Reels/TikTok), Facebook covers or posts, rider recruitment ads, captions, page bio, or editing logos onto photos - or when checking ad copy for what PasuyoBuddy may claim (coverage area, app download, services).
---

# PasuyoBuddy ads

PasuyoBuddy is an on-demand delivery service. Ads are built from code in `ads/` (HTML animated frame by frame, rendered to MP4 with Playwright + ffmpeg), using the real app screens and brand images in the repo, so they contain no AI-generated people.

## Facts every ad must match (the owner corrected these)

| Topic | Say | Never say |
|---|---|---|
| Coverage | **Metro Manila (NCR)** only - "Buong Metro Manila (NCR)" | "Luzon", "Anywhere", "Nationwide" (index.html still says Luzon; flag it, don't copy it) |
| App | Customers: **"May app o mag-book online"** / "Get the app or book online" (Android app or browser). Riders **must** use the Rider app. | "Walang app na ida-download", "No app download needed" |
| Services | Padala / Pasuyo Delivery (up to 4 drop-offs per booking), Pabili (rider buys for you), Cash on Delivery (rider collects for online sellers) | Promos, discounts or prices you weren't given |
| Trust | Price shown before booking, live tracking, checked riders (license, OR/CR, NBI clearance), proof of delivery photo, chat/call rider, ratings | "Fastest", "cheapest", "#1" |
| Vehicles | Motorcycle, car (sedan/SUV/MPV), pickup, cargo van (L300), FB van, aluminum van/truck | |
| Riders | Paid per job, go online anytime, jobs near you (even next job near drop-off), wallet + cash-out + job history | Earnings promises (₱ per day/month) |
| Links | `pasuyobuddy.com` (customers), `pasuyobuddy.com/download.html` (Rider app) | |

Language: **Taglish and English** versions. Default format for new videos is **9:16 mobile only** (owner said one format is enough unless asked); 1:1 and 16:9 on request.

## Brand kit

- Colors: red `#D7141A`, dark red `#B10E13`, yellow `#FFC629`, ink `#15171C`, logo cream `#FFF7E0` (use it behind the logo so its square background disappears)
- Font: Inter (Black for headlines) + Noto Color Emoji
- Logo `icon-512.png`; Rider app icon `rider-icon-512.png`
- Real app screens (780×1688): `customer_high_demand_preview_1.png` (vehicle + price picker), `customer_favorite_riders_preview.png`, `nx1.png` (rider job offer, "You keep ₱74.56"), `nx2.png` (rider cash to collect), `tu_rider.png` (rider wallet)
- Transparent vehicle cutouts in `ads/`: `pb-motorcycle.png` (side view, front tyre rebuilt), `pb-sedan.png`, `pb-van.png`, `pb-truck.png`, `pb-moto-top.png` (top view for maps; faces right at 0°, rotate with the route heading)
- More vehicle pictures are embedded in `app.html` (`"motorcycle": "<img src=\"data:image/webp;base64,...`) - extract with Python, then `python3 ads/cutout.py in.png out.png`

## Tools in `ads/`

| File | Makes |
|---|---|
| `pasuyobuddy-ad.html` | 20 s customer ad, 6 scenes, `?w=&h=&lang=tl|en` (9:16, 1:1, 16:9 layouts) |
| `rider-ad.html` | 20 s rider recruitment ad (9:16) |
| `fb-cover.html` | Facebook page cover 1640×624 (`?lang=`) |
| `make_music.py` | Original royalty-free 120 BPM track with whooshes on scene cuts |
| `render.js` | Renders any ad page to MP4 |
| `replace_logo.py` | Erases a wrong logo on a photo and prints the real one (fabric shading, defocus) |
| `cutout.py` | White-background vehicle picture → transparent PNG |

Ad pages expose `window.renderAt(seconds)` and `window.DURATION`; scene cuts sit on the 0.5 s beat (2.5, 5, 9, 13, 16.5) so they match the music.

## Render a video

```bash
cd /home/user/pasuyobuddy.github.io            # repo root: pages load ../icon-512.png etc.
python3 -m http.server 8766 --bind 127.0.0.1 >/dev/null 2>&1 &
S=<scratchpad>/ads; mkdir -p $S
python3 ads/make_music.py $S/music.wav 20       # once
cd ads && FRAMES_DIR=$S node render.js rider-ad.html 1080 1920 tl $S/music.wav $S/Rider_Taglish.mp4
pkill -f "http.server 8766"
```
600 frames ≈ 50 s per video. `render.js` hard-codes port 8766 in its URL.

Before rendering all versions, screenshot key times (`renderAt(t)` + `page.screenshot`) and look at them: text wrapping mid-word ("mag-/accept"), an emoji alone on a line, and content cut off in square formats are the usual problems. After rendering, extract a few frames with `ffmpeg -ss <t> -i video.mp4 -frames:v 1` and check them too.

## Facebook cover rules

1640×624 (render at deviceScaleFactor 2). Mobile shows only x **265–1375**: keep all text inside. Desktop: profile picture covers the bottom-left, keep it empty. Check with a guide overlay before sending.

## AI-content label

The logo and vehicle pictures were made with an AI image tool, so Facebook may label posts "AI info". Never strip AI metadata or try to dodge detection: say it plainly, note it doesn't block posting, and suggest real rider photos when the owner wants no label. Realistic people in motion (talking riders, cinematic footage) can't be generated here: point to image-to-video tools (Veo, Kling, Runway) and offer to edit the clips they return.

## Captions

Ready-to-post captions (customer, online sellers, rider recruitment, page bio) are in [captions.md](captions.md). Put `pasuyobuddy.com` in the first two lines.

## Common mistakes

- Copying "Luzon" or "No app download needed" from `index.html` (both outdated for ads)
- A cartoon 🏍️ emoji where the owner wants the real PB motorcycle cutout
- Logo pasted on top of a person in a photo (it must sit behind them on the bag); slanted logo text (logo is drawn rising ~11°, rotate about -11° to level it)
- Rendering 6 formats when the owner asked for mobile only
