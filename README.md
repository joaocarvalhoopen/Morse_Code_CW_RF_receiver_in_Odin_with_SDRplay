# Morse Code CW RF receiver in Odin with SDRplay
Listenning to the world in Morse Code CW Continuos Wave Amateur Radio with a simple wire and a cheap SDR Software Defined Radio.

## Description
A high precision, real time Amateur Radio CW (Morse Code) software defined radio
receiver built from scratch in the **Odin programming language**, styled after
WWII U.S. Army Signal Corps military receivers in green P1-phosphor and olive drab
tones, designed natively for **Full-Screen 4K UHD (3840 x 2160)** monitors.

All signal processing from the 14 bit 6 MSPS SDRplay IQ stream to the final audio
demodulator runs exclusively in **f64** and **complex128** precision with zero
external DSP libraries (pure Odin FFT/IFFT, windowing, polyphase decimators,
FIR/IIR filter bank, Ephraim-Malah MMSE-LSA spectral noise reduction, multi-core
coherent lock in bank, adaptive Morse decoder, and spherical geodesic map). Audio
output uses Odin's bundled `vendor:miniaudio`, and GPU rendering uses Odin's
bundled `vendor:sdl3` and `vendor:stb/truetype`.


## Screen shoots

![./image_1.png](./image_1.png) <br>

![./image_2.png](./image_2.png)


## Key Features

- **SDRplay 6.000 MSPS 14 Bit Direct IQ Mode**
  - Uses the provided `SDRplay_API_Odin_bindings` (API v3.15) for RSPdx-R2, RSPdx,
    RSP1A, RSP1B, RSP2, and RSPduo hardware.
  - Operates at `fs = 6,000,000 Hz` in Zero-IF mode where the RSP ADC runs at its
    full **14 bit resolution**, with zero hardware decimation (`wideBandSignal = 0`,
    `decimation.enable = 0`) so all decimation runs in `f64`/`complex128` via a
    4 stage `> 96 to 106 dB` anti aliasing polyphase Kaiser sinc bank (`6,000,000 / 5 / 5 / 5 = 48,000 Hz`
    exact integer ratio; `22.4x` real time on 1 core, `-189.5 dBc` IQ mirror purity,
    `96.3 dB` full-band SFDR), backed by a 350 ms (`2,097,152`-sample) lock-free SPSC
    ring buffer and live USB `firstSampleNum` drop/gap monitor.
  - Full runtime controls: Antenna A/B/C, Hardware IF Filter (`200k / 300k / 600k / 1.5M / 5.0M`,
    default `600 kHz` to reject strong out of band QRM on noisy bands), RSPdx HDR mode (for LF/MF/160m),
    RF/DAB notches, Hardware `.AGC_50HZ`, Extended RF Gain Reduction (`0..59 dB` via `EXTENDED_MIN_GR`),
    and LNA state (`LNA 0` maximum sensitivity default).
  - Live calibrated antenna power reading (`-dBm`) derived directly from real-time SDRplay
    `GainChange` telemetry (`P_dBm = P_dBFS - curr_gain_db + 6.0`).
  - Built-in **10 Station HF CW Band Simulator** (`-sim` flag or one-click GUI
    toggle, plus automatic graceful fallback if no SDRplay device is attached),
    including Portuguese stations (`CT1POR`, `CS3B`, `CU2DX`) and ultra weak
    sub noise floor DX stations at `-9 dB`, `-14 dB`, and `-16.5 dB` below the
    2.5 kHz noise floor.

- **All World and Portuguese (ANACOM / IARU Region 1) Amateur CW Bands (18 Bands)**
  - `2200m` (135.7 - 137.8 kHz), `630m` (472 - 479 kHz), `160m` (1.810 - 1.838 MHz),
    `80m` (3.500 - 3.570 MHz), `60m PT` (5.3515 - 5.3665 MHz ANACOM WRC-15),
    `40m` (7.000 - 7.040 MHz), `30m` (10.100 - 10.130 MHz), `20m` (14.000 - 14.070 MHz),
    `17m` (18.068 - 18.095 MHz), `15m` (21.000 - 21.070 MHz), `12m` (24.890 - 24.915 MHz),
    `10m` (28.000 - 28.070 MHz), **`10m BCN`** (28.190 - 28.310 MHz, 24/7 Worldwide IBP
    CW Beacons on 28.200 MHz including `CS3B` Madeira, `OH2B`, `4U1UN`, `ZS6DN`),
    `6m` (50.000 - 50.100 MHz), `4m PT` (70.000 - 70.220 MHz Portugal ANACOM special
    allocation), `2m` (144.000 - 144.150 MHz), `70cm` (432.000 - 432.100 MHz), and
    `23cm` (1296.000 - 1296.150 MHz).
  - Sub-band annotations for DX, QRP, QRS, Straight Key, IBP Beacons, PT CW, and EME.

- **Effortless Narrowband CW Tuning and Station Seek**
  - Click anywhere on the Amplitude Spectrum or Waterfall to tune immediately
    (with smart peak snap onto narrowband carriers within +/- 240 Hz).
  - Dedicated **<< SEEK STN LEFT** and **SEEK STN RIGHT >>** controls scanning
    both audible stations and sub noise floor deep integrated carriers.
  - **< TUNE LEFT**, **TUNE RIGHT >**, **ZERO-BEAT**, rotatable WWII Vernier VFO
    main dial, mouse wheel tuning, and selectable steps (`1 Hz` to `5 kHz`).
  - Clickable table of all detected CW stations and sub noise signals across the band.

- **Full CW Band Amplitude Spectrum (`-dBm` Scale) + Aligned Waterfall CRT**
  - 32,768-point `complex128` Blackman-Harris FFT at 240 kSPS (`df = 7.324 Hz/bin`).
  - Calibrated **`-dBm` Scale Rail** (`LEVEL (-dBm)`) with live median noise floor
    badge (`FLR -XXX`), `AUTO Y` dynamic vertical framing for both quiet `-140 dBm` bands
    and high noise urban bands, and live `-dBm` crosshair readout on mouse hover.
  - **High Contrast Timeline Waterfall (`34 ms/row`) with Power Colorbar**:
    75% overlap (`8,192`-sample hop = `34.13 ms/row`, ~29.3 rows/sec) resolves
    individual Morse dits, dahs, inter character gaps, QSB fades, and beacon power
    steps cleanly across a **16.5 second** timeline (`TIME (SEC)` left axis: `-03s`
    to `-15s`). A clean `+4.5 dB` noise gate keeps background noise velvet black-green
    while a `+0..+36 dB` perceptual phosphor power gradient with strong signal CRT
    beam bloom separates weak CW (emerald teal), medium CW (electric lime), strong
    CW (amber gold), and S9+ peaks (incandescent white gold) - paired with a live
    right side **`PWR (-dBm)` Colorbar** legend!

- **Deep Integration Sub Noise Floor CW Detector, Steady Spur Rejector and RFI Comb Cleaner**
  - Selectable radiometer integration windows (`OFF`, `0.5s`, `1s`, `2s`, `5s`,
    `10s`, `30s`, `60s`) with local trimmed noise floor estimation, narrowband peak
    prominence filtering (blocks broadband urban noise ripples), dual mode external
    RFI discrimination (`SPUR REJ` rejects both single steady unmodulated spurs and
    exact periodic USB/SMPS harmonic combs such as 1 kHz / 8 kHz lattices while keeping
    100% of keyed CW intact), plus an optional **`RFI CLN`** display toggle (OFF by
    default so raw spectrum stays 100% honest) to suppress external RFI comb teeth on
    the spectrum & waterfall, and excess power Z score detection:
    ```
    Z[k] = (P_int[k] - mu_noise[k]) / sigma_noise[k]
    ```
  - Reliably detects CW carriers down to `-16.5 dB` to `-20 dB` below the 2.5 kHz
    noise floor and marks them directly on the spectrum with amber lime target
    diamonds and calibrated `-dBm` levels.

- **Complete Narrowband CW Filter Bank (All f64 / complex128)**
  - Bandwidth presets: `25 Hz`, `50 Hz`, `100 Hz`, `150 Hz`, `250 Hz`, `400 Hz`,
    `500 Hz`, `800 Hz`, `1.2 kHz`, `2.4 kHz` plus Passband Tuning (`PBT` shift).
  - 7 Filter Topologies: **Kaiser Windowed-Sinc FIR**, **Gaussian Zero-Ringing FIR**,
    **Butterworth 8th-Order IIR**, **Chebyshev Type I 8th-Order IIR**,
    **Bessel-Thomson 6th-Order IIR**, **Elliptic Steep Notch-Skirt IIR**, and
    **WPM-Adaptive Matched CW Raised-Cosine Filter**.
  - Auxiliary processors: **High-Q Audio Peak Filter (APF)**, **Manual Notch**,
    **Normalized LMS Auto-Notch Filter (ANF)**, **Complex Impulse Noise Blanker (NB)**,
    **STFT Ephraim-Malah MMSE-LSA Spectral Noise Reduction (NR)**, **Precision Linear
    DC Blocker** (`-189.5 dBc` zero mirror purity with hardware SDRplay `IQenable=1`),
    and **Soft-Knee Hang CW AGC**.
  - Live `|H(f)|` filter magnitude response CRT curve.

- **Multi threaded Sub Noise Enhancement Mode (By Ear and Decode)**
  - Automatically spawns up to 16 parallel DSP worker threads across the threads.
  - Stage 1: 151-channel parallel split-window phase-coherent lock-in bank
    (`-150 Hz` to `+150 Hz`, 2 Hz spacing).
  - Stage 2: Open-loop 2.0 second ultra fine coherent zoom estimator (`+/- 0.01 Hz`
    carrier lock!).
  - Stage 3: Linear phase sliding boxcar matched filter + synchronous phase
    projection (`+23 to +26 dB` SNR improvement) driving **Deep Coherent + MMSE**
    and **By Ear Ultra Regen** modes so CW buried far below the noise floor sounds
    clear and musical to the human ear.

- **Automatic Adaptive CW Decoder and Animated WWII Double Paddle Key**
  - Full ITU-R M.1677-1 Morse Code + Portuguese/European extensions + prosigns.
  - Outlier immune median cluster WPM tracking (`5 - 60 WPM`) with symmetric
    de glitching and fade bridging.
  - Spring damper animated brass & olive-drab **Double Paddle Iambic Morse Key**
    (Left paddle = `DIT`, Right paddle = `DAH`) with glowing green/amber contact
    sparks synchronized live with decoded Morse code (and clickable for manual
    sidetone tests!).

- **Tactical WWII World Map and Curved Great Circle Path from Lisbon, Portugal**
  - **Ultra-High-Resolution Natural Earth 1:50m World Contours and National Borders**:
    Embeds **1,060 real coastline rings (21,608 vertices at 0.01 deg / ~1.1 km precision)**
    plus **388 national land borders (3,806 vertices)** directly into the executable
    via `#load("world_geo_50m.bin")` — rendering Portugal, Madeira, the Azores,
    European fjords, Mediterranean islands, Japan, Indonesia, and all world continents
    razor sharp on both normal and 4.6x Big Map views!
  - Automatically plots EVERY decoded station's TX origin via THREE mechanisms:
    1. **Exact Maidenhead Grid Locators** (`[EXACT GRID]`): 4-char and 6-char grids
       (e.g. `FN31`, `PM95`, `JO62qm`, `QF56`, `GG87`, `HM58`, `IM12`) extracted from CW text.
    2. **Async Official Internet Callsign Registry Lookup** (`ONLINE REG` toggle,
       non blocking background thread with 256-entry cache): queries official public
       amateur radio registries (**HamDB** FCC/ISED/Intl, **Callook** FCC ULS, and
       **RadioID** worldwide 250k+ licensed database) plus **OpenStreetMap Nominatim**
       city geocoding to reverse determine the station's exact registered City, Country,
       6-char Maidenhead grid, and coordinates (`[HAMDB REG]`, `[FCC ULS REG]`,
       `[RADIOID REG]`) whenever available online!
    3. **Instant Offline ITU Callsign Prefix and 18-IBP-Beacon Resolver** (`[ITU TX]`):
       over 180 longest prefix ITU/DXCC allocations plus exact coordinates for all 18
       NCDXF/IARU 24/7 beacons (`CS3B`, `OH2B`, `4U1UN`, `ZS6DN`, `LU4AA`, `JA2IGY`, etc.),
       providing immediate plotting even when completely offline.
  - **Nearest City + Country and UTC Time Logging**: Computes exact spherical Haversine
    distance to an embedded 145+ world cities database so every contact displays
    `NEAREST CITY, COUNTRY` (e.g. `TOKYO, JAPAN`, `HELSINKI, FINLAND (IBP)`,
    `FUNCHAL, MADEIRA / PT (IBP)`, `NEW YORK, USA`, `RIO DE JANEIRO, BRAZIL`) alongside
    its exact UTC date/time stamp (`HH:MM:SS UTC`).
  - **Expandable Big Tactical World Map and Complete Contacts Log (`+ BIG MAP & LOG (W)`)**:
    Click **`+ BIG MAP & LOG (W)`** (or press **`W`**) to expand the World Map to a
    giant 2640 x 1320 (4.6x area) tactical display paired with a scrollable 64 contact
    log listing every contact's UTC time, callsign, grid cell, nearest city and country,
    distance/azimuth from Lisbon, frequency, and SNR. Click any contact row to focus
    its geodesic arc and tune straight to its frequency.


## Requirements

- Linux x86_64 (Wayland or X11)
- Odin compiler (tested with `odin version dev-2026-10`)
- System libraries bundled with Odin's vendor packages: `libSDL3.so`, `libminiaudio.so`
- SDRplay API v3.15 (`libsdrplay_api.so` + running `sdrplay_apiService`) for live
  SDRplay RSP hardware reception (optional for `-sim` and `-selftest` modes)


## Build & Run

```bash
# Compile optimized native binary (cw_morse_code_receiver.exe)
make

# Launch Full-Screen 4K with live SDRplay RSP (6.000 MSPS 14-bit IQ)
# (Automatically falls back to HF CW Simulator if no SDRplay is attached)
./cw_morse_code_receiver.exe

# Launch directly in 10-Station HF CW Band Simulator mode
./cw_morse_code_receiver.exe -sim

# Launch windowed (1920x1080, press F11 anytime to toggle 4K Fullscreen)
./cw_morse_code_receiver.exe -windowed -sim

# Start on a specific amateur band or frequency (MHz)
./cw_morse_code_receiver.exe -band 20m
./cw_morse_code_receiver.exe -freq 7.018

# Run complete mathematical & sub-noise DSP self-test suite
make selftest
```


## Keyboard & Mouse Controls

| Input | Action |
|---|---|
| Click Spectrum / Waterfall | Tune directly to frequency (auto-snaps to CW carrier if `SNAP PK` is ON) |
| Drag Spectrum / Waterfall | Smoothly slide tuning across CW band |
| Mouse Wheel (over Spectrum / VFO) | Tune left / right by active step size |
| Drag WWII Main VFO Dial | Smooth rotary vernier tuning (1 full turn = 40 steps) |
| Drag / Scroll 4 WWII Knobs | Adjust AF Volume, BFO Pitch, RF Gain Reduction, Regen Blend |
| Click Left / Right Morse Paddle | Key manual CW sidetone test pulse |
| `Left` / `Right` Arrow | Tune Left / Right (`Shift` = 10x step, `Ctrl` = 1 Hz fine tune) |
| `[` / `]` or `PgUp` / `PgDn` | **Search (Seek) CW Station Left / Right** (includes sub-noise signals) |
| `Z` | **Zero-Beat** — snap dead-center onto coherent lock-in carrier frequency |
| `E` | Cycle Ultra-9 Weak-Signal Enhancement (`OFF` / `COHERENT+MMSE` / `BY-EAR REGEN`) |
| `M` / `+` / `-` | Mute / Volume Up / Volume Down |
| `Space` | Hold manual test key |
| `W` | Toggle **Expanded Big World Map and Complete Contacts Log** (4.6x map size) |
| `F11` | Toggle 4K Fullscreen / Windowed |
| `Esc` | Collapse Big Map (if open); does not exit the receiver |


## Project Structure

```
cw_morse_code_receiver/
  Makefile                                 Build, run, and self test targets
  README.md                                Project overview and user manual
  HOW_IT_ALL_WORKS.md                      Complete mathematical and DSP architecture guide
  SDRplay_API_Odin_bindings/               Existing SDRplay API v3.15 Odin bindings
  cw_morse_code_receiver/                  All receiver Odin source files (13 files)
    main.odin                              Entry point, CLI args, 60 FPS loop
    state.odin                             Shared config, DSP snapshot, constants
    bands.odin                             All 18 World and Portuguese ANACOM CW bands (incl. 10m BCN)
    fft.odin                               From-scratch complex128 FFT/IFFT and windows
    filters.odin                           All 7 CW filters, decimators, APF, ANF, NB, AGC
    weak_signal.odin                       Radiometer, 16-core lock-in, MMSE-LSA, regen
    morse_decoder.odin                     Adaptive 5-60 WPM decoder and Maidenhead parser
    world_map.odin                         1:50m map loader, geodesics, 145+ cities, async online registries
    world_geo_50m.bin                      Embedded 1:50m Natural Earth coastlines (1060 rings) and borders (388)
    sdr_hardware.odin                      SDRplay 6 MSPS 14-bit driver and HF CW simulator
    dsp_pipeline.odin                      Real-time f64/c128 DSP thread, miniaudio and self-test
    gui_render.odin                        WWII green-tone SDL3 renderer and 4K font atlas
    gui_widgets.odin                       Spectrum, waterfall, S-meter, double paddle, world map
    gui_layout.odin                        3840x2160 4K WWII control deck and input handler
```

For full plain-text mathematical derivations of every DSP block, filter, radiometer,
multi-core coherent enhancer, Morse decoder, and spherical geodesic formula, see
[HOW_IT_ALL_WORKS.md](HOW_IT_ALL_WORKS.md).

## License
MIT Open Source License

## Have fun
Best regards, <br>
Joao Carvalho
