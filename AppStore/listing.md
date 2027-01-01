# App Store listing

Everything App Store Connect asks for, in the order it asks. Copy follows the app's rules: sentence
case, no em dashes, words that say what happens.

## App information

- Name (30): `Cadence: Lift, Run, Yoga` (plain "Cadence" is almost certainly taken)
- Subtitle (30): `Your week of training, planned`
- Bundle ID: `nz.malin.cadence.fitness`
- SKU: `cadence-ios`
- Primary category: Health & Fitness. Secondary: Sports.
- Content rights: no third-party content needing rights (movement photos are public domain, body
  figures are MIT, both credited in Settings, Credits).
- Age rating: answer None to every content question, No to unrestricted web access, gambling,
  contests, user-generated content and messaging. Result: 4+.

## Pricing and availability

- Price: USD 1.99, base country United States, other territories equalised by Apple.
- Availability: every territory except China mainland, which needs an ICP filing number first.
- Not offered on Mac (Apple silicon) or Vision Pro, iPhone only.

## App privacy

- Privacy policy URL: https://malinmalliyawadu.github.io/cadence-site/privacy.html
- Data collection: **Data not collected.** Training data and Health data leave the device only in a
  file the athlete shares from Settings, or to a server the athlete runs and enters in Settings, Send
  to my server (off by default, no address built in). The developer receives neither, and has no
  access to an athlete's server.
  Forecast coordinates go from the device to Apple Weather, which is Apple's service and not
  collection by the developer.

## Version 1.0

- Support URL: https://malinmalliyawadu.github.io/cadence-site/support.html
- Marketing URL: https://malinmalliyawadu.github.io/cadence-site/
- Copyright: `2026 Malin Malliya Wadu`
- Keywords (100): `workout,planner,strength,gym,lifting,running,hot yoga,training load,RPE,RIR,progressive overload,weather`

### Promotional text (170)

Plans your week of lifting, running and hot yoga around your training load and the forecast, then sets every weight from how hard the last set felt.

### Description

Cadence plans your training week so you do not have to.

Tell it how many times you lift, run and do hot yoga. It sizes the week to what your body is ready for, then searches every way to arrange the days and picks the best one: legs away from hard runs, a rest day, runs on the mild dry days, yoga on the wet ones.

EVERY LIFT, WRITTEN FOR YOU
Four sessions a week on an upper and lower split, each with a focus that rotates: chest, back, shoulders, arms, quads, posterior chain, glutes. Six movements per session, chosen from the machines, cables and free weights you have, with the ones you already know first. Swap any movement for the closest match in a tap.

WEIGHTS FROM REPS IN RESERVE
On the last set of each movement, say how many more reps you had left. Cadence estimates your one-rep max from that and sets next time's weight to land right where it should. No fixed jumps, no guessing. If you stall for three sessions, it deloads.

ONE MEASURE OF LOAD
Lifting, running and yoga all count on the same scale, effort times minutes, so a long run trades fairly against a leg day. Readiness comes from your acute and chronic load, and the week shrinks when you are carrying too much.

RUNS THAT FIT
Run lengths flex to fill the week's budget. Target paces come from your recent best run and heart-rate zones from your resting and maximum rate.

WORKS WITH APPLE HEALTH
Runs and classes recorded on Apple Watch log themselves, with your Workout Effort Score. Finished strength sessions save to Health and count toward your rings.

PRIVATE BY DESIGN
No account, no tracking, no analytics. Your training stays on your iPhone unless you choose to share it. If you run a server of your own, Cadence can send your sessions, plan and exercise settings there, send your recovery too, and let Claude suggest changes to your plan through it. Each is off until you turn it on.

### What's new

On a day your recovery or training load lowers your weights, the cut now comes off the weight you had earned, so a low day never asks for more.

If you run a server of your own, Cadence can now work with it. Each part is off until you turn it on, in Settings, Send to my server.

- Send each finished session to your server as you train, with your whole history the first time.
- Send your plan and exercise settings too, with why each target was set and a preview of the next two weeks.
- Let Claude change sessions you haven't started. Each one says what changed and why, and one tap undoes it.
- Send your recovery, with the averages behind it.

### App Review notes

Cadence works without an account. Tap "Plan my week" on the Home tab to generate a week, then open
the session at the top and log sets. Apple Health is optional: connect it in Settings (sliders button on
Home), Apple Health. On a device with no workouts in Health the planner still runs from defaults.
The forecast uses Apple Weather; the location defaults to Wellington, New Zealand until "Use my
location" is tapped in Settings.
Settings, Send to my server is optional and off by default. It is for people who run their own server:
they enter its https address and key, and Cadence sends their finished sessions there, including heart
rate and active energy read from Apple Health, with their plan and exercise settings, as the screen says
before it is turned on. Two more switches, each off until turned on, send the latest recovery level with the heart
rate variability, resting heart rate and sleep averages from Apple Health behind it, and let edits to the plan come
back from that server. No address is built in, and the developer receives nothing. The background fetch mode retries those sends.

## Screenshots

`AppStore/screenshots/`, 6.9-inch (1320 x 2868, JPEG with no alpha, which App Store Connect requires), in
upload order: Home with today's lift, a chest session mid-log with the rest timer, the week, the Change sheet, and
Bulgarian Split Squat's trend. Taken on the iPhone 18 Pro Max simulator, status bar overridden to 9:41, seeded
with a synthetic eight-week export (four lifts, an easy run and a long run a week, one deload week).
