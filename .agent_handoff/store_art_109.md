# echomic store art: app icon and store screenshot artwork (card c-962)

Make image files only. No app code, no store upload, no version change. Main bot composes the
screenshots (phone frame, real app captures, Korean captions) by script and uploads them.

## Look
Match the 1.0.9 app: near-black background (#0E0B14), glossy studio microphone with violet to
pink neon light and smoke. References in the repo:
- `assets/images/mockup_109/3.0x/hero_mic.webp` (the microphone on the home screen; same mic, please)
- `assets/screenshots/raw/play/*.png` (current app screens)
- `assets/icon/icon_1024.png`, `assets/screenshots/ios69_*.png`, `assets/play/feature_1024x500.png` (old, plain, being replaced)

Rules for every file: no text, letters, numbers, logos, brand marks, real people or watermarks.
Original art, not a copy of another app's icon.

## 1. App icon, three candidates (a, b, c)
Must read at 48 px: one big microphone, strong silhouette, echo or sound-wave hint, few details.
The three should differ clearly in composition, not only in colour.
For each candidate, under `assets/icon/src/`:
- `icon_{a,b,c}_full.png` 1024x1024, opaque, square corners, artwork to the edges (stores round it)
- `icon_{a,b,c}_fg.png` 1024x1024, transparent, microphone and glow only, everything important
  inside the central circle of 620 px diameter (Android adaptive icon crops the rest)
- `icon_{a,b,c}_bg.png` 1024x1024, opaque background only
Also `assets/icon/src/preview.png`: the three at 512, 96 and 48 px, on a light and a dark ground.

## 2. Store screenshot artwork, under `assets/screenshots/art/`
Portrait backgrounds, 1320x2868, opaque. A phone will cover the middle (about x 130 to 1190,
y 640 to the bottom), so keep the interest at the edges and around the phone's top. Keep the top
22% calm and dark enough for large white text.
- `bg_1_echo.png`: singing with echo, sound rings spreading
- `bg_2_record.png`: recording, warm red and pink light, waveform ribbon
- `bg_3_autotune.png`: autotune, teal (#2EE6D6) light mixed with violet, a smooth pitch curve
- `bg_4_library.png`: recordings kept on the phone, calm violet
- `bg_5_styles.png`: echo styles (karaoke room, concert hall, cave), stage light depth
The five must look like one set when placed side by side.
- `mic_large.png`: the hero microphone, transparent, long side at least 2000 px, clean edges

## 3. Play feature graphic background
- `assets/play/feature_bg.png` 1024x500 opaque: microphone on the right third, left 60% calm for text

## Done when
Sizes and alpha are checked by script, files are looked at once at full size (no garbled marks, no
halo on the transparent edges), committed by path and pushed to main. Reply with the commit and
which icon candidate you would choose and why, in one or two lines.
