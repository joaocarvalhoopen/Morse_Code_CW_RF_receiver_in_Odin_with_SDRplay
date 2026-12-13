# Morse Code CW RF receiver in Odin with SDRplay
Listenning to the world in Morse Code CW Continuos Wave Amateur Radio with a simple wire and a cheap SDR Software Defined Radio.

## Description
A high precision, real time Amateur Radio CW (Morse Code) software defined radio
receiver built from scratch in the **Odin programming language**, styled after
WWII U.S. Army Signal Corps military receivers in green P1-phosphor and olive drab
tones, designed natively for **Full-Screen 4K UHD (3840 x 2160)** monitors.

All signal processing from the 14 bit 6 MSPS SDRplay IQ stream to the final audio
demodulator runs exclusively in **f64** and **complex128** precision with zero
external DSP libraries: pure Odin FFT/IFFT and Periodic-Hann/Blackman-Harris/Kaiser
windowing, high-rejection polyphase decimators, bandwidth-adaptive 7-topology
FIR/IIR CW filter bank, single-sided complex baseband manual & automatic spur
notches, Periodic-Hann COLA Ephraim-Malah MMSE-LSA spectral noise reduction,
multi-core coherent lock-in hint bank, non-causal centered carrier tracker with
cyclostationary rhythm clock and semi-Markov MAP sequence detector, adaptive joint
mark/space Morse decoder, interactive selectable/copyable teleprinter CRT,
spherical geodesic Natural Earth 1:50m world map, and headless live band survey,
band-masked IQ capture, and offline replay tools. Audio output uses Odin's bundled
`vendor:miniaudio`, and GPU rendering uses Odin's bundled `vendor:sdl3` and
`vendor:stb/truetype`.


## Screen shoots

![./image_1.png](./image_1.png) <br>

![./image_2.png](./image_2.png)


## Key Features

- **SDRplay 6.000 MSPS 14-Bit Direct IQ Mode & Discontinuity-Safe Ring Buffer**
  - Uses the provided `SDRplay_API_Odin_bindings` (API v3.15) for RSPdx-R2, RSPdx,
    RSP1A, RSP1B, RSP2, and RSPduo hardware.
  - Operates at `fs = 6,000,000 Hz` in Zero-IF mode where the RSP ADC runs at its
    full **14-bit resolution**, with zero hardware decimation (`wideBandSignal = 0`,
    `decimation.enable = 0`). All decimation runs in `f64` / `complex128` via a
    4-stage steep Kaiser-windowed sinc polyphase bank (`6,000,000 / 5 / 5 / 5 = 48,000 Hz`
    exact integer ratio):
    - Stage 1 (`6 MSPS -> 1.2 MSPS`, `/5`): `55`-tap Kaiser (`fc = 0.092`, `beta = 10.8`, `-108.5 dBc` alias at `-50 kHz`).
    - Stage 2 (`1.2 MSPS -> 240 kSPS`, `/5`): `425`-tap Kaiser (`fc = 0.100`, `beta = 10.5`) — engineered so the widest band (`4m PT`, `+/- 110 kHz`) fits its transition strictly inside `110..130 kHz` with **`0.00005 dB` passband edge ripple**, **`-104.4 dB` worst band-edge alias**, and **`-129.0 dBc` alias at `+170 kHz -> -70 kHz`**.
    - Stage 3 (`240 kSPS -> 48 kSPS`, `/5`): `75`-tap Kaiser (`fc = 0.095`, `beta = 9.5`, `-99.4 dB` alias).
    - Stage 4 (`48 kSPS -> 12 kSPS`, `/4`): `65`-tap Kaiser (`fc = 0.118`, `beta = 9.5`, `-97.7 dB` alias).
    - Full front-end throughput verified at **`12.2x` real-time on 1 core**, **`-189.5 dBc` IQ mirror purity**, and **`108.5 dB` full-band SFDR**.
  - Backed by a **350 ms (`2,097,152`-sample) lock-free SPSC ring buffer** with
    **per-sample stream discontinuity markers (`gap_before`)** for USB `firstSampleNum`
    gaps, hardware `reset` / `rfChanged` / `fsChanged` flags, and buffer overflows —
    guaranteeing no FFT window or decimator ever straddles a gap. Stale ring samples
    are flushed automatically on LO retunes, failed runtime API updates cleanly
    restart the stream and reset DSP state, and device disconnects automatically
    fall back to the built-in simulator.
  - Full runtime controls: Antenna A/B/C, Hardware IF Filter (`200k / 300k / 600k / 1.5M / 5.0M`,
    default `600 kHz` to reject strong out-of-band QRM on noisy bands), RSPdx HDR mode
    (auto-recommended below `2 MHz` for LF/MF/160m), RF/DAB notches, Bias-T,
    Hardware `.AGC_50HZ`, Extended RF Gain Reduction (`0..59 dB` via `EXTENDED_MIN_GR`),
    and LNA state (`LNA 0` maximum sensitivity default).
  - Live calibrated antenna power reading (`-dBm`) derived directly from real-time
    SDRplay `GainChange` telemetry (`P_dBm = P_dBFS - curr_gain_db + 6.0`).
  - Built-in **10-Station HF CW Band Simulator** (`-sim` flag or one-click GUI
    toggle, plus automatic graceful fallback if no SDRplay device is attached or lost),
    including Portuguese stations (`CT1POR`, `CS3B`, `CU2DX`) and ultra-weak
    sub-noise-floor DX stations at `-9.0 dB`, `-14.0 dB`, and `-16.5 dB` below the
    `2.5 kHz` noise floor.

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
  - Automatic **Zero-IF DC notch avoidance** (`set_tune_freq` shifts the LO by `+750 Hz`
    whenever the dial comes within `+/- 100 Hz` of the LO or approaches the usable
    capture edge: `94 kHz` for `200 kHz` IF BW, `111 kHz` otherwise) plus dedicated
    Region 1 telegraphy survey windows (`CW_SURVEY_BANDS`, 16 bands).

- **Effortless Narrowband CW Tuning, Phase-Continuous Fine Tuning & Station Seek**
  - Click or drag anywhere on the Amplitude Spectrum or Waterfall to tune immediately
    (with smart peak snap onto narrowband carriers within `+/- 240 Hz` when `SNAP PK` is ON).
  - **Phase-Continuous Fine Tuning**: Small VFO adjustments within `min(45 Hz, BW / 2)`
    rotate the `Carrier_Tracker` IQ history into the new reference frame in place and
    shift its locked frequency offset — so a `1 Hz` or `10 Hz` tweak never interrupts a
    half-copied callsign. Larger retunes cleanly reset channel delay lines while
    preserving decoded text history and logged World Map contacts.
  - Dedicated **`<< SEEK STN LEFT`** and **`SEEK STN RIGHT >>`** controls scanning
    both audible stations and sub-noise-floor deep-integrated carriers.
  - **`< TUNE LEFT`**, **`TUNE RIGHT >`**, dial-verified **`ZERO-BEAT`** (`Z`),
    rotatable WWII Vernier VFO main dial, mouse wheel tuning, and selectable steps
    (`1 Hz` to `5 kHz`), with full `CW-U` / `CW-L` sideband symmetry across the
    spectrum passband cursor, lock-in bank, zero-beat eye, and complex notches.
  - Clickable table of detected CW stations and sub-noise signals across the band
    (tracks up to 48 stations, displaying 18 at once in a 2-column tray).

- **Full CW Band Amplitude Spectrum (`-dBm` Scale) + Aligned Timeline Waterfall CRT**
  - 32,768-point `complex128` Blackman-Harris FFT at `240 kSPS` (`df = 7.324 Hz/bin`).
  - Calibrated **`-dBm` Scale Rail** (`LEVEL (-dBm)`) with `10 dBm` ticks, live median
    noise floor badge (`FLR -XXX`), `AUTO Y` dynamic 5 dB-quantized vertical framing
    for both quiet `-140 dBm` bands and high-noise urban bands, right-side `ADC (dBFS)`
    ticks, and live `-dBm` crosshair readout on mouse hover.
  - **High-Contrast Timeline Waterfall (`34.1 ms/row`) with Power Colorbar**:
    75% overlap (`8,192`-sample hop = `34.13 ms/row`, ~29.3 rows/sec) resolves
    individual Morse dits, dahs, inter-character gaps, QSB fades, and beacon power
    steps cleanly across a **16.5-second** timeline (`TIME (SEC)` left axis: `-03s`
    to `-15s`). A clean `+4.5 dB` noise gate keeps background noise velvet black-green
    while a `+0..+36 dB` perceptual phosphor power gradient (4 palettes: `P1 PWR`,
    `P7 AMB`, `GOLD`, `Z-HEAT`) with strong-signal CRT beam bloom separates weak CW,
    medium CW, strong CW, and S9+ peaks — paired with a live right-side
    **`PWR (-dBm)` Colorbar** legend.

- **Deep Integration Sub-Noise Radiometer, 3-Rule RFI / Comb Rejector & Auto Detector Spur Notch**
  - Selectable radiometer integration windows (`OFF`, `0.5s`, `1s`, `2s`, `5s`,
    `10s`, `30s`, `60s`) with warm-up normalized exponential weights (`weight_sum`,
    `weight_sq`), overlap-corrected effective frame count (`M_eff = independent / (1 + 0.43 * retain)`),
    and **subsampled 64-guard-bin median local noise floor** (`local_noise_power`,
    excluding `+/- 12` central bins, bias-corrected by `1 - (1 - ln(2)) / M_eff`) per
    12-bin group.
  - Heavy-tail-aware adaptive Z-score threshold (`z_thresh = max(6.0 + 14.0 * sigma_scale, 0.24 / sigma_scale)`),
    exact parabolic log-power sub-bin interpolation, half-open `[lo, hi)` frequency
    validation, and `+/- 12 Hz` Zero-IF DC rejection:
    ```
    Z[k] = (P_int[k] - mu_noise[k]) / sigma_noise[k]
    ```
  - **Three-Rule External RFI Discrimination (`SPUR REJ`)** leaving keyed CW intact:
    1. **Single Steady Birdie**: Rejects narrow peaks with `R = P_int / mu_noise >= 8`
       and keying modulation index below `clamp(1.30 * sqrt(2*R - 1) / R, 0.24, 0.48)`.
    2. **Periodic Arithmetic RFI Comb**: Flags `>= 4` narrow non-CW peaks (`mod_idx < 0.78`)
       falling on an exact arithmetic lattice (`500 Hz <= P <= 40 kHz`, residual `<= 25 Hz`)
       such as USB 2.0 `1 kHz` / `8 kHz` or SMPS harmonics.
    3. **Fractional-kHz Repeated-Offset Voter (`mark_repeated_offsets`)**: Votes on
       measured fractional-kHz residues across the entire analysis span to reject even
       weak, time-varying clock-interference families sharing a constant offset in
       successive kHz — while explicitly protecting common round-kHz CW frequencies
       (`offset < 5 Hz` or `offset > 995 Hz`) and sparse groups.
  - **Clean-Shoulder Neighbor Protection**: If a rejected steady tone lands directly on
    one of the `+/- 6` shoulder bins (`~44 Hz` away) of a real keyed CW signal, the
    prominence test automatically evaluates against the clean side and local noise floor
    so adjacent CW stations are never masked.
  - **Automatic Detector-Path Complex Spur Notch**: When `SPUR REJ` is ON, the DSP
    pipeline places a coherent-primed `5 Hz` single-sided complex notch on the strongest
    flagged steady spur within `+/- 22` FFT bins (`~+/- 161 Hz`) of the dial strictly on
    the detector/lock-in branch (leaving the natural speaker monitor untouched).
  - Optional **`RFI CLN`** display toggle (OFF by default so raw spectrum stays 100% honest)
    suppresses flagged steady/comb RFI bins on the spectrum and waterfall.
  - Reliably detects CW carriers down to `-16.5 dB` below the `2.5 kHz` noise floor
    (`Z = 18.5` at `-16.5 dB`, `Z = 36.1` at `-14.0 dB`, `Z = 93.5` at `-9.0 dB`).

- **Complete Narrowband CW Filter Bank & Single-Sided Complex Manual Notch (All `f64` / `complex128`)**
  - 10 bandwidth presets: `25 Hz`, `50 Hz`, `100 Hz`, `150 Hz`, `250 Hz`, `400 Hz`,
    `500 Hz`, `800 Hz`, `1.2 kHz`, `2.4 kHz` plus Passband Tuning (`PBT` shift).
  - **Bandwidth-Adaptive High-Tap FIR Architecture (`CW_FIR_TAPS = 2881` taps)**:
    Automatically scales FIR tap counts to the active bandwidth so ultra-narrow
    `25 Hz` and `50 Hz` filters stay sharply distinct, with exact `-3.01 dB`
    half-power edge alignment (`0.003 dB` worst error across all 10 presets!) and
    a fixed-capacity circular delay line so WPM updates never disturb history.
  - 7 Filter Topologies: **Kaiser Windowed-Sinc FIR** (`129..2881` taps, `beta = 9.2`),
    **Gaussian Zero-Ringing FIR** (`9..2881` taps), **Butterworth 8th-Order IIR**,
    **Chebyshev Type I 8th-Order IIR**, **Bessel-Thomson 6th-Order IIR**,
    **Elliptic Steep Notch-Skirt IIR**, and **WPM-Adaptive Matched CW Hann Filter**
    (`25..2881` taps respecting the active BW ceiling, `-90.0 dB` skirt at `250 Hz`).
  - **Single-Sided Complex Baseband Manual Notch** (`-500..+500 Hz` adjustable in
    `-25 / -5 / +5 / +25 Hz` fine steps): operates at complex baseband right after the
    channel filter with zero mirror notch on the opposite side of the dial, preventing
    interfering carriers from hijacking AFC while keeping the RF spectrum and S-meter
    unmodified.
  - Auxiliary processors: **High-Q Audio Peak Filter (APF)**, **Normalized LMS
    Auto-Notch Filter (ANF)**, **Complex Impulse Noise Blanker (NB)**, **Periodic-Hann
    COLA STFT Ephraim-Malah MMSE-LSA Spectral Noise Reduction (NR)** (`1.40e-15` bypass
    error, referenced to pre-filter wide-spectrum noise PSD), **Precision Linear DC
    Blocker** (`-189.5 dBc` zero-mirror purity with hardware SDRplay `IQenable = 1`),
    and **Asymmetric-Slew Soft-Knee Hang CW AGC**.
  - Live `|H(f)|` filter magnitude response CRT curve (combining channel filter, APF,
    and complex manual notch).

- **Decoupled Weak-Signal Engine: Non-Causal Coherent Carrier / MAP Sequence Detector + Causal By-Ear Enhancer**
  - **Parallel Multi-Core Lock-In Hint Bank** (up to 16 worker threads across CPU cores):
    151-channel split-window phase-coherent lock-in bank (`-150 Hz` to `+150 Hz`, 2 Hz
    spacing, passband-clamped) supplying a real-time frequency hint to the carrier
    tracker and driving the Lock-In Bank CRT.
  - **Non-Causal Centered `Carrier_Tracker` (`carrier.odin`, `1,200 Hz`, 3.0 s IQ ring, 4096-pt FFT, 40 ms hop, ~0.48 s look-ahead)**:
    - Runs on pre-NR, post-spur-notch linear filtered IQ so spectral denoising and audio
      AGC never corrupt key decisions, while keeping speaker audio low-latency and causal.
    - **Coherent Line Acquisition (`carrier_acquire`)**: 1 s (or 3 s during acquisition /
      weak signal `carrier_density < 180 Hz`) cosine-tapered 4096-pt FFT referenced
      against pre-channel-filter wide-spectrum guard-bin noise PSD (`df = 0.293 Hz/bin`,
      sub-Hz parabolic peak lock), with dial-proximity weighting and lock hysteresis.
    - **Constant-Delay Prefix-Sum Matched Filter (`carrier_decide`)**: Evaluates centered
      matched windows via complex prefix sums (zero delay jump as WPM adapts) with robust
      `15 ms` 90th-percentile peak tracking and sustained-fade release.
    - **Half-Dit Cyclostationary Rhythm Clock (`carrier_clock`)**: Detects the half-dit-rate
      modulation spectral line (`~5..60 WPM`) from the synchronously projected baseband
      envelope independently of decoded symbols to refine unit length and phase on
      regular keying while leaving hand-keyed timing unconstrained.
    - **Semi-Markov Dynamic Programming / Viterbi MAP Sequence Detector (`carrier_sequence`)**:
      Under weak-signal conditions, evaluates complete mark/space runs (`2.5 ms` edge
      quantization) using exact coherent log-likelihood ratios and soft quadratic duration
      penalties (favoring dits, dahs, character/word spaces while allowing hand-keyed
      leeway and continuous carriers without artificial splitting).
  - **Causal Low-Latency By-Ear Audio Modes (`OFF`, `DEEP COHERENT + MMSE-LSA`, `BY-EAR ULTRA REGEN`)**:
    - STFT-aligned (`42.67 ms`) `O(1)` sliding matched boxcar (`0.65 * T_dit`), lock-gated
      smooth `4.5 ms` regeneration envelope (zero false tone generation on an empty
      channel), `10 ms` lock-engage crossfade, optional Binaural CW Stereo (`0.45 ms`
      right-channel delay), and `4x` polyphase audio interpolation to bounded-latency
      (`<= 100 ms`) `48 kHz` stereo `miniaudio` playback.

- **Adaptive Joint Mark/Space CW Decoder, Interactive Copyable Teleprinter & Animated Double-Paddle Key**
  - Full ITU-R M.1677-1 Morse Code + Portuguese/European extensions + prosigns (`<SK>`, `<SN>`, `<BK>`, `<SOS>`).
  - **Joint Mark-and-Space Grid-Search Clock Fitter (`5 - 60 WPM` in `0.5 WPM` steps)**:
    Scores the last `16` `(mark, space)` pairs with outlier-capped quadratic costs and
    recency weighting — locking accurately even on all-dash sequences (via 1-unit
    spaces), holding and replaying the first `< 4` marks once speed resolves, learning
    Farnsworth character spacing independently while cleanly splitting compact contest
    word gaps (`4.25x` spacing), timestamping edges at transition start with adaptive
    acquisition debounce (`6 ms` -> `clamp(0.27 * T_dit, 6..40 ms)`), and auto-resetting
    timing after prolonged silence.
  - **Interactive Selectable, Scrollable & Copyable Decoded Text (`gui_decoder_text.odin`)**:
    Shared across both the normal Teleprinter CRT and the Expanded Big Map view. Drag to
    select across soft-wrapped lines (preserving exact bytes without inserting fake
    newlines), double-click any word or portable callsign (e.g. `CT1ABC/P`), scroll back
    through history with the mouse wheel without retuning, copy via `Ctrl+C`,
    `Ctrl+Insert`, or the **`COPY` / `COPY ALL`** button, select all with `Ctrl+A`, and
    resume live scrolling with **`GO LIVE`** or `Esc`. Pausing the text view never
    pauses RF reception or background decoding.
  - Spring-damper animated brass & olive-drab **Double-Paddle Iambic Morse Key**
    (Left paddle = `DIT`, Right paddle = `DAH`) with glowing green/amber contact
    sparks synchronized live with decoded Morse code (and clickable for manual
    sidetone tests!).

- **Tactical WWII 1:50m World Map, Curved Great-Circle Paths from Lisbon & Complete Contacts Log**
  - **Natural Earth 1:50m World Contours and National Borders**: Embeds **1,060 real
    coastline rings (21,608 vertices at 0.01 deg / ~1.1 km precision)** plus **388
    national land borders (3,806 vertices)** directly into the executable via
    `#load("world_geo_50m.bin")` alongside a real-time Solar Greyline Terminator.
  - Automatically plots EVERY decoded station's TX origin via THREE mechanisms:
    1. **Exact Maidenhead Grid Locators** (`[EXACT GRID]`): 4-char and 6-char grids
       (e.g. `FN31`, `PM95`, `JO62qm`, `QF56`, `GG87`, `HM58`, `IM12`) extracted from CW text.
    2. **Async Official Internet Callsign Registry Lookup** (`ONLINE REG` toggle, active
       in live SDRplay mode on a non-blocking background thread with 256-entry cache):
       queries **HamDB**, **Callook (FCC ULS)**, and **RadioID** plus local 145+ city
       matching / **OpenStreetMap Nominatim** geocoding to upgrade city, country,
       6-char Maidenhead grid, and Lisbon geodesic path — while **protecting portable
       stations** (never overwriting an explicit on-air Maidenhead grid if the registered
       home address is `>= 250 km` away).
    3. **Instant Offline ITU Callsign Prefix and 18-IBP-Beacon Resolver** (`[ITU PREFIX]` /
       `[IBP BEACON]`): over 180 longest-prefix ITU/DXCC allocations plus exact coordinates
       for all 18 NCDXF/IARU 24/7 beacons (`CS3B`, `OH2B`, `4U1UN`, `ZS6DN`, `LU4AA`, `JA2IGY`, etc.).
  - **Nearest City + Country and UTC Time Logging**: Matches decoded coordinates against
    the embedded 145+ world cities database via exact Haversine distance and stamps every
    contact with its real-time UTC date and time.
  - **Expandable Big Tactical World Map & 64-Contact Log (`+ BIG MAP & LOG (W)` / `-bigmap`)**:
    Expands the World Map to `2640 x 1320` (4.6x area) paired with a scrollable
    64-contact log and interactive copyable live CW teleprinter monitor. Clicking any
    contact row focuses its geodesic arc and automatically tunes to its band and frequency.

- **Headless Live Band Surveys, Band-Masked IQ Capture, Offline Replay & Regression Suites**
  - Built-in CLI modes for live antenna-A RF surveys (`-survey-80m`, `-survey-80m-cw`,
    `-survey-cw`), band-masked `.cf32` IQ recording (`-capture-cw`, stripping all
    out-of-window spectrum before disk write via 50%-overlap Periodic-Hann FFT filtering),
    and offline multi-threaded replay (`-replay-cw`, with automatic broadband tuner
    startup-surge detection and trimming).
  - Full 16-test mathematical & integration self-test (`make selftest`), headless
    multi-band `odin test` verification suite (`make test-cw`), and optional field
    recording verification harness (`cw_field_test.odin`).


## Requirements

- Linux x86_64 (Wayland or X11)
- Odin compiler (tested with `odin version dev-2026-10`)
- System libraries bundled with Odin's vendor packages: `libSDL3.so`, `libminiaudio.so`
- `curl` (optional, for `ONLINE REG` async official callsign registry lookups in live SDR mode)
- SDRplay API v3.15 (`libsdrplay_api.so` + running `sdrplay_apiService`) for live
  SDRplay RSP hardware reception and live `-survey-*` / `-capture-cw` modes (optional
  for `-sim`, `-replay-cw`, `-selftest`, and `make test-cw` modes)


## Build, Run & Verification

```bash
# Clean all previous compiled files
make clean

# Compile optimized native binary (cw_morse_code_receiver.exe, -o:speed -microarch:native -lto:thin)
make

# Compile debug build
make debug

# Launch Full-Screen 4K with live SDRplay RSP (6.000 MSPS 14-bit IQ)
# (Automatically falls back to HF CW Simulator if no SDRplay is attached)
./cw_morse_code_receiver.exe

# Launch directly in 10-Station HF CW Band Simulator mode
./cw_morse_code_receiver.exe -sim

# Launch windowed (1920x1080, press F11 anytime to toggle 4K Fullscreen)
./cw_morse_code_receiver.exe -windowed -sim

# Launch directly into Expanded Big World Map & Contacts Log view
./cw_morse_code_receiver.exe -bigmap -sim

# Start on a specific amateur band or frequency (MHz)
./cw_morse_code_receiver.exe -band 20m
./cw_morse_code_receiver.exe -freq 7.018

# Save a 4K BMP screenshot in simulator mode (offscreen verification)
./cw_morse_code_receiver.exe -screenshot preview.bmp

# Run complete 16-test mathematical, DSP, sub-noise & GUI clipboard self-test suite
make selftest

# Run headless multi-band, boundary, capture-filter & disk round-trip Odin tests
make test-cw

# Optional: verify saved field recordings through full DSP, stereo audio & GUI views
odin test cw_morse_code_receiver -o:speed -microarch:native -define:ODIN_TEST_THREADS=1 \
  -define:CW_FIELD_DIR=reports/cw-XXXXXXXXXX

# Live hardware-only RF surveys & band-masked IQ capture (Antenna A, bias-T off, no audio/lookups)
./cw_morse_code_receiver.exe -survey-80m             # 30 s dual-channel 3.500-3.800 MHz survey
./cw_morse_code_receiver.exe -survey-80m-cw          # 30 s 80m CW preset verification & comb comparison
./cw_morse_code_receiver.exe -survey-cw priority     # 30 s each on 80m, 40m, 10m, 6m (+ parallel replay)
./cw_morse_code_receiver.exe -survey-cw all          # 30 s each on all 16 Region 1 CW survey windows
./cw_morse_code_receiver.exe -survey-cw 40m          # 30 s live survey on a single CW band
./cw_morse_code_receiver.exe -capture-cw priority    # Save band-masked 30 s .cf32 + .txt to reports/cw-<ts>/
./cw_morse_code_receiver.exe -replay-cw reports/cw-XXXXXXXXXX [band]   # Decode saved captures offline
```


## Keyboard & Mouse Controls

| Input | Action |
|---|---|
| Click Spectrum / Waterfall | Tune directly to frequency (auto-snaps to CW carrier within `+/- 240 Hz` if `SNAP PK` is ON) |
| Drag Spectrum / Waterfall | Smoothly slide tuning across CW band |
| Mouse Wheel (over Spectrum / VFO) | Tune left / right by active step size |
| Drag WWII Main VFO Dial | Smooth rotary vernier tuning (1 full turn = 40 steps) |
| Drag / Scroll 4 WWII Knobs | Adjust AF Volume, BFO Pitch, RF Gain Reduction, Regen Blend |
| Click Left / Right Morse Paddle | Key manual CW sidetone test pulse |
| Drag / Double-Click Decoded Text | Pause text scroll & select characters (across wrapped lines) or double-click a full word/callsign |
| Mouse Wheel over Decoded Text | Scroll back through decoded text history without retuning the receiver |
| `Ctrl+A` / `Ctrl+C` / `Ctrl+Insert` | Select all decoded text history / Copy selected decoded text to clipboard (also `COPY` / `COPY ALL` & `GO LIVE` buttons) |
| Mouse Wheel over Contacts Log | Scroll through up to 64 logged contacts |
| Click Contact Row | Select contact, highlight Lisbon geodesic arc, and tune directly to its band & frequency |
| `Left` / `Right` Arrow | Tune Left / Right (`Shift` = 10x step, `Ctrl` = 1 Hz fine tune) |
| `[` / `]` or `PgUp` / `PgDn` | **Search (Seek) CW Station Left / Right** (includes sub-noise signals) |
| `Z` | **Zero-Beat** — snap dead-center onto locked carrier frequency (dial-verified) |
| `E` | Cycle Weak-Signal Enhancement (`OFF` / `COHERENT+MMSE` / `BY-EAR REGEN`) |
| `M` / `+` / `-` | Mute / Volume Up / Volume Down |
| `Space` | Hold manual test key |
| `W` | Toggle **Expanded Big World Map and Complete Contacts Log** (4.6x map size) |
| `F11` | Toggle 4K Fullscreen / Windowed |
| `Esc` | Resume live decoded text (if paused/selected), else collapse Big Map (if open); does not exit |


## Project Structure

```
cw_morse_code_receiver/
  Makefile                                 Build (native/LTO, debug), run, selftest, and test-cw targets
  README.md                                Project overview and user manual
  HOW_IT_ALL_WORKS.md                      Complete mathematical and DSP architecture guide (plain-text math)
  SDRplay_API_Odin_bindings/               SDRplay API v3.15 Odin bindings, hardware tests & FM demo
  cw_morse_code_receiver/                  All receiver Odin source files (20 Odin files + 1:50m geo data)
    main.odin                              Entry point, CLI args (live, sim, surveys, capture, replay, selftest, screenshot)
    state.odin                             Rate constants, Receiver_Config, DSP_Snapshot, App_Shared bridge
    bands.odin                             18 World & Portuguese ANACOM CW bands, DC-safe tuning, 16 Region 1 survey windows
    fft.odin                               From-scratch complex128 FFT/IFFT and Hann/Periodic-Hann/Hamming/BH/Kaiser windows
    filters.odin                           Front-end 55/425-tap decimators, 7 adaptive-tap CW filters, Complex_Notch, APF, ANF, NB, AGC
    carrier.odin                           Non-causal centered 1.2 kHz Carrier_Tracker, rhythm clock & semi-Markov MAP sequence detector
    weak_signal.odin                       Radiometer (64-bin median, 3-rule RFI/comb), 16-core lock-in bank, Periodic-Hann MMSE-LSA, causal enhancer
    morse_decoder.odin                     Joint mark/space 5-60 WPM clock fitter, Farnsworth/contest spacing, callsign & Maidenhead parser
    world_map.odin                         1:50m map loader, geodesics, greyline, 145+ cities, ITU/IBP tables, async online registries
    world_geo_50m.bin                      Embedded 1:50m Natural Earth coastlines (1,060 rings) and borders (388 borders)
    sdr_hardware.odin                      SDRplay 6 MSPS 14-bit driver, discontinuity-marked SPSC ring & 10-station HF CW simulator
    dsp_pipeline.odin                      Real-time f64/c128 DSP thread, auto spur notch, phase-continuous fine tune, miniaudio & Tests 1-7
    gui_render.odin                        WWII green-tone SDL3 GPU renderer, 4K baked font atlas & waterfall phosphor palettes
    gui_widgets.odin                       Spectrum, waterfall, S-meter, VFO, double paddle, filter/lock-in CRTs, world map & contact log
    gui_decoder_text.odin                  Interactive word-wrapped selectable, scrollable & clipboard-copyable teleprinter text view
    gui_layout.odin                        3840x2160 4K WWII control deck, fine notch/NR/NB controls & mouse/keyboard event handler
    survey_80m.odin                        Headless live antenna-A 80m & 16-band CW surveys with multi-threaded 100 Hz replay
    cw_capture.odin                        Band-masked Periodic-Hann FFT .cf32 IQ export, metadata parser, offline replay & startup surge trim
    cw_regression.odin                     Deterministic DSP, filter edge, STFT COLA, stream gap, 6 MSPS audio, comb & GUI clipboard Tests 8-16
    cw_bands_test.odin                     Odin test suite: all 16 survey bands + 4m PT, boundary checks, capture filter & disk round-trip
    cw_field_test.odin                     Optional Odin test harness for offline verification of recorded field IQ captures
```

For full plain-text mathematical derivations of every DSP block, filter, radiometer,
3-rule RFI/comb rejector, non-causal carrier tracker, cyclostationary rhythm clock,
semi-Markov MAP sequence detector, joint mark/space Morse decoder, band-masked IQ
capture, and spherical geodesic formula, see [HOW_IT_ALL_WORKS.md](HOW_IT_ALL_WORKS.md).

## License
MIT Open Source License

## Have fun
Best regards, <br>
Joao Carvalho
