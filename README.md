# L23D

An iPhone app that scans objects and people into textured 3D models you can use in games and 3D editors (Blender, Unity, Godot, Unreal).

**Status:** v0.19.0. All v1 features are built (three scan modes, on-phone building, game export), plus **HQ mode**: build Medium/Full/Raw/Ultra detail models on your Mac over Wi-Fi, and a photoreal Blender scene for each one. **Nothing that uses the camera has been tested on a real iPhone yet** — v1.0.0 will be tagged after that test. See "What works now" below.

## HQ mode (build on your Mac)

On iPhone, Apple only allows "reduced" detail. A Mac can build **Medium**, **Full**, **Raw**, or **Ultra** detail from the same photos.

**Ultra** is made for photoreal Blender renders: a dense mesh, 8K lossless (PNG) textures, and a **displacement map** for real surface relief. The Blender scene wires the displacement in for you (tune it with the **L23D Relief** node in the material).

1. Open **L23D HQ** from Applications (`Tools/install_mac_app.sh` installs or updates it; or run the **L23D HQ** scheme in Xcode). Allow incoming network connections if macOS asks.
2. The L23D HQ window shows an **8-digit pairing code**. You only need it once per iPhone.
3. On the iPhone, open a finished scan → **•••** → **Build HQ on Mac…**. Pick your Mac, type the code (first time only), pick a detail level, and tap **Send**.
4. The photos go over your Wi-Fi, the Mac builds, and the HQ model comes back by itself. The viewer, AR, share, and export then use the HQ model. **••• → Use Phone Model** switches back.

**Privacy:** photos and models are encrypted between the iPhone and the Mac (TLS with a key made at pairing, and fresh keys for every connection). The code is never sent, works once, and changes after every try. After 5 wrong codes the Mac pauses pairing for 5 minutes (press **New Code** to reset). **Unpair All** makes every iPhone pair again. Update both apps together: older versions can't connect to v0.11.

Only devices on the same network can reach the Mac (no peer-to-peer Wi-Fi). It shows up as “L23D HQ” plus four letters or numbers, not as your Mac's name. **After updating to v0.16, pair your iPhone once more**, because that name changed.

**Photos are deleted from the Mac after 7 days.** Pick *Right after building*, *After 7 days* or *Never* at the bottom of the window. This only touches L23D HQ's own copies in its jobs folder. Models and Blender scenes stay.

Both devices must be on the same Wi-Fi. If the connection drops after the photos are sent, the Mac keeps building: open **Build HQ on Mac…** again and tap **Get Finished Model**. You can switch apps while it works, but iOS may pause it, so keeping L23D open is safest. Builds run one at a time on the Mac. Finished jobs are in `~/Library/Application Support/L23D HQ/Jobs` (the window's **Show Jobs Folder** button).

## Blender (photoreal)

With Blender installed on the Mac, **L23D HQ makes a ready-to-render `.blend` for every model**: Cycles on the GPU, every texture map wired correctly, built-in HDRI lighting with a soft key light, a studio floor that catches shadows, a framed camera, and packed textures, plus a preview render. Click **Open in Blender** in the HQ window. **Build from Photos Folder…** builds from any camera's photos.

**Baked-in light is removed.** A scan's colors include the shadows of the room it was scanned in, so it would be lit twice in Blender. The script works out how the room lit the subject and divides that out (about 20 to 30 seconds more per model). Your color texture isn't changed: the **L23D De-light** value in the material goes from 0 (as scanned) to 1 (fully removed). Sharp shadows and shiny highlights are only partly removed, so soft, even light is still best when scanning. Turn it off with `--delight 0`.

**Exports get it too.** L23D HQ stores the light it found inside the model (`l23d_light.png` in the .usdz). When you export that model as GLB, OBJ or USDZ on the iPhone, **Remove room lighting** (on by default) divides it out of the color texture. The saved scan keeps its original colors. It needs a model built on a Mac that has Blender; models built on the iPhone don't have the light map. The iPhone gets its model after the Blender step, so it waits a little longer.

**Big models come to the iPhone as a lighter copy.** When a model has textures over 4K (Ultra, and some Raw models), the iPhone gets the same shape with 4K textures, so it can be viewed and exported without running out of memory. When a Raw model has over 500,000 triangles or several color textures, the iPhone gets a Full version built from the same photos instead. The full model and its Blender scene stay on the Mac (**Show in Finder** in the HQ window). For final Blender renders, use the scene on the Mac.

**Blender kit export (from the iPhone):** a .zip with `model.glb` and `l23d_scene.py`. Drop the .zip onto the **L23D HQ** window (or use **Make Scene from Model…**): it builds the same photoreal `scene.blend`. This also works with any .usdz or .glb. L23D HQ only takes the model from a kit and runs its own script. Without L23D HQ, use the command below. `l23d_scene.py` is a program, so only run it from a kit you made yourself.

Manual use: `blender -b --factory-startup --python Blender/l23d_scene.py -- --model model.usdz --out scene.blend --render preview.png`
Command line HQ build: `L23DHQ.app/Contents/MacOS/L23DHQ --build <photos-folder> --detail full`
Command line scene from a model or kit: `L23DHQ.app/Contents/MacOS/L23DHQ --scene <file>`
Lighting-removal test (objects with known colors): `blender -b --factory-startup --python Tools/delight_benchmark.py -- --out <folder>`
Dev test photos: `Tools/synthetic_capture.py` renders a fake walk-around in Blender.

## What you need

- A Mac with **Xcode 27.2** or newer
- An **iPhone with LiDAR** (iPhone 12 Pro or newer *Pro* model) on **iOS 26** or newer
- A free or paid Apple developer account (to install on your phone)

The Simulator can run the library, viewer and export screens, but **it cannot scan**. Scanning needs the real camera and LiDAR.

## Run it on your iPhone

1. Open `L23D.xcodeproj` in Xcode.
2. Click the **L23D** project → **L23D** target → **Signing & Capabilities**.
3. Pick your **Team**. If Xcode says the bundle ID is taken, change `com.marcshawco.L23D` to something unique.
4. Plug in your iPhone, pick it at the top of Xcode, and press **Run** (⌘R).
5. On the phone, you may need to trust the developer: **Settings → General → VPN & Device Management**.

## Build and test from the command line

```bash
xcodebuild test -project L23D.xcodeproj -scheme L23D -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

```bash
xcodebuild build -project L23D.xcodeproj -scheme L23D -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

## What works now

- **Object scanning** with Apple's guided capture: point at the object, fit the box, walk around it. After each lap you can flip the object, scan from another height, or finish.
- **Person scanning (helper mode):** the person stands still; a helper aims at their chest, taps Start, and walks around them. Photos are taken automatically when the phone reaches a new spot and is steady and sharp. A 3-ring map shows what's covered (inner = low, middle = chest height, outer = high). Each photo gets a person cutout (Apple Vision + LiDAR depth) so the room is ignored.
- **Person scanning (spin chair, solo):** put the phone on a tripod at chest height, 1–1.5 m from a swivel chair. Tap Start, sit down during the 5-second countdown, and turn slowly when the voice says so (20, 30 or 45 s per turn). A photo with LiDAR depth is taken every 0.4 s. Optional second spin with the phone raised to catch the top of the head.
- **Scan check (early warnings):** problems show up while you can still fix them.
  - **Poor light:** a warning before you start (person modes) and while scanning (objects).
  - **Missed angles:** tap Finish and the app says which side has no photos ("the far side from where you started"), or that the low or high lap is missing.
  - **Blur:** blurry photos are counted. In helper mode, a blurry spot is photographed again by itself.
  - Also: very plain or shiny surfaces, pure-white areas, too few photos.
  - You choose **Keep Scanning** or **Finish Anyway**. With no warnings, it just finishes. After a chair spin the voice tells you to check the phone. The result stays on the scan's page.
  - **Full turn (chair spin):** the photos are compared with the first one to see if you really came back around. Stopping a quarter turn or more short gives a warning; the last 30° don't matter. It was tuned on computer-made people, so it may be wrong at times; the voice tells you, and you can ignore it.
- **On-phone model building** with a progress bar, time left, cancel, and retry. Building keeps going if you switch apps (iOS shows its progress). If iOS stops it, or the app closes, tap **Build Model** to pick up where it left off.
- **Heat and storage warnings:** the app warns when your iPhone is hot or low on space, and blocks new scans when it's too hot.
- **Missing-parts warning:** a model whose photos didn't all fit together says so.
- **Library repair:** if the scan list gets damaged, the app offers to rebuild it from the saved photos and models.
- **Delete Photos, Keep Model:** frees space once you're happy with a model.
- **Scanning Tips** screen (••• menu, or Tips on the New Scan sheet).
- **Scan library** with thumbnails, live build progress, rename, rebuild, and delete
- **3D viewer:** drag to spin, pinch to zoom. Shows real size (cm), triangle count, photo count, and storage used.
- **View in AR** (AR Quick Look) and **Share USDZ**
- **Export for games & 3D apps:** **Blender** (kit, default), **Unreal**, GLB, OBJ (.zip), or USDZ. Blender and Unreal are presets: they pick the best settings and list the steps to follow. Options:
  - **Origin point:** bottom center (sits on the ground), center, or as scanned
  - **Units** (OBJ only): meters or centimeters
  - **Detail:** full, high (50%), low (25%) or very low (10%) triangles — for game LODs
  - **Max texture size:** original, 4096, 2048, 1024 or 512 px
  - Share the file with AirDrop, Files, or any app
- **Device check:** tells you if this phone can scan
- **Debug builds only:** ••• menu → **Add Sample Model** makes a test box, so you can try the viewer in the Simulator

### Using exports

| App | Best format | How |
|---|---|---|
| Blender | Blender | Drop the .zip onto L23D HQ (or use GLB: File → Import → glTF 2.0) |
| Unity | GLB | Add the free *glTFast* package, then drag the .glb into Assets |
| Godot | GLB | Drag the .glb into the FileSystem panel |
| Unreal 5 | Unreal | Drag the .glb into the Content Browser, turn on **Build Nanite**, keep **Recompute Normals** off |
| Anything else | OBJ | Unzip, then import `model.obj` (textures are in `textures/`) |

The Unreal file keeps all triangles, uses Epic's names (`SM_`, `M_`, `T_…_BaseColor`, `_Normal`, `_ORM`), and packs occlusion, roughness and metallic into one texture. It hasn't been tried in Unreal itself yet. If dents look like bumps there, turn on **Flip Green Channel** in the `_Normal` texture.

Models are in meters with Y pointing up. GLB files pass the Khronos glTF validator.

### Tips for good person scans

- The person should stand very still, arms slightly away from the body, eyes on one spot.
- Plain, tight-ish clothes scan better than shiny or very loose ones. Hair is hard.
- Even light, no strong shadows. Walk slowly — the app skips blurry photos.
- Go all the way around 3 times: chest height, low (crouch), and high (phone above head).
- Spin chair: turn your feet, not your upper body. Keep your head facing the same way as your chest. Turn up the volume so you hear the cues.

### Tips for good object scans

- Use even, bright light. Avoid harsh shadows.
- Put the object on a plain surface with space all around it.
- Walk slowly. Do 3 laps (low, middle, high), or flip the object to capture its bottom.
- Shiny, see-through, or very thin objects scan poorly.

## Planned

| Version | Feature |
|---|---|
| ~~0.2.0~~ | ~~Object scanning, on-phone model building, 3D viewer, AR view~~ (done) |
| ~~0.3.0~~ | ~~Export for games/3D apps: GLB, OBJ, USDZ, with pivot, units and texture size options~~ (done) |
| ~~0.4.0~~ | ~~Person scan: a helper walks around a still person~~ (done) |
| ~~0.5.0~~ | ~~Person scan: spin chair + tripod (solo)~~ (done) |
| ~~0.6.0~~ | ~~Polish: background building, heat/storage warnings, low-poly export, tips~~ (done) |
| 1.0.0 | After a full on-device test of all three modes |
| ~~0.7.0~~ | ~~HQ mode: build higher-detail models on a Mac~~ (done) |
| ~~0.8.0–0.9.0~~ | ~~Photoreal Blender scene, Blender kit export~~ (done) |
| ~~0.10.0~~ | ~~Ultra detail (8K + displacement), fetch a model after a dropped connection~~ (done) |
| ~~0.13.0~~ | ~~Early warnings: blur, missed angles, poor light~~ (done) |
| ~~0.14.0~~ | ~~Room lighting removed from GLB, OBJ and USDZ exports~~ (done) |
| ~~0.15.0~~ | ~~Lighter copy of Ultra models for the iPhone~~ (done) |
| ~~0.16.0~~ | ~~Privacy and safety fixes: photo cleanup, library repair, no runnable file in the Blender kit~~ (done) |
| ~~0.17.0~~ | ~~Lighter copy of dense Raw models for the iPhone~~ (done) |
| ~~0.18.0~~ | ~~Unreal and Blender export presets~~ (done) |
| ~~0.19.0~~ | ~~Full-turn check for chair spins~~ (done) |

## How it works

- **Capture:** Apple's Object Capture (RealityKit) guides you around an object and saves photos with LiDAR depth.
- **Build:** Apple's `PhotogrammetrySession` turns the photos into a textured model, right on the phone. On iPhone, Apple limits this to its "reduced" detail level. That is good for games. A later HQ mode will use a Mac for more detail.
- **Storage:** scans stay on the phone in the app's own folder. They are not backed up to iCloud because they are large.

## Project layout

```
Config/Version.xcconfig     app version + build number (bump on every change)
Config/Info.plist           extra iPhone Info.plist keys (background build IDs, Bonjour service)
Config/Mac-Info.plist       extra Mac Info.plist keys (Bonjour service)
Shared/                     code used by both apps: scan files, person frames/masks, mesh + zip, HQ protocol + server, build setup
L23DMac/                    L23D HQ Mac app (window + photogrammetry builder)
L23D/HQ                     iPhone side of HQ mode (find Macs, send, receive)
L23D/App                    app entry and root view
L23D/Models                 Scan record, scan modes and status
L23D/Storage                where scan files live on disk
L23D/Library                library grid, scan detail, new-scan picker, about
L23D/Capture/Object         guided object capture (Apple Object Capture)
L23D/Capture/Person         person capture: helper (ARKit) and spin-chair (LiDAR camera + voice) engines, coverage ring, blur check, person masks, frame store
L23D/Capture/Quality        scan check: blur, light and missed-angle checks, report, warning screens
L23D/Reconstruction         on-phone model building, model stats, thumbnails
L23D/Viewer                 3D model viewer
L23D/Export                 mesh format, USDZ reader/writer, GLB + OBJ writers, export screen, zip
L23D/Support                device checks, debug sample model
L23DTests                   unit tests (Swift Testing)
```

Each scan is stored in `Application Support/Scans/<id>/` with `Images/` (photos), `Checkpoint/`, `Model/model.usdz`, `thumbnail.jpg`, `scan-check.json`, and `Exports/`. Person scans also have `Masks/`, `Depth/`, and `frames.json` (camera pose per photo).

The Xcode project uses synchronized folders: new files in `L23D/`, `L23DMac/`, `Shared/` or `L23DTests/` are picked up automatically. Schemes: **L23D** (iPhone) and **L23D HQ** (Mac).
