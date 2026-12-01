# AlarmFree on Google Play: what goes where

Everything Play Console asks for, ready to paste. Package name: `com.fidderr.alarmfree`.

## Store listing (Grow users → Store presence → Main store listing)

| Field | Where it is |
|---|---|
| App name, short and full description | `listing/<language>.md`, one file per language: en-US, nl-NL, es-ES, fr-FR, de-DE, it-IT, pt-BR, sv-SE, da-DK, no-NO, fi-FI, tr-TR, id. Add the other twelve as translations under *Manage translations → Add your own translations*. |
| App icon (512 × 512) | `graphics/icon-512.png` |
| Feature graphic (1024 × 500) | `graphics/feature-graphic-<language>.png`, one per language |
| Phone screenshots (1080 × 1920) | `screenshots/<language>/`, eight per language, numbered in the order to upload |
| Graphics and screenshots of the eight newer languages | Not made yet (it, pt, sv, da, nb, fi, tr, id): until then Play shows the English ones for them |
| Privacy policy | https://fidderr.github.io/Alarmfree/privacy.html (from `docs/` on `main`, served by GitHub Pages) |
| Category | Tools (or Lifestyle) |
| Tags | Alarm clock, Productivity |

"What's new" goes into the production release itself, from the same files.

To make them again after the app changes: build the debug APK, then
`bash devtest/store_shots.sh` (screenshots, all languages, about 8 minutes on the af36 emulator) and
`python store/make_graphics.py` (feature graphics) and `python store/make_captions.py` (the screenshots with a caption each, in `screenshots/<language>/captioned/`: upload those).

## App content (Policy and programs → App content)

| Section | Answer |
|---|---|
| Privacy policy | the URL above |
| Ads | No, the app has no ads |
| App access | All functionality is available without special access (no login) |
| Content rating | Category *Utility, Productivity, Communication or Other*; no to every question about violence, sexuality, language, drugs, gambling, user interaction, sharing location and digital purchases. Expected: Everyone / PEGI 3 |
| Target audience | 13 and older (13-15, 16-17, 18+). Not under 13: that brings in the Families policy for nothing |
| News app | No |
| Data safety | **No** to "Does your app collect or share any of the required user data types?". Nothing leaves the phone: alarms, history, sounds and photos stay in the app's storage, the scanner (ZXing) and step counter work on the phone, there is no network code. A bug report leaves the phone only when the user presses send in their own email app (the app transmits nothing itself), see `production-access-answers.md`, section Data safety. With "No", Play skips the rest of the form |
| Government app, financial features, health | No |
| Exact alarm | Yes, core functionality: Alarm clock |
| Full-screen intent | Yes, core functionality: Alarm clock; pre-grant at install: Yes |

### Foreground service (system exempted)

Since 0.7.3 the ring service is declared `systemExempted`, the type Android names for apps that hold `SCHEDULE_EXACT_ALARM` or `USE_EXACT_ALARM` and use a foreground service to continue alarms (permission `FOREGROUND_SERVICE_SYSTEM_EXEMPTED`). The media playback declaration of 0.7.1 and earlier was rejected on 2026-12-01: Play reads media playback as playback the user starts. Pick the entry the form offers for this permission (system exempted / alarm); if the form has no such entry, choose the closest alarm option and use the answers below.

| Question | Answer |
|---|---|
| Foreground service type | System exempted (an alarm clock's service; the app holds `USE_EXACT_ALARM`) |
| What the task does | Keeps an alarm ringing in the background. When the alarm time the user set arrives, the service plays the alarm sound and vibration and shows the ongoing alarm notification, from that moment until the user stops it by completing the alarm's challenges or it reaches its ring limit. |
| What the user sees | The alarm screen over the lock screen and an ongoing notification for the ringing alarm. |
| Impact if the system delays or stops it | The alarm would not ring, or would stop ringing, at the time the user set: the user oversleeps. |
| Video | Upload `release/AlarmFree-foreground-service.mp4` (made by `devtest/store_video.sh`, captions say system exempted) to YouTube as *Unlisted* and paste the link. |

"What did you do to fix this issue?" (under 1000 characters):

> The ringing alarm's foreground service was declared as Media Playback, which does not fit: the user does not start playback, the alarm rings by itself at the time they set. We changed the foreground service type to System Exempted, the type Android documents for apps that hold the exact alarm permission (USE_EXACT_ALARM) and use a foreground service to continue alarms in the background, and replaced the FOREGROUND_SERVICE_MEDIA_PLAYBACK permission with FOREGROUND_SERVICE_SYSTEM_EXEMPTED. The new bundle (version 0.7.3, versionCode 12603) no longer contains the media playback permission or type; the app's only foreground service is the alarm's. We updated the declaration in App content and the declaration video, which shows an alarm the user set ringing over the lock screen from this service and stopping when they solve the challenge.

### Other permissions reviewers may ask about

| Permission | Why |
|---|---|
| `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` | Optional, asked from the Reliability screen when a battery saver can stop an alarm overnight: the core function of an alarm clock. |
| `SYSTEM_ALERT_WINDOW` | Optional, brings the alarm screen up while the phone is in use. |
| `ACTIVITY_RECOGNITION` | Only for the Steps challenge, when the user adds it. |
| `CAMERA` | Only for the Scan challenge, when the user adds it. |
| `INTERNET` | Not requested: the app has no internet permission. Bug reports go through the user's own email app. |
