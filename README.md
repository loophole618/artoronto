# ARToronto

Public AR art on the street in Toronto. This repo holds the prototype phone app for the Yonge Spine piece (a beating sphere that several people see in the same place, walk inside, and drive with their combined movement), heading toward Nuit Blanche 2027.

The design notes live in the artwork's own repo (`art-studio/installations/ar/`). This repo is code only.

## What's here

| Path | What |
|---|---|
| `ios/` | Native iPhone app (Swift + RealityKit). At launch you pick a scale. **CITY**: lots, zoning and heights within 100 m, live from the city's public ArcGIS layers, for **Toronto** (lots, zoning, height overlay) or **Kitchener** (OnPoint parcel fabric with zone and by-law; RES-1 to RES-5 heights from By-law 2019-051 Table 7-2, with the Appendix C / D cautions on the card), picked by where the phone is; the lot you point the phone at lights up as its zoning height box. **🏠 FIT** test-fits a building (Skyewriter's Downtown fourplex, USDZ) on that lot: street wall a slider's setback behind the front edge, colours from a palette the studio serves live. **PET**: Firepearl. **ART** has two modes. **STREET**: a site overlay placed by location (SITE file, NUDGE), the chakra caterpillar (GO / STOP), a figure that follows your path, the beating heart. **BODY**: a figure copies the person in front of the camera. A glTF character can dress the figure. LOOK / LIVE send the view to the studio over Wi-Fi. |
| `ios/project.yml` | XcodeGen spec. The Xcode project is generated in CI, never committed. |
| `world.json` | Shared world description (sphere locations, colour, pulse) for every client. Locations are placeholders. |
| `tools/` | `look_server.py` (studio receiver for LOOK / LIVE; also serves the FIT model and palette from `field-tests/fit/`) and `look_wait.py`. `install_build.ps1`: newest green build of a branch → Downloads → installed through Sideloadly over Wi-Fi (or USB), no dragging. `fit_palette.py`: stage a USDZ for FIT and write its editable palette (needs `usd-core`). `phone_photos.py`: newest photos off the phone over Wi-Fi into `field-tests/` (never pushed), HEIC also as JPG. |
| `.github/workflows/ios-build.yml` | Builds an **unsigned** `.ipa` on a GitHub-hosted Mac (free for public repos). |

Planned: `web/` (GPS probe for iPhone Safari), `server/` (shared room so phones see the same beat).

## Getting the app onto an iPhone (free Apple ID, no Mac)

The cloud build makes an unsigned app. You sign and install it from Windows with [Sideloadly](https://sideloadly.io) and a free Apple ID. Apple's free-account limits: the install stops opening after **7 days** (re-run Sideloadly), and **3** such apps per phone at a time.

**One-time setup**

1. Install **iTunes** and **iCloud** from apple.com (not the Microsoft Store). Sideloadly needs them to talk to the phone.
2. Install Sideloadly.
3. Use a **spare Apple ID**, not your main one. Sideloadly is closed-source and asks for the real password.

**Each build**

1. Open the repo's **Actions** tab, then the latest green **iOS build** run. Download the artifact under *Artifacts*. It's a `.zip` holding the `.ipa`, so unzip it.
2. Plug the iPhone into the PC by USB, unlock it, and tap *Trust* if asked.
3. In Sideloadly, pick the iPhone, drag in the `.ipa`, enter the spare Apple ID, and press **Start**.
4. On the first install only:
   - Settings → Privacy & Security → **Developer Mode** → on. The phone restarts.
   - Settings → General → **VPN & Device Management** → trust the Apple ID.
5. Open **ARToronto**. The box at the bottom shows the build number, so you can tell which build is installed.

A new build starts on every push that touches `ios/`. Start one by hand from Actions → *iOS build* → **Run workflow**.

## When to pay Apple $99

Pay once other people need the app without plugging into your PC (TestFlight install links), or once 7-day installs get in the way. The cloud build stays the same. Only the signing step changes.
