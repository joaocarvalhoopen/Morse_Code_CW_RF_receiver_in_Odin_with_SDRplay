# HOW IT ALL WORKS - Architecture, Signal Processing Theory and Low dBm Engineering Trade Offs

This document is the complete technical, architectural, and mathematical manual
for the **CW-285K Signal Corps Digital Morse Code Receiver**. It explains the
full software and concurrency architecture, derives the DSP, noise, detection,
sequence decoding, band-masked capture, and geodesic theory from first
principles, and thoroughly analyzes the **advantages and disadvantages of every
technical decision** — especially how each design choice affects CW (Morse code)
sensitivity and decoding performance at ultra-low signal levels (deep below
`-130 dBm` and far below the `2.5 kHz` noise floor).

All mathematical formulas in this document are written strictly in plain text.

---

## 1. Program and Concurrency Architecture

### 1.1 Module Decomposition (20 Odin Source Files + Embedded 1:50m Geo Data)

The receiver is organized into self-contained Odin modules inside
`cw_morse_code_receiver/`, importing only Odin standard/vendor libraries
(`core:*`, `vendor:miniaudio`, `vendor:sdl3`, `vendor:stb/truetype`) and the
provided `SDRplay_API_Odin_bindings` (API v3.15):

```
  cw_morse_code_receiver/
  |
  +-- main.odin              Entry point, CLI flags (-sim, -windowed, -bigmap,
  |                          -band, -freq, -selftest, -screenshot, -survey-80m,
  |                          -survey-80m-cw, -survey-cw, -capture-cw, -replay-cw),
  |                          60 FPS GUI loop, clean shutdown
  +-- state.odin             Rate constants, Receiver_Config, DSP_Snapshot,
  |                          App_Shared bridge, Detected_Station, Map_Contact,
  |                          Paddle_Event, default receiver presets
  +-- bands.odin             All 18 World (ITU R1/R2/R3) & Portuguese (ANACOM)
  |                          CW bands (2200m down to 23cm, incl. 10m BCN), DC-safe
  |                          tuning (set_tune_freq), tune_to_station, 16 Region 1
  |                          CW_SURVEY_BANDS windows, view & station search ranges
  +-- sdr_hardware.odin      SDRplay API v3.15 6.000 MSPS 14-bit Zero-IF driver,
  |                          2,097,152-sample (~350 ms) lock-free SPSC ring with
  |                          per-sample gap_before discontinuity markers, live
  |                          GainChange -dBm calibration, 10-station HF CW sim
  +-- fft.odin               From-scratch complex128 Radix-2 Cooley-Tukey FFT/IFFT,
  |                          Hann, Periodic_Hann, Hamming, Blackman-Harris, Kaiser
  |                          windows, and modified Bessel function I0(x)
  +-- filters.odin           Complex NCO, linear DC blocker, anti-latch Impulse NB,
  |                          55/425-tap front-end & 75/65-tap channel decimators,
  |                          bandwidth-adaptive CW filter bank (up to 2881 taps,
  |                          all 7 topologies), single-sided Complex_Notch, APF,
  |                          LMS ANF, asymmetric-slew Hang CW AGC, 4x interpolator
  +-- carrier.odin           Non-causal centered 1,200 Hz Carrier_Tracker (3.0 s
  |                          ring, 4096-pt FFT, 40 ms hop, ~0.48 s look-ahead),
  |                          pre-filter-PSD coherent acquisition, complex prefix-sum
  |                          matched filter, half-dit cyclostationary rhythm clock
  |                          (carrier_clock), semi-Markov DP/Viterbi MAP sequence
  |                          detector (carrier_sequence)
  +-- weak_signal.odin       Band_Radiometer (warm-up normalized EMA, 64-guard-bin
  |                          median noise floor, 3-rule RFI/comb discriminator incl.
  |                          fractional-kHz repeated-offset voter), 16-core
  |                          Ultra9_Lockin_Pool hint bank, Periodic-Hann COLA STFT
  |                          MMSE-LSA Spectral NR, causal STFT-aligned audio enhancer
  +-- morse_decoder.odin     Joint mark-and-space 5-60 WPM grid-search clock fitter
  |                          (16-pair history), deferred initial mark replay,
  |                          independent Farnsworth & compact contest word-gap
  |                          adaptation, unbiased edge-start debounce, callsign &
  |                          Maidenhead parser, portable-safe registry upgrades
  +-- world_map.odin         Maidenhead <-> Lat/Lon, Haversine distance/bearing
  |                          from Lisbon (IM58kr), 3D SLERP curved arcs, solar
  |                          greyline, Natural Earth 1:50m binary loader, 145+
  |                          world cities DB, 18 IBP beacons, 180+ ITU prefixes,
  |                          async Callsign_Lookup_Engine (HamDB/Callook/RadioID/
  |                          Nominatim) with 256-entry cache
  +-- world_geo_50m.bin      Embedded 1:50m Natural Earth vector geometry (104 KB:
  |                          1,060 coastline rings + 388 national borders = 25,414 pts)
  +-- dsp_pipeline.odin      Real-time f64/complex128 DSP thread, 3-branch signal
  |                          flow, auto detector spur_notch, phase-continuous fine
  |                          tuning, bounded-latency miniaudio stereo engine,
  |                          -selftest runner (Tests 1-7 + calling Tests 8-16)
  +-- gui_render.odin        SDL3 GPU geometry primitives, baked 4K stb_truetype
  |                          font atlas, WWII olive-drab panels/knobs, high-contrast
  |                          4-palette waterfall renderer with CRT beam bloom
  +-- gui_widgets.odin       Calibrated -dBm amplitude spectrum, 34.1 ms/row
  |                          waterfall with timeline & PWR colorbar, VFO dial,
  |                          S-meter, zero-beat eye, spring-damper double paddle,
  |                          filter & lock-in CRTs, normal & 4.6x Big World Map
  +-- gui_decoder_text.odin  Interactive word-wrapped Decoder_Text_View shared by
  |                          normal & Big Map views: pause-on-select/scrollback,
  |                          drag/double-click selection, Ctrl+A/C/Insert clipboard
  +-- gui_layout.odin        3840x2160 4K WWII control deck, fine manual notch
  |                          (-25/-5/+5/+25 Hz), NB/NR adjusters, mouse/wheel/key
  |                          event handling, smart peak-snap & station SEEK
  +-- survey_80m.odin        Live hardware antenna-A surveys (-survey-80m dual-ch,
  |                          -survey-80m-cw preset check, -survey-cw 16-band) with
  |                          up to 8-thread parallel 100 Hz narrowband replay
  +-- cw_capture.odin        50%-overlap Periodic-Hann FFT band-masked .cf32 IQ
  |                          exporter, metadata/candidate I/O, offline replay &
  |                          broadband tuner startup-surge detector/trimmer
  +-- cw_regression.odin     Deterministic Tests 8-16: WPM/Farnsworth/compact gaps,
  |                          idle noise & tuning resets, RF copy under drift/QSB/
  |                          blockers, FIR edge & 4m alias checks, STFT COLA,
  |                          SDR gap splitting, 6 MSPS->48 kHz audio, offset comb,
  |                          and headless SDL3 decoded-text selection & clipboard
  +-- cw_bands_test.odin     Odin test suite (make test-cw): all 16 survey bands +
  |                          4m PT, 64 boundary tests, capture filter & disk round-trip,
  |                          CW beside steady tone, and startup-surge check
  +-- cw_field_test.odin     Optional Odin test harness (-define:CW_FIELD_DIR) for
                             offline DSP, stereo audio & GUI replay of field captures
```

### 1.2 Multi-Threaded Real-Time Execution Topology

To exploit multi-core desktop CPUs (such as the **Intel Core Ultra 9 285K**,
24 physical cores) while guaranteeing zero USB sample drops at `6.000 MSPS`,
glitch-free `48 kHz` stereo audio playback, and zero network or GUI stalls, the
receiver partitions execution across **six concurrent domains** and splits DSP
into **three decoupled branches**:

```
  [Thread 1: SDRplay USB API Callback Thread]   (High priority, C ABI)
       |  Writes raw 14-bit i16 (I, Q) pairs at 6,000,000 samples/sec
       |  Marks per-sample gap_before[] on reset/rfChanged/fsChanged/USB-gap/overflow
       |  Lock-free atomic Release store on write_idx (zero mutex waits!)
       v
  +----------------------------------------------------------------------------+
  | SDR_RING_CAPACITY = 2,097,152 complex i16 pairs (~350 ms) + gap_before[]   |
  +----------------------------------------------------------------------------+
       |  Lock-free atomic Acquire load; stops BEFORE mid-block gap_before!
       v
  [Thread 2: Real-Time f64/complex128 DSP Worker Thread]
       |  Front End: i16 -> complex128, Decim1 (55-tap /5 -> 1.2M),
       |             Decim2 (425-tap /5 -> 240k), Linear DC Blocker
       |
       +-- Branch A (Wideband Spectrum & Radiometer, 240 kSPS):
       |      32,768-pt Blackman-Harris FFT (75% overlap, hop=8192 = 34.13 ms,
       |      ~29.30 Hz) -> Band_Radiometer (64-bin median, 3-rule RFI/comb)
       |      -> Pre-filter wide-spectrum noise_psd -> Auto spur_notch update
       |
       +-- Branch B (Causal Low-Latency Monitor Audio):
       |      Tune NCO (+ CW-L conj) -> Impulse NB -> Decim3 (/5 -> 48k)
       |      -> Decim4 (/4 -> 12k) -> Adaptive-Tap CW Filter -> Manual Complex_Notch
       |      -> Periodic-Hann COLA STFT MMSE-LSA NR (pre-filter noise_psd)
       |      -> Causal STFT-aligned Enhancer (RAW / COHERENT+MMSE / BY-EAR REGEN)
       |      -> APF -> LMS ANF -> Asymmetric-Slew Hang AGC -> 4x Interp -> 48 kHz
       |      |
       |      +--> [Audio Lock-Free SPSC Ring: 65,536 cap, producer-capped <= 100 ms]
       |              |
       |              v
       |           [Thread 19: miniaudio Real-Time Playback Callback Thread]
       |
       +-- Branch C (Non-Causal High-Sensitivity Detector & Decoder):
       |      Pre-NR post-manual-notch IQ -> Auto 5 Hz Complex spur_notch (when SPUR REJ)
       |      |
       |      +--> [Threads 3..18: Ultra-9 Lock-In Pool (up to 16 worker threads)]
       |      |       Lockstep barrier every 21.33 ms (256 @ 12k); 151 channels
       |      |       (-150..+150 Hz) -> Lock-In CRT + 1.5x frequency hint
       |      |
       |      +--> Carrier_Tracker (1,200 Hz, 3 s ring, 4096-pt FFT, 40 ms hop,
       |             ~0.48 s centered look-ahead, carrier_clock, DP/Viterbi MAP)
       |             -> Adaptive Joint Mark/Space Morse_Decoder (5-60 WPM)
       |             -> Paddle Events & World Map Contacts
       |             |
       |             +--> [Thread 20: Callsign_Lookup_Engine (live SDR mode only)]
       |                     Async queue (32 req/res) + 256-entry cache ->
       |                     HamDB / Callook / RadioID / Nominatim via direct execve
       |
       +--> [App_Shared.snap_mutex: Brief Struct Copy (~29.3 Hz on each FFT hop)]
               |
               v
            [Thread 0 (Main): 60 FPS SDL3 4K GUI & Event Loop]
               - Reads Receiver_Config edits -> writes App_Shared.cfg_mutex
               - Updates streaming 1242x484 RGBA32 Waterfall GPU texture
               - Owns independent Decoder_Text_View copy (pauses only on select/scroll)
               - Integrates 60 FPS spring-damper Double-Paddle Key physics
               - Renders full 3840x2160 WWII green-tone panel or Big Map via GPU
```

#### Design Trade-Off: Lock-Free SPSC Rings with Discontinuity Epochs & Bounded Audio Latency
- **Decision**: Both the `6 MSPS` SDR input ring (`SDR_Hardware`) and the
  `48 kHz` audio output ring (`Audio_Engine`) use lock-free SPSC circular
  buffers synchronized with `Acquire` / `Release` atomic indices. In addition:
  1. `SDR_Hardware` pairs every I/Q slot with a `gap_before: []bool` flag so
     `sdr_hardware_read_complex128` strictly stops BEFORE any stream reset,
     LO change, USB `firstSampleNum` gap, or overflow, starting a clean new
     epoch on the next read (`dsp_reset_path(e, true)`).
  2. `Audio_Engine` bounds queued audio to `4,800` frames (`100 ms` at `48 kHz`)
     strictly from the producer side (`if (w - r) >= 4800 { return }`) — the
     producer NEVER mutates `read_idx`, preserving strict lock-free SPSC safety.
- **Advantages**:
  - The SDRplay USB callback thread never blocks on a mutex or allocator, avoiding
    USB packet drops that break coherent weak-signal integration.
  - No FFT window, polyphase decimator, or coherent carrier buffer can EVER
    straddle a missing USB packet or LO jump (verified by Test 13).
  - Bounded `100 ms` audio queue prevents unbounded latency drift between live
    audio and the spectrum/waterfall display.
- **Disadvantages**:
  - Strictly one producer and one consumer per ring buffer.
  - Under extreme system stall (> 350 ms), overflowed input samples are dropped
    and trigger a clean full path reset rather than applying USB back-pressure
    (reported live via `DROP` / `GAP` red alert counters in the top bar).

---

## 2. RF Front End, 6.000 MSPS 14-Bit Direct IQ, Discontinuity Isolation & Rate Architecture

### 2.1 Why 6.000 MSPS Zero-IF 14-Bit Mode & Upgraded 55/425-Tap Decimation?

On SDRplay RSPdx / RSPdx-R2 / RSP1A / RSP1B hardware, the internal Mirics ADC
bit depth depends directly on the ADC sampling clock `fs`:

```
  Sample Rate fs           ADC Bit Depth     Ideal Full-Scale SQNR
  ------------------------------------------------------------------
  <= 6.048 MSPS            14 bits           6.02 * 14 + 1.76 = 86.04 dB
  6.048 - 8.064 MSPS       12 bits           6.02 * 12 + 1.76 = 74.00 dB
  8.064 - 9.216 MSPS       10 bits           6.02 * 10 + 1.76 = 61.96 dB
  >  9.216 MSPS             8 bits           6.02 *  8 + 1.76 = 49.92 dB
```

Selecting `fs = 6,000,000.0 Hz` with `decimation.enable = 0` keeps the ADC in
maximum **14-bit dynamic range** AND factors cleanly into `48,000 Hz` audio by
an **exact integer ratio of 125** (`5 * 5 * 5`).

Critically, the widest amateur band we cover is **4m PT** (`70.000 - 70.220 MHz`,
spanning `+/- 110 kHz` around `70.110 MHz`). At Stage 2 (`1,200,000 Hz -> 240,000 Hz`),
an out-of-band signal at `+130 kHz` aliases directly onto `-110 kHz` (the edge of
the 4m CW band!). Therefore the Stage 2 transition band MUST fit cleanly inside
just **`20 kHz`** (`110 kHz .. 130 kHz`) while delivering `> 100 dB` alias
rejection. `front_end_decimators()` in `filters.odin` solves this with upgraded
55-tap and 425-tap Kaiser-windowed sinc prototypes:

```
  Stage    Input Rate       Factor   Output Rate      Filter Spec & Verified Performance
  ----------------------------------------------------------------------------------------------
  ADC      RF Antenna       --       6,000,000 Hz     14-bit Zero-IF complex I/Q (350 ms ring)
  Stage 1  6,000,000 Hz     / 5      1,200,000 Hz     55-tap Kaiser FIR (fc=0.092, beta=10.8)
                                                      -> -108.5 dBc alias @ +1.15M -> -50 kHz
  Stage 2  1,200,000 Hz     / 5        240,000 Hz     425-tap Kaiser FIR (fc=0.100, beta=10.5)
                                                      -> 0.00005 dB ripple to +/-110 kHz (4m edge)
                                                      -> -104.4 dB worst alias @ 130 kHz edge
                                                      -> -129.0 dBc alias @ +170 kHz -> -70 kHz
                                                      -> Full CW Band IQ Stream (108.5 dB SFDR!)
  Stage 3    240,000 Hz     / 5         48,000 Hz     75-tap Kaiser FIR (fc=0.095, beta=9.5)
                                                      -> 0.00 dB flat 0..12k, -99.4 dB @ 34k+
  Stage 4     48,000 Hz     / 4         12,000 Hz     65-tap Kaiser FIR (fc=0.118, beta=9.5)
                                                      -> 0.00 dB flat 0..3k, -97.7 dB @ 8.5k+
                                                      -> Narrowband CW Filter & Audio Rate
  Stage 5     12,000 Hz     / 10         1,200 Hz     105-tap Kaiser FIR (fc=0.050, beta=9.5)
                                                      -> Carrier_Tracker Rate (carrier.odin)
  Interp      12,000 Hz     * 4         48,000 Hz     48-tap 4-branch Polyphase Kaiser (fc=0.11,
                                                      beta=8.5) -> miniaudio Stereo DAC
```

#### Oversampling Processing Gain to Low-dBm Sensitivity
Quantization noise of an ideal 14-bit ADC is spread uniformly across the entire
`6,000,000 Hz` Nyquist bandwidth. Decimating from `6,000,000 Hz` to `240,000 Hz`
in `complex128` rejects 96% of ADC quantization noise:

```
  Oversampling_Gain_dB = 10 * log10(6,000,000 / 240,000) = 10 * log10(25) = +13.98 dB
  Additional_ENOB      = 13.98 / 6.02 = +2.32 effective bits (14.0 -> 16.32 bits!)
```

Continuing down to a `50 Hz` CW channel filter rejects 99.9992% of ADC
quantization noise:

```
  Total_ADC_Processing_Gain_50Hz = 10 * log10(6,000,000 / 50) = +50.79 dB
  Effective_SQNR_in_50Hz         = 86.04 + 50.79 = 136.8 dB
```

ADC quantization noise is therefore pushed far below the analog front-end thermal
noise floor so `-145 dBm` weak signals are never lost to quantization dead-zones.

### 2.2 Stream Discontinuity Isolation, Zero-IF DC Avoidance & Phase-Continuous Fine Tuning

Three subtle real-world SDR hazards can silently corrupt CW decoding if left
unhandled — each now has an explicit architectural safeguard:

1. **Per-Sample Stream Discontinuity Epoch Isolation (`sdr_hardware.odin`, `dsp_pipeline.odin`)**:
   - In `sdr_stream_cb`, any hardware `reset != 0`, `rfChanged != 0`, `fsChanged != 0`,
     USB `firstSampleNum != expected_next` gap, or ring overflow sets `gap_pending = true`.
   - When the next sample enters the ring, `gap_before[idx]` is published atomically
     alongside `(ring_i[idx], ring_q[idx])`.
   - `sdr_hardware_read_complex128` stops BEFORE any mid-block `gap_before[idx] == true`,
     so `dsp_process_sdr_block` processes the pre-gap tail cleanly, then calls
     `dsp_reset_path(e, true)` at the exact first sample of the new epoch.
   - On `.Tuner_Frf` LO updates, stale queued samples from the previous LO are flushed
     (`read_idx = write_idx`); if `sdrplay_api_Update` ever fails, the driver cleanly
     stops/restarts the stream and signals a full DSP reset; if `device_lost` fires,
     the worker automatically falls back to the HF CW simulator.

2. **Automatic Zero-IF DC Notch Avoidance (`set_tune_freq` in `bands.odin`)**:
   - Tuning directly onto `center_freq_hz` puts the desired CW carrier right inside
     the `1.53 Hz` linear DC blocker notch and residual Zero-IF LO leakage.
   - `set_tune_freq()` keeps small VFO steps purely digital (zero PLL retune clicks),
     and automatically moves the LO to `center_freq_hz = f + 750 Hz` ONLY if:
     ```
     |f - center_freq_hz| < 100 Hz
     OR
     |f - center_freq_hz| > limit    (limit = 94,000 Hz for 200 kHz IF BW, else 111,000 Hz)
     ```
   - `tune_to_station()` (used by `-freq` and clicking Contacts Log rows) prefers
     exact CW sub-band matches (notably selecting `10m BCN` for `28.200 MHz`) before
     falling back to free-tuning in `40 kHz` span.

3. **Phase-Continuous Fine Tuning (`dsp_apply_tuning` in `dsp_pipeline.odin`)**:
   - When the user makes a fine VFO adjustment `|delta| <= min(45 Hz, BW / 2)`
     (where `delta = (new_tune - old_tune) * (+1 for CW_U, -1 for CW_L)`):
     - Instead of wiping the `Carrier_Tracker` buffer and interrupting a callsign
       mid-copy, the DSP engine rotates every buffered sample in `t.ring` into the
       new frequency reference frame in place:
       ```
       angle    = 2 * pi * delta / TRACK_RATE
       step     = exp(+j * angle)
       for i = 1 .. t.filled:
           t.ring[(t.pos - i) mod TRACK_HISTORY] *= step^i
       if t.locked:
           t.hz -= delta
       ```
     - Only `Ultra9_Lockin_Pool` resets; carrier lock, phase history, and ongoing
       Morse symbol timing continue seamlessly with zero dropped characters!
   - On larger jumps (`> min(45 Hz, BW / 2)`) or filter/sideband/notch changes,
     `dsp_reset_path(e, false)` flushes only channel delay lines (leaving the wide
     spectrum & radiometer untouched), appends a separating space to decoded text,
     and resets Morse timing while preserving decoded text history and logged map contacts.

### 2.3 Technical Decision Trade-Offs (RF & Front-End)

#### Decision A: Zero-IF (`IF_Zero`) vs Low-IF (`IF_0_450` / `IF_1_620`)
- **Advantages**:
  - Full contiguous symmetric `[-Fs/2, +Fs/2]` complex I/Q spectrum (`240 kHz`
    after Stage 2), effortlessly covering EVERY amateur CW band in full (even
    `4m PT` 220 kHz and `2m` 150 kHz) without separate hardware IF tuning.
  - Instant, clickless digital tuning across `+/- 111 kHz` without touching the PLL.
- **Disadvantages**:
  - Residual LO DC spike at `0 Hz` (`center_freq_hz`) and tiny analog I/Q imbalance.
  - **Mitigation**: Hardware periodic DC/IQ calibration (`DCenable = 1`, `IQenable = 1`,
    `dcCal = 3`), our linear `1.53 Hz` software DC blocker, radiometer DC exclusion
    within `+/- 12 Hz` of `center_freq_hz`, and automatic `+/- 100 Hz` VFO LO offset
    in `set_tune_freq`.

#### Decision B: Analog IF Bandwidth `BW_0_600` (600 kHz Default) vs `BW_1_536` / `BW_5_000`
- **Advantages of `BW_0_600` Default (Selectable `200k / 300k / 600k / 1.536M / 5.0M`)**:
  - Even while sampling at `6.000 MSPS` for maximum 14-bit oversampling gain,
    narrowing the hardware analog IF pre-filter to `600 kHz` rejects strong adjacent
    AM/shortwave broadcast carriers (e.g. `7.200-7.500 MHz` just above 40m CW) BEFORE
    the ADC, preventing ADC overload and IMD3 noise-floor elevation on noisy bands.
  - Still `2.5x` wider than our `240 kHz` digital span, with massive guard margin
    before `3.000 MHz` Nyquist.
- **Disadvantages**:
  - When wider simultaneous digital sub-channels are needed (such as `-survey-80m`
    spanning `3.500 - 3.800 MHz` from an external `3.480 MHz` LO), the program
    explicitly selects `BW_1_536` (`1.536 MHz`) to cover `+20 .. +320 kHz` cleanly.

#### Decision C: Pure Software `complex128` 55/425-Tap Decimation vs Hardware Decimation
- **Advantages**:
  - 100% IEEE 754 `complex128` arithmetic with verified **`-108.5 dBc` Stage 1**
    and **`-104.4 dB` worst-edge / `-129.0 dBc` mid-stopband Stage 2** alias
    rejection, **`0.00005 dB` passband edge ripple** all the way out to `+/- 110 kHz`
    (covering full 4m PT!), and **`108.5 dB` full-band SFDR**!
  - Eliminates fixed-point CIC droop/truncation noise and yields exact `/25` (`240 kHz`)
    and `/125` (`48 kHz`) integer ratios (hardware decimation only offers powers of 2).
- **Disadvantages**:
  - Higher USB bandwidth (~24 MB/s, well within USB 2.0's 480 Mbps limit) and slightly
    higher single-core front-end CPU (~8% of 1 core — verified at **`12.2x` real-time**
    on 1 core in Test 7!).

#### Decision D: Full Signal Path in `f64` / `complex128` vs `f32` / `complex64`
- **Advantages (Critical for Narrowband Low-dBm CW)**:
  - **Ultra-Narrow IIR Pole Stability**: At `12,000 Hz` with a `25 Hz` filter
    (`fc / fs = 0.00104`), 8th-order Chebyshev/Elliptic poles cluster near `|z| = 0.9993`.
    In `f32`, 24-bit mantissa rounding destabilizes poles; in `f64` (53-bit mantissa),
    even 10 Hz 8th-order IIR sections stay rock-solid with `< 1e-13` error.
  - **Exact Prefix Sums & Sliding Accumulators**: Both `Carrier_Tracker`'s complex
    prefix sums and `Coherent_CW_Enhancer`'s `O(1)` sliding boxcar accumulate and
    subtract samples indefinitely without `f32` cancellation drift.
  - **Full Dynamic Range**: Round-trip 4096-pt FFT RMS error is `3.567e-16` (`-309 dB`),
    and Periodic-Hann STFT bypass reconstruction error is `1.40e-15`.
- **Disadvantages**:
  - 2x RAM bandwidth vs `f32`, negligible on modern multi-core CPUs with large L2/L3 caches.

---

## 3. Low-dBm Physics: Thermal Noise Floor, SNR, and the Shannon CW Limit

### 3.1 Thermal Noise Floor & Receiver MDS (Minimum Detectable Signal)

Any matched 50-ohm resistor or ideal antenna at room temperature `T = 290 K`
generates Johnson-Nyquist thermal noise power spectral density:

```
  k_B = 1.380649e-23 J/K
  N0_watts_per_Hz = k_B * T = 4.00388e-21 W/Hz
  N0_dBm_per_Hz   = 10 * log10(4.00388e-21 / 0.001) = -173.975 dBm/Hz  (~ -174 dBm/Hz)
```

For a receiver with effective Noise Figure `NF_eff` (including HF atmospheric/sky
noise `F_a` below 20 MHz), total noise power inside equivalent noise bandwidth
`ENBW` (Hz) is:

```
  Noise_Floor_dBm(ENBW) = -174.0 + NF_eff + 10 * log10(ENBW)
```

Narrowing the effective detection bandwidth lowers the noise floor dramatically
(illustrated for an example quiet `NF_eff = 6 dB` VHF/EME or quiet-HF path):

```
  Processing Stage                    Effective ENBW     Noise Floor (NF=6dB)   Gain vs 2.5kHz
  --------------------------------------------------------------------------------------------
  Standard SSB Audio Reference        2,500.0 Hz         -134.0 dBm              0.0 dB
  Wide CW Filter                        500.0 Hz         -141.0 dBm             +7.0 dB
  Contest Narrow CW Filter              150.0 Hz         -146.2 dBm            +12.2 dB
  Razor Narrow CW Filter                 50.0 Hz         -151.0 dBm            +17.0 dB
  Ultra-Narrow CW Filter                 25.0 Hz         -154.0 dBm            +20.0 dB
  Centered Matched Filter (16 WPM)       15.9 Hz         -156.0 dBm            +22.0 dB
  + Coherent Sync Projection (MAP)        7.9 Hz         -159.0 dBm            +25.0 dB
  32,768-pt FFT + 5s Radiometer          ~1.7 Hz eq.     -165.7 dBm            +31.7 dB
  32,768-pt FFT + 60s Radiometer         ~0.5 Hz eq.     -171.0 dBm            +37.0 dB
```

**Key Insight**: A CW carrier arriving at `-148 dBm` is `-14.0 dB` below the noise
floor in a `2,500 Hz` SSB receiver (completely buried in static). After coherent
frequency acquisition (`carrier_acquire`), centered matched integration
(`carrier_decide`), and coherent phase-projected MAP sequence decoding
(`carrier_sequence`, `ENBW_eff ~ 7.9 Hz`), that exact signal rises to `+11.0 dB`
above the effective detection noise floor!

### 3.2 Fundamental Information-Theoretic Limit of Morse Code (OOK)

CW Morse Code is On-Off Keying (OOK) with unit pulse duration `T_dit = 1.2 / WPM`.
For carrier power `P` in noise spectral density `N0`:

```
  Signal-to-Noise Density Ratio:   C / N0 = P / N0 = 10^(SNR_2500_dB / 10) * 2500 Hz
  Energy per Dit over Noise:       E_dit / N0 = (C / N0) * T_dit

  1. Non-Coherent Envelope Detector (|z|):
     P_err_env  ~ 0.5 * exp(-0.25 * (E_dit / N0))

  2. Coherent Synchronous Detector (Re(z * conj(u_ref))):
     P_err_sync = Q(sqrt(0.5 * (E_dit / N0)))
     where Q(x) = 0.5 * erfc(x / sqrt(2))
```

Coherent phase projection yields an exact **3.0 dB (factor of 2x)** SNR advantage
over non-coherent envelope detection, and evaluating complete mark/space runs via
MAP dynamic programming (`carrier_sequence`) adds further sequence-level gain by
combining energy across whole `3 * T_dit` dahs and rejecting isolated noise spikes
that violate Morse run structure. Concrete single-dit figures at `16 WPM`
(`T_dit = 0.075 s`):

```
  SNR in 2.5 kHz    E_dit / N0    Non-Coherent P_err    Coherent Sync P_err   Result
  -----------------------------------------------------------------------------------------------
   -6.0 dB          47.1 (+16.7dB)  0.0004%               < 0.00001%          100% effortless copy
   -9.0 dB          23.6 (+13.7dB)  0.14%                 0.03%               Exact decode & map plot!
  -12.0 dB          11.8 (+10.7dB)  2.6%                  0.75%               Readable by ear & DP MAP
  -14.0 dB           7.46 (+8.7dB)  7.7%                  2.7%                Audible in Regen; DP MAP
                                                                              suppresses chatter
  -16.5 dB           4.20 (+6.2dB)  17.5%                 7.4%                Radiometer Z=18.5,
                                                                              faint by ear in Regen
```

---

## 4. Pure-Odin `complex128` FFT & Spectral Windowing Theory (`fft.odin`)

### 4.1 Iterative Radix-2 Cooley-Tukey DIT Algorithm

Computing a 32,768-point DFT directly requires `N^2 = 1.07 billion` complex
multiplications per frame. Our iterative radix-2 decimation-in-time FFT executes
`(N / 2) * log2(N) = 245,760` butterflies (**4,369x faster**):

```
  Forward DFT:
    X[k] = sum(n = 0 .. N-1) x[n] * exp(-j * 2 * pi * k * n / N)

  Inverse DFT:
    x[n] = (1 / N) * sum(k = 0 .. N-1) X[k] * exp(+j * 2 * pi * k * n / N)

  In-Place Butterfly (stage half = 1, 2, 4, ..., N/2; step = 2 * half):
    W = twiddle[half - 1 + r] = exp(sign * j * 2 * pi * r / step)
    t = W * X[i + r + half]
    u = X[i + r]
    X[i + r]        = u + t
    X[i + r + half] = u - t
```

Bit-reversal tables and forward/inverse twiddle vectors (`tw_fwd`, `tw_inv`) are
precomputed once in `fft_plan_init()`.

### 4.2 Window Selection, Periodic-Hann COLA & 75%-Overlap Trade-Offs

`fft.odin` provides five window families (`Hann`, `Periodic_Hann`, `Hamming`,
`Blackman_Harris`, `Kaiser`), computing coherent gain `win_sum = sum(w[n])`,
power sum `win_pow = sum(w[n]^2)`, and equivalent noise bandwidth
`win_enbw = N * win_pow / win_sum^2`:

```
  Window Function          ENBW (bins)   Highest Sidelobe   Scalloping Loss
  --------------------------------------------------------------------------
  Rectangular (no window)  1.00          -13 dB             3.92 dB
  Hann / Periodic_Hann     1.50          -32 dB             1.42 dB
  Hamming                  1.36          -43 dB             1.75 dB
  Kaiser (beta = 9.0)      1.80          -90 dB             1.02 dB
  4-Term Blackman-Harris   2.00          -92 dB             0.83 dB
```

1. **Why 4-Term Blackman-Harris for the `32,768`-pt Band Spectrum (`75%` Overlap)?**
   ```
   w[n] = 0.35875 - 0.48829*cos(t) + 0.14128*cos(2*t) - 0.01168*cos(3*t)
   t    = 2 * pi * n / (N - 1)
   ```
   - **Advantage**: `-92 dB` sidelobe rejection keeps strong nearby contest
     stations from burying `-145 dBm` DX neighbors, with low `0.83 dB` scalloping
     loss. Running at **75% overlap** (`BAND_FFT_HOP = 8,192` samples at `240 kSPS`
     = **`34.133 ms/row`**, ~`29.30` frames/sec) resolves individual Morse dits
     (`50-80 ms`), dahs, gaps, QSB fades, and beacon power steps crisply across
     the `16.5`-second scrolling waterfall while maintaining `df = 7.324 Hz/bin`
     frequency resolution!
   - **Disadvantage**: `ENBW = 2.00` bins (`14.65 Hz`), and 75% overlap creates
     frame-to-frame power correlation (explicitly compensated in the radiometer's
     `frames_count = independent / (1 + 0.43 * retain)` formula!).

2. **Why `.Periodic_Hann` (`denom = N`) instead of Symmetric `.Hann` (`denom = N - 1`) for STFT & Capture?**
   ```
   Symmetric Hann: w_sym[n] = 0.5 * (1 - cos(2 * pi * n / (N - 1)))
   Periodic Hann:  w_per[n] = 0.5 * (1 - cos(2 * pi * n / N))
   ```
   - **Advantage**: With symmetric Hann (`N - 1`), shifting by an exact power-of-two
     hop (`N / 4` or `N / 2`) leaves a tiny phase mismatch at the boundary, breaking
     perfect Constant Overlap-Add (COLA). With `.Periodic_Hann` (`denom = N`):
     - In `Spectral_NR` (`N = 512`, 75% overlap, `hop = 128`), `sum_m(w_per[n - m*128]^2) = 1.500000000000000`
       EXACTLY at every sample! Dividing by `1.5` (`ola_scale = 2 / 3`) achieves
       verified **`1.40e-15` bypass reconstruction error** (Test 12)!
     - In `cw_window_iq` (`N = 32,768`, 50% overlap, `hop = 16,384`), weighting
       synthesis by `gain[j] = w[j] / (w[j]^2 + (1 - w[j])^2)` yields `< -100 dB`
       passband distortion across every overlap boundary!

---

## 5. Complete Narrowband CW Filter Bank, Complex Notches & Pre/Post Processors (`filters.odin`)

### 5.1 Pre-Filter Complex Conditioning

1. **Precision Linear Complex DC Offset Blocker (Zero-Mirror Purity)**:
   ```
   dc[n] = (1 - a) * dc[n-1] + a * x[n],    y[n] = x[n] - dc[n]
   At fs = 240,000 Hz and a = 4.0e-5:
     f_corner (-3 dB) = (a * fs) / (2 * pi) = 1.53 Hz
     tau_settle       = 1 / (a * fs)        = 0.104 s
   ```
   - **Advantage**: Suppresses residual Zero-IF LO DC offset to `-107.6 dBc` with
     `0.000 dB` passband error above `20 Hz`. Because SDRplay performs factory
     hardware IQ balance (`IQenable = 1`), keeping `I` and `Q` strictly linear and
     orthogonal in software guarantees **`-189.5 dBc` IQ mirror purity** (zero
     synthetic `-f0` ghost images on asymmetric HF bands!).
   - **Disadvantage**: Relies on SDRplay's calibrated hardware `IQenable = 1` for
     analog mixer balance.

2. **Anti-Latch Complex Impulse Noise Blanker (NB)**:
   Operates at `240 kHz` BEFORE narrowband filtering so `10 us` lightning static
   crashes are clamped before a `50 Hz` filter can ring them into `20 ms` fake dits.
   Even while blanking (`mag > threshold * avg_mag`), `avg_mag` leaks slowly upward
   (`0.9985 * avg + 0.0015 * min(mag, 1.5 * limit)`) so RF gain increases or antenna
   switches never permanently latch the blanker. Adjustable in `0.5 sigma` steps
   (`2.0 .. 12.0 sigma`) directly from the front panel.

### 5.2 Bandwidth-Adaptive CW Channel Filter Bank (All 7 Topologies at 12,000 Hz)

All channel filters operate on baseband `complex128` IQ at `CW_PROC_RATE_HZ = 12,000 Hz`
with bandwidth `BW` (`fc = BW / 2`, 10 presets `25 Hz .. 2,400 Hz`) and Passband
Tuning shift `PBT` (`-400 .. +400 Hz` in UI, `+/- 600 Hz` internal).

**Critical Engineering Upgrade — Bandwidth-Adaptive FIR Tap Length (`CW_FIR_TAPS = 2881`)**:
With a fixed `257`-tap FIR at `12,000 Hz` (`21.4 ms` window), the main lobe is
already `~47 Hz` wide, making the `25 Hz` and `50 Hz` presets nearly identical!
`CW_Filter_Bank` now allocates a fixed `CW_FIR_TAPS = 2881`-sample circular delay
buffer (`240 ms` — six cycles at `25 Hz`, or a full `5 WPM` dot!) and dynamically
sizes `fir_len` to match the active bandwidth and WPM while keeping the delay ring
indexing invariant so changing WPM never scrambles past history:

#### 1. Kaiser Windowed-Sinc Linear-Phase FIR (`129 .. 2881` taps, `beta = 9.2`)
```
  n      = clamp(ceil(6 * fs / BW) | 1, 129, 2881)
  cutoff = fc / fs + 0.531 / (n - 1)    (shifts sinc -6 dB point so -3.01 dB sits EXACTLY at fc!)
  h_lp[i] = (sin(2 * pi * cutoff * (i - n/2)) / (pi * (i - n/2))) * w_kaiser[i]
  h_bp[i] = (h_lp[i] / sum(h_lp)) * exp(j * 2 * pi * f_pbt * (i - n/2) / fs)
```
- **Advantages**: Razor-sharp brick-wall skirt (`-90.0 dB` stopband), exact linear
  phase, direct complex PBT shift, and verified **`0.003 dB` maximum `-3.01 dB`
  passband-edge accuracy across all 10 bandwidth presets (`25 Hz .. 2.4 kHz`)** in
  Test 11!
- **Disadvantages**: Steep cutoffs exhibit Gibbs edge ringing on impulses below
  `50 Hz` BW, and narrow `25 Hz` filters (`n = 2881`) add `120 ms` linear group delay.

#### 2. Gaussian Zero-Ringing CW FIR (`9 .. 2881` taps)
```
  sigma   = sqrt(ln(2)) * fs / (2 * pi * fc)
  n       = clamp(2 * ceil(4.5 * sigma) + 1, 9, 2881)
  h_lp[i] = exp(-0.5 * ((i - n/2) / sigma)^2)
```
- **Advantages**: Strictly non-negative impulse response (`h[i] >= 0`) guarantees
  **ZERO step overshoot and ZERO ringing** even at `25 Hz` BW, accurate to
  `0.003 dB` at `-3.01 dB` edges (`4.5 * sigma` truncation eliminates window truncation
  artifacts). Fatigue-free silky audio for weak-signal DX!
- **Disadvantages**: Gentler skirt (`-69.4 dB` at `250 Hz` curve edge vs `-90.0 dB`
  for Kaiser/Elliptic).

#### 3. Butterworth 8th-Order IIR (4 Cascaded Complex Biquads)
```
  theta_k = pi * (2*k + 1) / 16    (k = 0..3)
  H_k(s)  = 1 / (s^2 + 2*sin(theta_k)*s + 1),   K = tan(pi * fc / fs)
```
- **Advantages**: Maximally flat passband (`0.00 dB` ripple), `-48 dB/octave`
  roll-off (`-90.0 dB` skirt), low latency & tiny CPU cost.
- **Disadvantages**: Non-linear group delay peaking near `fc`.

#### 4. Chebyshev Type I 8th-Order IIR (`0.5 dB` Ripple, 4 Biquads)
```
  eps   = sqrt(10^(0.5 / 10) - 1) = 0.34931
  mu    = asinh(1 / eps) / 8
  sig_k = sinh(mu) * sin(theta_k),   omg_k = cosh(mu) * cos(theta_k)
  gain  = 1 / sqrt(1 + eps^2)        (compensates even-order DC dip)
```
- **Advantages**: Steeper transition skirt than Butterworth of the same order.
- **Disadvantages**: `0.5 dB` passband ripple (`-0.49 dB` at DC) and higher edge
  group-delay ringing.

#### 5. Bessel-Thomson 6th-Order IIR (3 Cascaded Biquads)
Exact normalized 6th-order reverse Bessel polynomial roots scaled by `1 / 2.703395`
for exact `-3 dB` cutoff at `fc`.
- **Advantages**: Maximally flat group delay (cleanest transient edges of any IIR;
  ideal for fast 35-60 WPM QRQ).
- **Disadvantages**: Widest skirt (`-54.3 dB` at curve edge).

#### 6. Elliptic / Cauer-Style Steep Skirt + Stopband Zero IIR (5 Biquads)
Cascades 6th-order Chebyshev Type I (`0.4 dB` ripple) with two transmission-zero
notches at `1.28 * fc` (`Q = 4.5`) and `1.75 * fc` (`Q = 3.5`).
- **Advantages**: Fastest transition from passband to `-90 dB` stopband for
  surgical adjacent-channel QRM excision.
- **Disadvantages**: Highest band-edge group delay ripple.

#### 7. WPM-Adaptive Matched CW Hann Filter (`25 .. 2881` taps)
```
  length = max(0.6 * fs / WPM, 1.44 * fs / BW)
  n      = clamp(ceil(length) | 1, 25, 2881)
  h[i]   = 0.5 * (1 - cos(2 * pi * i / (n - 1)))
```
- **Advantages**: Adapts impulse length to `0.5 * T_dit` (`0.6 / WPM`) to limit
  inter-symbol smear while respecting the user's selected `BW` ceiling (`1.44 * fs / BW`
  matches the Hann window's `-3 dB` width!). Achieves zero overshoot (`h >= 0`) and
  `-90.0 dB` skirt attenuation at `BW = 250 Hz` (up from `-31.5 dB` in the old
  257-tap design!).
- **Disadvantages**: Slightly softer transition shoulder than Kaiser/Elliptic.

### 5.3 Single-Sided Complex Baseband Notches & Auxiliary Audio Stages

1. **Single-Sided Complex Baseband Manual Notch (`Complex_Notch` in `filters.odin`)**:
   Instead of a real audio notch biquad (which creates an unwanted symmetric notch
   on the opposite side of DC and sits too late to protect the carrier tracker),
   the Manual Notch runs as a **1st-order single-sided complex resonator canceller**
   at baseband right after the channel filter (before STFT NR, Lock-In, and Carrier
   Tracker):
   ```
   w         = 2 * pi * f_notch_hz / 12000
   step      = exp(j * w)
   alpha     = 1 - exp(-2 * pi * half_width / 12000)   (half_width = (pitch + f_notch) / 36)
   predicted = estimate * step
   err[n]    = x[n] - predicted
   estimate  = predicted + alpha * err[n]
   H(f)      = (1 - r) / (1 - (1 - alpha) * r),  where r = step * exp(-j * 2 * pi * f / 12000)
   ```
   - **Advantages**: Places ONE surgical zero at the exact interferer beat frequency
     with ZERO mirror image on the other side of the dial; prevents a nearby strong
     heterodyne from hijacking AFC or carrier lock; adjustable in `-25 / -5 / +5 / +25 Hz`
     fine steps across `-500 .. +500 Hz`; leaves the RF spectrum and S-meter unaffected;
     and its exact complex response is rendered live on the `|H(f)|` Filter Mini-CRT!

2. **Automatic Coherent-Primed Detector Spur Notch (`dsp_update_spur_notch` in `dsp_pipeline.odin`)**:
   - When `SPUR REJ` is ON, every FFT hop inspects `+/- 22` bins (`~+/- 161 Hz`)
     around the tuned dial for the strongest radiometer-flagged steady spur.
   - Places a narrow `half_width = 5 Hz` single-sided `Complex_Notch` strictly on
     the **detector/lock-in branch** (`filt_iq` after feeding `nr_iq` to audio),
     so the operator still hears the honest, natural band audio while neighboring
     keyed CW signals remain cleanly decodable!
   - **Cold-Start Priming**: On initial engagement, `spur_notch.estimate` is primed
     with a `1,024`-sample coherent average of `lockin_buf` at the spur frequency
     so the notch starts already converged and cannot turn a strong steady tone into
     a fake dit transient. Only if the tracker was previously locked within `5 Hz`
     of that rejected tone are the tracker/decoder reset.

3. **High-Q Audio Peak Filter (`APF`)**:
   Resonant peaking biquad (`+11 dB` gain, `Q = 4..24`) centered at `cw_pitch_hz`.
   Spotlights weak CW tones acoustically without claustrophobic filter skirts.

4. **Normalized LMS Automatic Notch Filter (`ANF`)**:
   48-tap leaky NLMS adaptive line canceller (`delay D = 16`, `mu = 0.025`,
   `leak = 0.0004`) canceling steady interfering heterodynes by `25-35 dB` (defaults
   OFF so very slow QRS dashes are never notched).

5. **Asymmetric-Slew Soft-Knee Hang CW AGC (`cw_agc_process`)**:
   Fast envelope attack (`1.5 - 4 ms`), configurable hang (`80 - 500 ms`), soft
   noise knee (`noise_knee = 0.0015`, `target_level = 0.42`, max gain `210x`),
   **asymmetric gain slew** (`slew = 0.065` when pulling gain down on signal return
   vs `slew = 0.004` when bringing gain back up), and smooth `0.88 * tanh(out / 0.88)`
   ceiling. Fast pull-down protects ears from sudden strong stations while gentle
   upward slew eliminates harsh inter-character noise pumping.

---

## 6. Deep Integration Sub-Noise Radiometer & 3-Rule RFI / Comb Discriminator (`weak_signal.odin`)

### 6.1 Warm-Up Normalized Exponential Integration & Overlap-Corrected `M_eff`

Each `32,768`-pt Blackman-Harris FFT frame at `240 kSPS` with 75% overlap arrives
every `dt = 8192 / 240000 = 0.034133 s` (~`29.30` frames/sec). In a pure noise
bin `k`, linear power `P_inst[k]` is exponentially distributed (`Mean = StdDev = mu_noise`).

For a user-selected integration window `T_int` (`0.5s`, `1s`, `2s`, `5s`, `10s`,
`30s`, `60s`), `Band_Radiometer` uses **warm-up normalized exponential weights**:

```
  retain      = exp(-dt / T_int)       (0.0 when Int_Off)
  weight_sum  = 1 + retain * weight_sum
  weight_sq   = 1 + retain * retain * weight_sq
  alpha       = 1 / weight_sum

  P_int[k]    = (1 - alpha) * P_int[k]    + alpha * P_inst[k]
  P_int_sq[k] = (1 - alpha) * P_int_sq[k] + alpha * P_inst[k]^2
```

- **Why Warm-Up Normalization?** Standard EMA initialized to `P_int = P_0` with
  fixed `alpha = 1 - exp(-dt / 60)` leaves the very first noisy FFT frame holding
  `85%` of total weight even 10 seconds into a 60-second integration! Tracking
  `weight_sum` starts at `alpha = 1, 1/2, 1/3, ...` and smoothly transitions into
  exact exponential decay so sensitivity climbs immediately from frame 1.
- **Overlap-Corrected Effective Frames `M_eff`**: Adjacent 75%-overlapped
  Blackman-Harris windows share correlated power, so the true variance reduction is
  modeled accurately by:
  ```
  independent = (weight_sum * weight_sum) / weight_sq
  M_eff       = max(1.0, independent / (1.0 + 0.43 * retain))
  Delta_SNR   = 5 * log10(M_eff)
  ```
  Notice the factor of `5` (non-coherent square-law averaging): doubling integration
  time gives `+1.5 dB` of extra detection sensitivity on top of the `+22.3 dB`
  narrow-bin FFT gain.

### 6.2 Subsampled 64-Guard-Bin Median Noise Floor, Adaptive Threshold & Pre-Filter PSD

Rather than a local mean (which can be pulled up by strong adjacent CW stations
or main-lobe skirts), `local_noise_power()` takes the **exact median of 64
subsampled guard bins** spaced 3 bins apart on both sides of the test cell,
strictly excluding the central `+/- 12` bins (`+/- 88 Hz`) so CW keying sidebands
never bias the floor:

```
  For j = 0 .. 31:
    delta = 13 + 3 * j          (offsets +/- 13, 16, 19, ..., 106 bins)
    sample P_int[bin - delta] and P_int[bin + delta]
  raw_median = median(64 training bins)
```

For averaged exponential powers, the sample median has a known finite-`M_eff`
downward bias (`ln(2) = 0.6931` at `M_eff = 1`, approaching `1.0` as `M_eff -> inf`).
`radiometer_update` computes a shared unbiased floor per `12`-bin group:

```
  bias        = 1.0 - (1.0 - ln(2)) / M_eff
  mu_noise    = raw_median / bias
  sigma_scale = 1.0 / sqrt(M_eff)
  sigma_noise = max(mu_noise * sigma_scale, 1e-22)
  Z[j]        = (P_int[j] - mu_noise) / sigma_noise
```

**Heavy-Tail Adaptive Threshold & Exact Window Membership**:
- Short averages (`small M_eff`) follow Gamma/Chi-square distributions with heavier
  upper tails than a Gaussian, while very long averages (`60 s`) have tiny `sigma`
  where even tiny analog passband ripples could exceed a fixed `Z`. The threshold
  adapts cleanly across both regimes:
  ```
  z_thresh = max(6.0 + 14.0 * sigma_scale, 0.24 / sigma_scale)
  ```
  (Verified in Test 9: **0 false stations** over 10 seconds of pure noise at `60 s`
  integration, while detecting `-16.5 dB` Cape Town at **`Z = 18.5`** in Test 4!)
- Each local maximum (`+/- 4` bins) is refined via parabolic log-power interpolation
  (`peak_bin_offset`), tested against the half-open window `cw_start_hz <= freq_hz < cw_end_hz`
  (so a carrier just inside the band edge whose nearest integer bin lies outside is
  still accepted — verified across 64 edge checks in `cw_station_limits`!), and
  excludes residual Zero-IF LO DC only within `+/- 12 Hz` (`reject_lo_dc`).
- **Pre-Filter Wide-Spectrum Noise PSD (`e.noise_psd`)**: On every FFT hop in
  `dsp_pipeline.odin`, the instantaneous guard-bin median around the tuned bin
  gives an exact, channel-filter-independent noise power spectral density:
  ```
  psd_inst  = local_noise_power(fft_power, bin) / (ln(2) * BAND_BIN_HZ * win_enbw)
  noise_psd = 0.80 * noise_psd + 0.20 * psd_inst
  ```
  This single clean reference drives `Spectral_NR`, `Carrier_Tracker`, and
  `Coherent_CW_Enhancer` without ever being distorted by narrow channel filtering!

### 6.3 Three-Rule External RFI / Spur / Comb Discrimination & Clean-Shoulder Fallback

Real urban HF antennas encounter three distinct classes of interference. When
`SPUR REJ` is enabled (and `M_eff > 20`), `Band_Radiometer` runs three
complementary discriminators while keeping 100% of keyed CW intact:

1. **Rule 1 — Single Steady Unmodulated Birdie**:
   A constant unmodulated carrier in complex Gaussian noise with integrated bin
   ratio `R = P_int / mu_noise` has theoretical fractional standard deviation
   `mod_steady(R) = sqrt(2 * R - 1) / R`, whereas On-Off Keyed CW fluctuates deeply
   (`mod_idx ~ 0.80 .. 1.25`). Any narrow peak (`shoulder >= 1.19x`) with `R >= 8.0`
   (`+9 dB`) and:
   ```
   mod_idx = sqrt(max(P_int_sq - P_int^2, 0)) / P_int
   mod_idx < clamp(1.30 * sqrt(2 * R - 1) / R, 0.24, 0.48)
   ```
   is marked in `is_steady_spur[k - 3 .. k + 3]`.

2. **Rule 2 — Periodic Arithmetic RFI Comb (USB 2.0 / SMPS Harmonics)**:
   Collects up to `96` narrow non-CW peaks (`R >= 6.0`, `mod_idx < 0.78`) and checks
   all pairwise spacings `500 Hz <= P <= 40,000 Hz`. Whenever `>= 4` peaks fall on
   an arithmetic lattice `f_i + m * P` (`|m| <= 24`, residual `<= 25 Hz`), all
   matching comb teeth are flagged in `is_steady_spur`.

3. **Rule 3 — Fractional-kHz Repeated-Offset Histogram Voter (`mark_repeated_offsets`)**:
   Some switched-mode / clock RFI generates a whole family of weak, time-varying
   sidebands at the exact same fractional-kHz offset across many successive kHz
   (e.g. `-11008, -10008, ..., -2008 Hz`), where individual teeth fall below `R = 6`
   or vary in amplitude just like keyed CW!
   - Collects all narrow local maxima (`Z >= 6`, `P_int >= 1.5 * mu_noise`, shoulder
     `>= 1.19x`) across the full analysis span and computes `offset = round(f) mod 1000`.
   - **Round-kHz CW Protection**: Explicitly skips `offset < 5` and `offset > 995`
     because amateur CW operators frequently call on exact round kHz frequencies!
   - Counts histogram votes in a 5 Hz window `[offset - 2 .. offset + 2]` and flags
     only statistically overwhelming clusters:
     ```
     expected = total_peaks * 5 / 1000
     required = max(8, ceil(expected + 6 * sqrt(expected)))
     ```
   - Verified in Test 15: rejects all 10 time-varying comb teeth at `...008 Hz`
     while preserving both a round-kHz CW signal (`+1000 Hz`) and an unrelated CW
     signal (`+2337 Hz`), and cleanly bypasses when `SPUR REJ` is turned OFF!

4. **Asymmetric Clean-Shoulder Neighbor Protection**:
   Normally, broadband urban noise humps are rejected by requiring
   `P_int[k] >= 1.19 * 0.5 * (P_int[k - 6] + P_int[k + 6])`. However, on a crowded
   band a rejected steady tone can land right on `k - 6` or `k + 6` (`~44 Hz` away
   from a real keyed CW station!). When `SPUR REJ` is ON and exactly ONE shoulder
   bin is flagged in `is_steady_spur`, the radiometer substitutes
   `shoulder = max(noise_mu[k], P_int[clean_side])` — verified in `cw_beside_steady_tone`
   to recover CW sitting directly beside a `+20 dB` steady tone on either side!

---

## 7. Decoupled Weak-Signal Engine: 16-Core Lock-In Bank, Non-Causal `Carrier_Tracker`, Periodic-Hann MMSE-LSA & Causal Audio Enhancer

A major architectural evolution in CW-285K is the strict separation between the
**causal monitor audio path** (low latency, natural sound) and the **non-causal
centered text-detection path** (`carrier.odin`, ~0.48 s look-ahead, mathematically
immune to STFT denoising artifacts and audio AGC pumping).

### 7.1 Stage 1: 16-Core Parallel 151-Channel Lock-In Hint Bank (`Ultra9_Lockin_Pool`)

Every `21.33 ms` (`256` samples at `12 kHz`), up to `16` worker threads evaluate
151 fine frequency hypotheses `f_m = -150, -148, ..., +150 Hz` (`2 Hz` step) over
a `1,024`-sample (`85.33 ms`) window split into two symmetrically Hann-windowed
`512`-sample (`42.67 ms`) halves:

```
  C1(f_m)    = (1 / 512) * sum(n = 0 .. 511)    w_hann[n]       * x[n] * exp(-j * 2*pi*f_m*n / 12000)
  C2(f_m)    = (1 / 512) * sum(n = 512 .. 1023) w_hann[n - 512] * x[n] * exp(-j * 2*pi*f_m*n / 12000)
  R_coh(f_m) = Re(C1(f_m) * conj(C2(f_m)))      (kept UNRECTIFIED so noise averages to exact 0.0!)
  coh_avg[m] = 0.985 * coh_avg[m] + 0.015 * R_coh(f_m)
```

- Search is clamped strictly inside the active passband `[-lim .. +lim]` where
  `lim = clamp(BW / 2 + |PBT|, 24, 146) Hz`, using in-band background RMS (`|ch - best| > 8`)
  so stopband zeros can never inflate `z_peak`.
- **Role**: Drives the live 151-channel Lock-In Bank CRT visualizer AND supplies
  a `1.5x` confirmation hint (within `5 Hz`) to `Carrier_Tracker.carrier_acquire`.

### 7.2 Stage 2: Non-Causal Centered `Carrier_Tracker` (`carrier.odin`)

`Carrier_Tracker` consumes **pre-NR, post-manual-notch, post-spur-notch linear
filtered IQ**, decimating by 10x (`105`-tap Kaiser decimator, `fc = 0.05`,
`beta = 9.5`) down to **`TRACK_RATE = 1,200 Hz`**. It maintains a **3.0-second**
(`TRACK_HISTORY = 3,600` samples) ring buffer and runs every **`TRACK_HOP = 48`
samples (`40 ms`)**, emitting soft key decisions for the centered `40 ms` window
at `TRACK_CENTER = (1200 - 48) / 2 = 576` samples (`0.48 s` look-ahead inside the
latest `1.0 s` frame).

#### A. Coherent Line Acquisition (`carrier_acquire`)
- **Adaptive Integration Window (`1.0 s` vs `3.0 s`)**: Uses `1.0 s` (`1,200`
  samples) when already locked to a solid signal (`carrier_density >= 180 Hz`) for
  agile drift tracking, and automatically widens to the full `3.0 s` (`3,600`
  samples) when acquiring OR copying weak carriers (`carrier_density < 180 Hz`) —
  trading slight drift tolerance for **`+4.8 dB` extra coherent acquisition gain**
  while keeping the decision delay completely unchanged!
- Applies a short cosine edge taper (`taper = min(96, len / 6)`) to suppress
  spectral leakage without throwing away the first or last Morse mark, zero-pads
  to `TRACK_N = 4096` (`df = 1200 / 4096 = 0.29296875 Hz/bin`), and runs a
  complex128 FFT.
- **Pre-Filter Wide-Spectrum Noise Reference**: Expected single-bin noise power is
  anchored strictly to the wide pre-channel-filter `noise_psd`:
  ```
  ref = max(noise_psd * 1200 * sum(w[n]^2), 1e-22)
  ```
  A narrow `25 Hz` channel filter can therefore NEVER fool the tracker into locking
  onto filtered noise!
- **Peak Selection & Hysteresis**: Searches local maxima strictly inside
  `[max(PBT - BW/2, -150) .. min(PBT + BW/2, +150)]` with parabolic sub-bin
  interpolation, dial-proximity weighting, and continuity preference:
  ```
  value = c / (1 + (f / 45)^2)
  if locked and |f - t.hz| < 3 Hz:          value *= 3.0
  if lockin_pool locked and |f - pool_f| < 5 Hz: value *= 1.5
  ```
  Locks when `strength = c / ref >= 23` (or stays locked near `t.hz` down to
  `strength >= 9`, with an `8`-hop = `320 ms` hold counter across pauses). Frequency
  updates smoothly via `t.hz += (hz - t.hz) * clamp(strength / 400, 0.04, 0.45)`.
  On loss of lock, `t.filled` is clamped back to `1.0 s` so expanding the search
  window back to `3.0 s` can never falsely reacquire stale IQ from an ended QSO!

#### B. Constant-Delay Prefix-Sum Matched Filter & Robust Level Tracking (`carrier_decide`)
- De-rotates the latest `1.0 s` (`1,200` samples) by `-t.hz` and computes complex
  prefix sums `prefix[0 .. 1200]`:
  ```
  prefix[n + 1] = prefix[n] + ring[n] * exp(-j * 2 * pi * t.hz * n / 1200)
  ```
  Any centered boxcar matched filter of arbitrary width `W` evaluates in `O(1)` via
  `z = (prefix[n + W] - prefix[n]) / W` with **constant delay independent of WPM**!
- **Short-Probe 90th-Percentile Key-Down Level Tracker**: Computes mean power over
  `const_probe = 18` samples (`15 ms`, stepped every `6` samples = `5 ms`) so even
  `20 ms` dits at `60 WPM` survive cleanly during acquisition from a `20 WPM` prior!
  Subtracts noise-quantile bias from `p90`:
  ```
  noise = noise_psd * 1200
  amp   = max(sqrt(p90) - 0.56 * sqrt(noise / 18), sqrt(1.1 * noise / 18))
  ```
  Tracks upward briskly (`0.35`), decays gently (`0.09`), and includes a sustained
  downward fade release (`low_hops > 10` when `p90 > 4 * noise / 18`) so a loud
  first mark never permanently mutes a subsequent faded message.
- **Normal / Acquiring Regime**: Computes centered matched filter with width
  `clamp(0.84 * dot, 14, 176)` (capped at `46` while acquiring and `20`/`36` on
  strong signals for razor-sharp edges), reference carrier phasor
  `ref = prefix[1200] / |prefix[1200]|`, phase-safe fallback
  `level = max(Re(z * conj(ref)), |z| - 1.6 * sigma)` when weak (handling keyers
  that restart oscillator phase or auroral flutter!), and outputs smooth logistic
  probability:
  ```
  sigma     = sqrt(noise / (2 * width))
  threshold = max(0.48 * t.peak, 2.12 * sigma)
  scale     = max(0.09 * t.peak, 0.36 * sigma)
  P_key     = 1 / (1 + exp(clamp((threshold - level) / scale, -20, 20)))
  ```

#### C. Half-Dit-Rate Cyclostationary Rhythm Line Detector (`carrier_clock`)
When a signal is weak (`weak = t.peak^2 < 9 * noise / 18`) and either locked on
speed or deep (`deep = t.peak^2 < 200 * noise_psd`), `carrier_decide` switches to
global sequence decoding backed by an independent **cyclostationary rhythm clock**:
- **Key Observation**: In regular Morse code, marks (1 or 3 units) and spaces
  (1, 3, or 7 units) all have **odd** integer unit lengths. Consequently, every new
  mark starts an **even** number of units after the previous mark start — so BOTH
  dots AND dashes add constructively in phase at **half the dit rate**
  `f_clock = 1 / (2 * T_dit)`!
- `carrier_clock` projects up to `3.0 s` of de-rotated baseband IQ onto `ref`,
  subtracts DC, executes a `4096`-pt FFT (`df = 0.293 Hz/bin`), smooths normalized
  line power across bins `7..86` (~`5 .. 60 WPM`, `alpha = 0.035`), and searches
  within `+/- 7%` of the current `dot` rate.
- If a prominent spectral line (`peak >= 7`) is found, parabolic interpolation
  measures `unit = 1200 / (2 * f)` (used when `AUTO WPM` is ON), extracts frame-referenced
  `phase`, and computes a bounded soft prior `weight` (`0 .. 3`). If keying is
  irregular (straight key / hand fist) or the rhythm line is weak (`peak < 7`),
  `weight = 0` — leaving all mark/space edge times completely unconstrained!

#### D. Weak-Signal Semi-Markov Dynamic Programming / Viterbi MAP Sequence Detector (`carrier_sequence`)
Instead of deciding every noisy sample independently, `carrier_sequence` finds the
**maximum a posteriori (MAP) sequence of alternating marks and spaces** across the
entire 1-second frame at `stride = 3` (`2.5 ms` edge quantization, `N = 400` steps):
1. Precomputes cumulative Gaussian log-likelihood ratio of a constant-amplitude
   coherent mark versus pure noise, plus optional clock-phase alignment:
   ```
   amp         = sqrt(max(t.peak^2 - 0.40 * noise / 18, 0.55 * noise / 18))
   u           = dot / 3
   proj[k]     = Re(prefix[3*k] * conj(ref))
   evidence[k] = (2 * amp / noise) * (proj[k] - 0.50 * amp * (3 * k))
   edge[k]     = weight * cos(phase + pi * k / u)
   ```
2. Runs exact semi-Markov dynamic programming over states `0` (space) and `1` (mark)
   for run lengths `1 .. 7*u`:
   ```
   units   = length / u
   miss    = min(|units - 1|, 0.75 * |units - 3|)
   penalty = min(9.0, 20.0 * miss^2)           (0 at frame boundaries j=0 or k=N)

   Mark transition (0 -> 1 over [j, k]):
     score_mark = score[j][0] + (evidence[k] - evidence[j]) - penalty - 2.0
                  - (weight - edge[j]) [if j > 0]
                  - (weight + edge[k]) [if k < N]

   Space transition (1 -> 0 over [j, k]):
     if units > 4: penalty = min(penalty, 2.0 * (units - 7)^2)
     score_space = score[j][1] - penalty
   ```
   - **Indefinite Pause Support**: For `k > 7 * u`, a `long_pause` pointer allows
     idle spaces longer than 7 units at zero additional penalty.
   - **Continuous Carrier Safeguard**: If a mark extends past `4 * u`, extending
     state `1` incurs zero duration penalty (`score[k-1][1] + delta_evidence`) so
     a steady tuning tone is never chopped into imaginary dashes!
3. Backtracks from `k = N` and writes the optimal binary decision (`0` or `1`)
   into `t.decisions[0 .. 47]` for the centered `40 ms` window!

- **Advantages**:
  - Integrates coherent energy across complete `3 * T_dit` dahs and rejects brief
    noise spikes/dropouts that would flip a per-sample threshold.
  - Soft quadratic penalties respect hand-keyed timing jitter while strongly
    stabilizing weak `-9` to `-14 dB` DX decoding.
  - Runs at `1,200 Hz` every `40 ms` (`N = 400`), keeping CPU cost minimal.
- **Disadvantages**:
  - Adds `~0.48 s` visual text-decode latency (deliberately NOT applied to speaker
    audio, which stays causal!).

### 7.3 Stage 3: Periodic-Hann COLA STFT Ephraim-Malah MMSE-LSA Spectral NR (`weak_signal.odin`)

For natural radio listening (`MMSE NR` / `COHERENT + MMSE`), a `512`-pt `complex128`
overlap-add STFT (`hop = 128`, 75% overlap, `.Periodic_Hann` analysis and synthesis,
`ola_scale = 2 / 3`) runs at `12,000 Hz` (`df = 23.4 Hz/bin`).

**Critical Improvement — Pre-Filter Wide-Spectrum Noise Calibration**:
Estimating noise by averaging bins inside an already-filtered `100 Hz` CW passband
severely underestimates noise because 98% of the `12 kHz` FFT bins are empty
stopband! `spectral_nr_process` instead computes exact expected in-band FFT bin
noise directly from `e.noise_psd`:

```
  bin_noise = max(noise_density * 12000.0 * win_pow, 1e-24)
  gamma[k]  = clamp(|Y[k]|^2 / bin_noise, 0.01, 200.0)
  xi[k]     = clamp(0.96 * (G_prev[k]^2 * gamma_prev[k]) + 0.04 * max(gamma[k] - 1, 0), 1e-4, 200.0)
  v[k]      = (xi[k] / (1 + xi[k])) * gamma[k]
  g_min     = 10^(-(6.0 + 22.0 * strength) / 20.0)
  G_lsa[k]  = clamp((xi[k] / (1 + xi[k])) * exp(0.5 * E1(min(v[k], 30.0))), g_min, 1.0)
  G_out[k]  = 1.0 + strength * (G_lsa[k] - 1.0)
```

- **Verified Performance (Test 12)**: Exact **`1.40e-15`** bypass reconstruction
  error and **`-12.6 dB`** pure-noise attenuation at `strength = 0.9`, with zero
  impact on text decoding (Branch C runs on pre-NR IQ!).

### 7.4 Stage 4: Causal Low-Latency Monitor Audio Enhancer (`Coherent_CW_Enhancer`)

While `Carrier_Tracker` decodes text non-causally (`~0.48 s` look-ahead),
`coherent_enhancer_step` keeps monitor audio causal and aligned with `STFT_N = 512`
(`42.67 ms`) latency using `AUDIO_MATCH_RING = 2048` rings (`audio_ring`, `mixer_ring`):
- When `COHERENT AFC TRACK` is ON, `track_nco` mixes the locked carrier offset
  `-t.hz` to exact `0 Hz` (leaving audio at exact `cw_pitch_hz`); when OFF, the
  operator hears raw received pitch/drift while the decoder still tracks `t.hz`!
- An `O(1)` sliding complex boxcar (`want = clamp(0.65 * 12000 * 1.2 / wpm, 128, 960)`,
  automatically tightened to `0.35 * 12000 / |t.hz|` if AFC is OFF and `|t.hz| > 5 Hz`)
  computes narrowband coherent audio `z`.
- A smooth `4.5 ms` live envelope `regen_env` drives gating and regeneration —
  strictly forced to **`0.0` whenever unlocked** so an empty noise channel NEVER
  generates fake regenerated tones — with a smooth `10 ms` lock-engage crossfade
  `blend`:
  1. **`1. RAW FILTERED (OFF)`**: `real(nr_filtered_iq * bfo)` — pure linear/MMSE
     monitor audio, ideal for wide pileups.
  2. **`2. DEEP COHERENT + MMSE-LSA`**: Crossfades `raw` into
     `real((0.65 * z + 0.35 * nr_filtered_iq * delayed_mix) * bfo) * (0.25 + 0.75 * regen_env)`
     when locked — preserving natural HF character while gaining clarity.
  3. **`3. BY-EAR ULTRA REGEN (SUB-NOISE)`**: Blends clean regenerated BFO tone
     `real(bfo) * regen_env * max(2 * t.peak, 0.20)` with coherent matched audio
     `real(z * bfo) * (0.12 + 0.88 * regen_env)` via the `REGEN MIX` knob!

---

## 8. Automatic Adaptive Joint Mark-and-Space Morse Decoder & Double-Paddle Key (`morse_decoder.odin`)

### 8.1 Hysteresis + Edge-Start Timestamped Adaptive Debounce

Converting soft key decisions `key_prob` into unbiased mark and space durations
uses Schmitt hysteresis (`ON >= 0.60`, `OFF <= 0.40`) plus adaptive persistence
debouncing:

```
  During acquisition (auto_wpm and on_hist_count < 4):
    if key_down: debounce = clamp(0.08 * state_dur_sec, 0.006, 0.026)
    else:        debounce = 0.006 s
  After speed lock:
    debounce = clamp(0.27 * dit_sec, 0.006, 0.040)
```

**Unbiased Edge-Start Timestamping**:
When a state change has persisted for `pend_dur_sec >= debounce`, the decoder
commits the edge retroactively to when the run actually began:

```
  completed_duration = state_dur_sec - pend_dur_sec
  state_dur_sec      = pend_dur_sec
```

Even when `debounce` changes dynamically as `dit_sec` adapts from `20 WPM` to
`5 WPM` or `60 WPM`, subtracting `pend_dur_sec` guarantees **0.0 ms timing bias**
on both marks and spaces!

### 8.2 Joint Mark-and-Space Grid-Search WPM Clock (`morse_fit_clock`, 5 - 60 WPM)

A classic weakness of mark-only clustering decoders is a run of all-dashes (e.g.
`O`, `M`, `0`, `T`) where no short marks exist to anchor `T_dit`, or single static
crashes that skew arithmetic averages. `morse_fit_clock` solves both by jointly
scoring the last `DURATION_HIST_LEN = 16` paired `(on_hist[k], off_hist[k])` mark
and following-space durations across all 111 candidate speeds `5.0 .. 60.0 WPM`
(`0.5 WPM` grid, `u = 1.2 / wpm`):

```
  For each candidate wpm in 5.0, 5.5, ..., 60.0 (u = 1.2 / wpm):
    score = 0
    For j = 0 .. n-1 (newest first):
      m        = on_hist[k] / u
      mark_err = min(|m - 1|, |m - 3| * 0.6)
      cost     = min(mark_err^2, 0.65)            (capped -> immune to static crashes!)
      if off_hist[k] > 0:
        g         = off_hist[k] / u
        space_err = min(|g - 1|, |g - 3| * 0.55)
        cost     += min(space_err^2, 0.10 if g > 3 else 0.50)
        if g >= 2: cost += 0.04
      score += cost * (1.0 if j < 6 else 0.35)    (recency weighting!)
    if n >= 5:
      score += 0.2 * min(|wpm / prev_wpm - 1|, 1.0)  (mild continuity prior)

  confidence = clamp(1 - best_score / (0.25 * n), 0, 1) * min(1, n / 8)
```

- **Why This Design Excels**:
  - Even on a string of all dashes, `1`-unit intra-character spaces (`g = 1`) pin
    down the exact WPM!
  - Hard residual caps (`0.65` on marks, `0.50` on short spaces) make the fitter
    immune to stray QRN glitches or missed edges.
  - Capping space error at `0.10` for `g > 3` allows **Farnsworth extended spacing**
    (fast characters with wide gaps, e.g. 30 WPM at `1.8x` spacing in Test 8) to
    track the true character speed without dragging WPM down!
  - Verified in Test 8: exact automatic WPM convergence across `5, 10, 15, 20, 32,
    45, 60 WPM` (all matching true speed to `0.0 WPM` error under jitter & mid-dah
    fades!).

### 8.3 Deferred Initial Playback, Independent Farnsworth/Contest Spacing & Auto-Reset

- **Deferred Initial Mark Replay (`pending`)**: While `auto_wpm` has seen fewer
  than `4` marks, marks and their gaps are buffered in `(on_hist, off_hist)` rather
  than misclassified with a stale 20 WPM prior. Once 4 marks arrive (or a pause
  `>= max(0.30 s, 2 * T_dit)` occurs), `morse_emit_pending` replays them in exact
  order with their original character/word gaps, filtering gross duration outliers
  outside `[0.36 * T_dit, 4.8 * T_dit]` and classifying `>= 2 * T_dit` as DAH.
- **Independent Character & Word Spacing (`spacing`, `gap_count`)**:
  - Character boundary fires at `units >= 1.95`.
  - Word boundary uses the *prior* spacing estimate so a long word gap cannot
    retroactively merge two callsigns:
    ```
    if gap_count == 0:        word_gap = 6.0
    else if spacing < 1.15:   word_gap = 4.25 * spacing   (handles compact 4.7-unit contest gaps!)
    else:                     word_gap = 4.90 * spacing   (handles Farnsworth extended gaps!)
    ```
  - Only *completed* inter-character gaps (`1.95 <= units < word_gap`) update
    `spacing` (`scale = clamp(units / 3, 1.0, 3.0)`, EMA `0.25`), never idle
    silence or word pauses.
- **Silence Auto-Reset**: After `max(4.0 s, 12 * T_dit * spacing)` of quiet,
  `morse_decoder_reset_timing` resets timing cleanly for the next calling station.
- **Callsign / Maidenhead Extraction & Portable Protection**:
  Validates ITU amateur callsign patterns (`[A-Z][0-9][A-Z]+`, `[A-Z][A-Z][0-9][A-Z]+`,
  `[0-9][A-Z][0-9][A-Z]+`, plus portable prefixes/suffixes like `CT/DL1ABC`, `W1AW/P`),
  resets `last_grid_len` when a new callsign arrives, and protects portable stations
  during online registry upgrades (`morse_apply_online_lookup` skips overwriting a
  contact's explicit on-air Maidenhead grid whenever the registered home address is
  `>= 250 km` away!).

### 8.4 Animated WWII Double-Paddle Iambic Key Physics

Every completed dit pushes `.Dit` (Left Brass Lever) and every dah pushes `.Dah`
(Right Brass Lever) into a `256`-entry event ring consumed at 60 FPS. Each paddle
lever runs an independent damped harmonic spring oscillator:

```
  accel = wn^2 * (target - pos) - 2 * zeta * wn * vel
  vel  += accel * dt
  pos  += vel * dt
  where wn = 58.0 rad/s, zeta = 0.60 (crisp mechanical brass bounce)
```

Contact closure triggers additive P1-green (`DIT`) or amber-green (`DAH`) sparks,
and clicking either paddle (or holding `Space`) keys a `4 ms` shaped manual test
sidetone directly into the audio pipeline.

---

## 9. World Map, Maidenhead Locators, Lisbon Geodesics, Online Registries & Solar Greyline (`world_map.odin`)

### 9.1 Maidenhead Grid Parsing & Encoding

Every decoded space-delimited token is tested against strict ITU/IARU Maidenhead
syntax: 4-char `[A-R][A-R][0-9][0-9]` (`2 deg` lon x `1 deg` lat) or 6-char
`[A-R][A-R][0-9][0-9][a-x][a-x]` (`5'` lon x `2.5'` lat):

```
  lon_min = (c0 - 'A') * 20.0 - 180.0 + (c2 - '0') * 2.0  [+ (c4 - 'A') * (2.0 / 24.0)]
  lat_min = (c1 - 'A') * 10.0 -  90.0 + (c3 - '0') * 1.0  [+ (c5 - 'A') * (1.0 / 24.0)]
```

`latlon_to_maidenhead` performs the inverse mapping to 6-char cells whenever an
online registry returns exact coordinates without a grid square.

### 9.2 Great-Circle Distance, Azimuth & Curved SLERP Arc from Lisbon (`IM58kr`)

Origin: **Lisbon, Portugal** (`lat1 = +38.7223 deg`, `lon1 = -9.1393 deg`,
`R_earth = 6371.0088 km`):

```
  Haversine Short-Path Distance:
    a = sin((lat2 - lat1) / 2)^2 + cos(lat1) * cos(lat2) * sin((lon2 - lon1) / 2)^2
    c = 2 * atan2(sqrt(a), sqrt(1 - a))
    short_path_km = R_earth * c
    long_path_km  = 2 * pi * R_earth - short_path_km

  Initial Forward Azimuth Bearing from Lisbon:
    y = sin(lon2 - lon1) * cos(lat2)
    x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(lon2 - lon1)
    bearing_deg = (atan2(y, x) * 180 / pi + 360) mod 360

  3D Spherical Linear Interpolation (96-Point Curved Geodesic):
    P1 = (cos(lat1)*cos(lon1), cos(lat1)*sin(lon1), sin(lat1))
    P2 = (cos(lat2)*cos(lon2), cos(lat2)*sin(lon2), sin(lat2))
    omega = acos(clamp(dot(P1, P2), -1.0, 1.0))
    P(t)  = (sin((1 - t)*omega)*P1 + sin(t*omega)*P2) / sin(omega)
    lat(t) = asin(P(t).z),   lon(t) = atan2(P(t).y, P(t).x)
```

Segments crossing the `+/- 180 deg` Pacific antimeridian (`|dlon| > 120 deg`) split
cleanly with zero spurious horizontal wrap lines.

### 9.3 Real-Time Solar Greyline, 1:50m Natural Earth Geometry & Async Online Registries

1. **Solar Greyline Terminator** (days `d` since J2000.0):
   ```
   g = (357.529 + 0.98560028 * d) mod 360
   L = 280.459 + 0.98564736 * d + 1.915*sin(g) + 0.020*sin(2*g)
   decl    = asin(sin(23.439 deg) * sin(L))
   sub_lon = (12.0 - utc_hours) * 15.0
   lat_terminator(lon) = atan(-cos(lon - sub_lon) / tan(decl))
   ```

2. **Embedded Natural Earth 1:50m Vector Binary (`world_geo_50m.bin`, 104 KB)**:
   Compiled directly into the executable via `#load("world_geo_50m.bin")` in a
   compact `WGEO` binary layout storing fixed-point centidegree `i16` coordinates
   (`0.01 deg` ~ `1.1 km`): **1,060 coastline rings (21,608 vertices)** and **388
   national borders (3,806 vertices)** = **25,414 vertices**, decoded on first use
   into a single cache-friendly slice and drawn with antimeridian-safe batched GPU
   polylines.

3. **Three-Tier TX Origin Resolution & Live-Only Async Official Registries**:
   - **Tier 1 (On-Air Maidenhead Grid)**: Immediate `[EXACT GRID]` plot.
   - **Tier 2 (Offline ITU Prefix + 18 NCDXF/IARU IBP Beacons)**: Immediate plot
     for every valid callsign (`callsign_to_origin`), matched against our 145+
     `WORLD_CITIES` Haversine database and stamped with real-time UTC date/time.
   - **Tier 3 (Async Official Online Registries, `ONLINE REG`)**: Active strictly
     in live SDRplay mode (`cfg.source == .SDRplay_Live`) on a dedicated background
     worker thread (`Callsign_Lookup_Engine`: 32-slot request/response queues,
     256-entry hit/miss cache, direct `os.process_exec` `curl` with 4 s timeout and
     no shell, pure Odin `core:encoding/json`):
     1. **HamDB** (`https://api.hamdb.org/v1/<CALL>/json/CW285K`)
     2. **Callook** (`https://callook.info/<CALL>/json` — official US FCC ULS mirror)
     3. **RadioID** (`https://radioid.net/api/dmr/user/?callsign=<CALL>`)
     4. **City Geocoding**: Local 145+ `WORLD_CITIES` match first, falling back to
        OpenStreetMap Nominatim (`limit=1`).
     - Upgrades contact city, state, country, 6-char grid, and Lisbon geodesic path
       while preserving any explicit on-air Maidenhead grid for portable stations
       operating `>= 250 km` from their registered home address!

---

## 10. WWII Signal Corps 4K GPU Rendering & Interactive Teleprinter (`gui_render.odin`, `gui_widgets.odin`, `gui_decoder_text.odin`, `gui_layout.odin`)

- **Native `3840 x 2160` Logical Canvas & Batched GPU Polylines**:
  Uses `sdl3.SetRenderLogicalPresentation(..., .LETTERBOX)` + `WINDOW_HIGH_PIXEL_DENSITY`
  and batched `SDL_RenderGeometry` thick triangle-quad polylines (128 segments per
  batch, `BLENDMODE_ADD` phosphor glow) plus a 6-size baked `stb_truetype` font atlas
  (`17 / 21 / 26 / 34 / 46 / 86 px`).
- **Calibrated `-dBm` Spectrum Rail & `34.1 ms/row` Timeline Waterfall**:
  - Live antenna calibration `P_dBm = P_dBFS - curr_gain_db + 6.0` (from SDRplay
    `GainChange` millidB atomic telemetry, `+6.0 dB` compensating 14-bit `/32768.0`
    normalization), `AUTO Y` 5 dB-quantized vertical framing, `FLR -XXX` live noise
    floor pointer, and right-side `ADC (dBFS)` ticks.
  - `1242 x 484` streaming RGBA32 waterfall scrolling at `34.13 ms/row` (`16.5 s`
    history), `+4.5 dB` noise gate, `+0..+36 dB` perceptual phosphor color curve
    (`p = t^0.90`, 4 palettes: `P1 PWR`, `P7 AMB`, `GOLD`, `Z-HEAT`), strong-signal
    CRT beam bloom (`norm > 0.38` and `> 0.72`), left `TIME (SEC)` ticks (`-03s..-15s`),
    and right live calibrated `PWR (-dBm)` colorbar legend.
- **Interactive Selectable, Scrollable & Copyable Decoded Text (`gui_decoder_text.odin`)**:
  - `Decoder_Text_View` maintains a GUI-thread copy of the decoded ASCII/prosign
    buffer (`MAX_DECODED_CHARS = 4096`) and computes **byte-range soft line wraps**
    (`DECODE_ROW_HEIGHT = 32 px`, breaking on spaces in the second half of a line)
    without ever injecting artificial `\n` characters or stripping spaces on copy.
  - **Pause-Only-View Isolation**: Whenever the operator drags a selection, double-clicks
    a word/callsign (e.g. `CT1ABC/P`, including slashes), or scrolls back with the
    mouse wheel (`decoder_view_held`), ONLY the text display freezes so incoming DSP
    snapshots or rolling-buffer trims cannot shift text under the cursor — RF
    reception, live Morse dot/dash stream, and background decoding continue uninterrupted!
  - Full keyboard & button support: `Ctrl+A` (select full 4096-char history including
    off-screen scrolled lines), `Ctrl+C` / `Ctrl+Insert`, `COPY` / `COPY ALL` button
    (using `sdl3.SetClipboardText` with `COPIED` / `COPY FAILED` 1.8 s status notice),
    and `GO LIVE` button (or `Esc`) to resume live tail following.
  - Shared identically between BOTH the normal receiver Teleprinter CRT AND the
    Expanded Big World Map (`W`) bottom monitor!
- **Operator Ergonomics & Sideband Consistency**:
  - Fine single-sided manual notch buttons (`-25 / -5 / +5 / +25 Hz`), `NB -/+`,
    `NR -/+`, `APF Q-/+`, `PBT -/0/+`, `AUTO WPM` (preserves current estimated WPM
    when toggling to manual!), dial-verified `ZERO-BEAT` (`snap.tune_freq_hz == cfg.tune_freq_hz`),
    and sideband-aware (`CW-U`/`CW-L`) mirroring on the spectrum passband cursor,
    151-channel Lock-In CRT, and Zero-Beat Lock Eye.
  - Monitor scope CRT accurately distinguishes **`MONITOR AUDIO (PRE-VOLUME)`**
    (causal) and **`KEY DECISION (DELAYED)`** (centered non-causal `Carrier_Tracker`).

---

## 11. Live Band Surveys, Band-Masked IQ Capture, Offline Replay & Verification Suites

### 11.1 Live Hardware RF Surveys (`survey_80m.odin`)

Four headless CLI modes exercise real SDRplay RSPdx / RSPdx-R2 hardware directly
on **Antenna A with Bias-T strictly OFF** (`require_port_a = true`, no audio device
or internet lookups, zero simulator fallback):

1. **`-survey-80m` (Dual-Channel Full 3.500 - 3.800 MHz Survey)**:
   - Places the hardware LO outside the band at `3.480 MHz` (`BW_1_536` = `1.536 MHz`
     IF BW, covering `+20 .. +320 kHz`) and runs **two simultaneous digital
     240 kSPS channels** (`3.500 - 3.650 MHz` and `3.650 - 3.800 MHz`) from Stage 1
     (`1.2 MSPS`) through dual `425`-tap Stage 2 decimators — eliminating any Zero-IF
     DC hole inside the 80m band!
   - Discards `1.0 s` of tuner settling, captures `30.0 s` (`7,200,000` complex128
     samples per channel, resetting cleanly on any USB gap), prints a 1 kHz mean
     power table, accumulates all peaks seen at 2-second checkpoints (catching
     stations that went QRT mid-capture!), releases the SDR hardware, and replays
     EVERY candidate in parallel (up to 8 CPU threads) at `100 Hz` Kaiser BW through
     the receiver's real NB, decimators, filter, `Carrier_Tracker`, and `Morse_Decoder`!
2. **`-survey-80m-cw`**: Runs the standard `80m` CW preset (`3.500 - 3.570 MHz`,
   `250 Hz`, `SPUR REJ` ON) for `30.0 s`, prints a side-by-side comparison of the
   station list before vs. after the repeated-offset comb discriminator, and replays
   every final station entry through the full `DSP_Engine`.
3. **`-survey-cw <priority | all | <band>>`**: Captures `30.0 s` across the 16
   Region 1 telegraphy windows (`CW_SURVEY_BANDS`, excluding `10m BCN` and `4m PT`,
   and tightening `630m` to `472-475 kHz`, `60m PT` to `5.3515-5.354 MHz`, `6m` to
   `50.030-50.100 MHz`, `2m` to `144.025-144.100 MHz`). `priority` covers
   `80m, 40m, 10m, 6m`. All requested bands are captured before CPU-intensive
   multi-threaded `100 Hz` replay begins.

### 11.2 Band-Masked Periodic-Hann `.cf32` Capture & Offline Replay (`cw_capture.odin`)

- **`-capture-cw <priority | all | <band>>`**: Saves `30.0 s` recordings into
  `reports/cw-<unix_timestamp>/` as `<band>.cf32` (`complex64` at `240 kSPS`) plus
  `<band>.txt` (verified header, hardware summary, and pre-mask candidate table
  including measured `noise_psd` — because re-estimating noise from zeroed-out
  outside bins after masking would bias the floor low!).
- **Strict Out-of-Band Masking (`cw_window_iq`)**: Because the ADC captures `6 MHz`
  and Stage 2 spans `240 kHz`, `cw_window_iq` strips every FFT bin outside the
  requested CW sub-band `[lo, hi)` BEFORE writing a single byte to disk, using
  `32,768`-pt `.Periodic_Hann` 50%-overlap analysis/synthesis (including boundary
  padding at both ends of the recording) with exact reconstruction weighting:
  ```
  gain[j] = w[j] / (w[j]^2 + (1 - w[j])^2)
  ```
  Verified in `cw_capture_filter` to preserve in-band phase and amplitude to
  `< -100 dB` residual while completely excising `+20 dB` out-of-window signals!
- **`-replay-cw <dir> [band]` & Startup-Surge Trimming (`cw_startup_samples`)**:
  Reads saved `.cf32` / `.txt` recordings offline and replays all candidates in
  parallel at `100 Hz`. To protect older recordings that captured initial tuner
  settling, `cw_startup_samples` compares the in-band median `8192`-pt FFT floor
  across three opening windows (`0`, `8192`, `16384` samples) against four
  steady-state windows (`0.50 s`, `0.75 s`, `1.00 s`, `1.25 s`) and trims the
  first `0.40 s` (`96,000` samples) ONLY if at least 2 of the 3 opening windows
  exceed the upper-middle (second-largest) steady-state floor by `> 8 dB`
  (`6.31x`) — ensuring a loud CW signal starting at `t = 0` is never mistaken
  for a broadband startup surge!

### 11.3 Comprehensive Automated Test Suites

1. **`make selftest` (`./cw_morse_code_receiver.exe -selftest` — 16 Tests)**:
   - Tests 1–7 (`dsp_pipeline.odin`): FFT/IFFT accuracy, 7-filter responses, Lisbon
     geodesics & cities, `-16.5 dB` sub-noise radiometer + `-9 dB` lock-in/decode/map,
     high-noise `+30 dB` 10m + spur rejection + `OH2B` callsign plot, 1:50m map &
     online JSON parsers, and 6 MSPS -> 240 kSPS spectral purity / SFDR proof.
   - Tests 8–16 (`cw_regression.odin`): WPM `5..60` + Farnsworth + compact contest
     gaps (Test 8), 10 s pure noise & tuning/reset state machine (Test 9), IQ-to-text
     under drift/QSB/impulses/blockers on `CW-U` & `CW-L` (Test 10), exact `-3.01 dB`
     FIR edges with PBT & 4m Stage-2 edge alias (Test 11), Periodic-Hann STFT COLA
     bypass & NR gain (Test 12), SDR callback gap splitting & all 18 band DC-avoidance
     checks (Test 13), end-to-end 6 MSPS signed `i16` IQ -> 48 kHz stereo audio
     (Test 14), fractional-kHz offset comb rejection & round-kHz protection (Test 15),
     and headless SDL3 dummy/software decoded-text drag/double-click/scroll/clipboard
     verification (Test 16).
2. **`make test-cw` (`odin test cw_morse_code_receiver` — `cw_bands_test.odin`)**:
   Runs headless (`dummy` video + `software` render) end-to-end injected 6 MSPS IQ
   tests across all 16 `CW_SURVEY_BANDS` + `4m PT` (via real GUI band-button click
   coordinates, stereo audio check, map contact check, normal & Big Map views),
   64 interpolated band-edge boundary checks, capture filter phase/rejection test,
   capture disk save/read/replay round-trip, CW-beside-steady-tone test, and
   startup-surge check.
3. **Optional Field Recording Verification (`cw_field_test.odin`)**:
   Enabled via `-define:CW_FIELD_DIR=<dir>` (and optional `-define:CW_AUDIO_DIR=<dir>`),
   replaying 12 multi-band field test cases (`80m`, `40m`, `10m`, `6m` across
   `50 / 100 / 250 Hz` BW) through the full DSP engine, stereo audio callback, and
   both GUI views + clipboard check without opening SDR hardware or desktop audio.

---

## 12. Master Trade-Off Table: Every Decision for Lower-dBm CW Decoding

| Technical Decision | Low-dBm Sensitivity Contribution | Primary Advantage | Primary Trade-Off / Limitation |
|---|---|---|---|
| **6.000 MSPS 14-Bit ADC Mode** | `+13.98 dB` oversampling (+2.32 ENOB to 16.32 bits @ 240 kHz) | Maximum RSP ADC bit depth + exact integer `/125` to 48 kHz audio | Higher USB data rate (~24 MB/s); front-end decimation CPU |
| **Analog IF `BW_0_600` (200k..5M)** | Protects MDS from adjacent broadcast IMD3 | Rejects strong out-of-band QRM before ADC on crowded bands | Narrower IF span than `BW_5_000` (still 2.5x wider than 240 kHz span) |
| **`EXTENDED_MIN_GR` + `LNA 0` + `-dBm` Cal** | Full RSPdx-R2 sensitivity (`0..59 dB` GR) | Maximum quiet-band MDS + live hardware-calibrated `-dBm` rail | High gain can overload on massive local antennas (use `HW AGC` or raise `GR`) |
| **55/425-Tap Front-End Kaiser Decimators** | Eliminates alias-folded noise & 4m band-edge aliases | `0.00005 dB` edge ripple to `+/-110 kHz`, `-104.4..-129.0 dBc` alias, `108.5 dB` SFDR | `425` taps on Stage 2 runs at `12.2x` RT on 1 core (down from `22.4x`, still huge margin) |
| **Per-Sample `gap_before` SPSC Ring** | Prevents phase jumps from corrupting coherent buffers | Zero FFT/decimator straddling across USB gaps or LO switches | Requires clean path reset at discontinuity boundaries |
| **Phase-Continuous Fine Tuning** | Preserves coherent lock & timing on small VFO steps | `1-45 Hz` tweaks rotate IQ history in place without dropping copy | Applies within `min(45 Hz, BW / 2)`; larger jumps reset channel path |
| **Linear DC Blocker + HW `IQenable = 1`** | Zero synthetic `-f0` mirror ghosts (`-189.5 dBc` purity) | Eliminates blind software IQ cross-coupling artifacts | Relies on SDRplay factory `IQenable = 1` for analog mixer balance |
| **Bandwidth-Adaptive FIR (`<= 2881` taps)** | True `25 Hz` & `50 Hz` selectivity (`0.003 dB` edge error) | Distinct ultra-narrow presets; `-90.0 dB` skirt even on Matched CW | Narrow `25 Hz` FIR adds `120 ms` constant linear group delay |
| **Single-Sided `Complex_Notch` (Manual + Spur)** | Excises adjacent carriers without mirror notch | Protects AFC & detector from nearby heterodynes/steady spurs | Narrow `5 Hz` auto spur notch applies only to detector (keeps speaker natural) |
| **64-Guard-Bin Median + Warm-Up Radiometer** | Unbiased local floor (`Z = 18.5` at `-16.5 dB`!) | Strong neighbors cannot pull up noise floor; fast warm-up from frame 1 | Non-coherent `5*log10(M_eff)` scaling; `30s/60s` windows fade slowly on QRT |
| **3-Rule RFI / Repeated-Offset Voter** | Rejects steady birdies, combs & weak fractional-kHz RFI | Protects round-kHz CW & CW right beside steady tones (`+/- 44 Hz`) | Requires `>= 8` fractional-kHz teeth to vote; `RFI CLN` display OFF by default |
| **Pre-Filter PSD Periodic-Hann MMSE-LSA** | Unbiased `-12.6 dB` noise reduction (`1.40e-15` bypass) | Exact COLA reconstruction; narrow filters never under-bias NR noise | Kept strictly on causal audio branch so nonlinear gains never affect decoder |
| **Non-Causal `Carrier_Tracker` (1s/3s FFT)** | `+4.8 dB` weak acquisition, pre-filter PSD immunity | Narrow filters cannot cause false noise locks; `~0.48 s` look-ahead | Adds `~0.48 s` visual decode latency (speaker audio remains causal!) |
| **Half-Dit `carrier_clock` + DP/Viterbi MAP** | Coherent sequence gain across whole dits & dahs | Suppresses weak-signal chatter while allowing hand-keyed leeway | Engages only in weak regime (`peak^2 < 9*noise/18`); favors single locked carrier |
| **Causal Lock-Gated `By-Ear Ultra Regen`** | **`+23 to +25 dB` audible SNR boost** | Crisp musical tone on buried DX; zero tone generation when unlocked | Tracks one carrier at a time; rare noise slips below `-14 dB` cliff |
| **Joint Mark/Space `morse_fit_clock`** | Locks `5..60 WPM` even on all-dash strings & QRN | Outlier-capped costs, Farnsworth + compact contest word-gap support | Holds first `< 4` marks during initial WPM acquisition before replaying |
| **Periodic-Hann `cw_window_iq` Capture** | `< -100 dB` in-band residual, zero out-of-band leakage | Stores pure CW-window `.cf32` files for repeatable offline replay | Pre-mask candidate `noise_psd` must be saved in `.txt` metadata |

---

## 13. Verified Benchmarks (`make selftest` & `make test-cw`)

Measured directly on the target **Intel Core Ultra 9 285K (24 cores, Linux x86_64)**
compiled with `odin build cw_morse_code_receiver -o:speed -microarch:native -lto:thin`:

- **[Test 1] 4096-pt `complex128` FFT/IFFT Round-Trip RMS Error**: `3.567e-16` (`PASS`)
- **[Test 2] All 7 Narrowband CW Filters (`BW = 250 Hz`, `f64`/`complex128`)**:
  - Kaiser FIR: center `0.00 dB`, skirt `-90.0 dB`
  - Gaussian Zero-Ring FIR: center `-0.00 dB`, skirt `-69.4 dB`
  - Butterworth 8th-Order IIR: center `0.00 dB`, skirt `-90.0 dB`
  - Chebyshev 8th-Order IIR: center `-0.49 dB`, skirt `-90.0 dB`
  - Bessel-Thomson 6th-Order IIR: center `-0.00 dB`, skirt `-54.3 dB`
  - Elliptic Notch-Skirt IIR: center `+0.01 dB`, skirt `-90.0 dB`
  - Matched CW Filter (adaptive Hann): center `-0.03 dB`, skirt **`-90.0 dB`**
- **[Test 3] Lisbon (`IM58kr`) Geodesics & Nearest Cities**:
  - New York (`FN30`): `5,350 km` (`NEW YORK, USA`)
  - Tokyo (`PM95`): `11,136 km` (`TOKYO, JAPAN`, Az `25.9 deg`)
  - Sydney (`QF56`): `18,143 km` (`SYDNEY, AUSTRALIA`)
- **[Test 4] Deep Integration Radiometer (`-16.5 dB`) + 16-Core Lock-In + `Carrier_Tracker` Decode + Map Plot**:
  - `-9.0 dB` Tokyo `JA1XYZ` (`7029.600 kHz`): **`Z = 93.5`**
  - `-14.0 dB` Sydney `VK2CW` (`7033.600 kHz`): **`Z = 36.1`**
  - `-16.5 dB` Cape Town `ZS1CW` (`7036.800 kHz`): **`Z = 18.5`**
  - `+24.00 Hz` mistuned `-9.0 dB` Tokyo lock offset: **`-23.90 Hz`**, BW SNR Gain: **`+24.6 dB`**
  - Decoded `"JA1XYZ PM95 TOKYO JAPAN K"` and auto-plotted Tokyo (`11,136 km`) at **`5.8x` real-time** (`28.0 s` of `240 kSPS` + 16-core bank in `4.80 s`).
- **[Test 5] High-Noise 10m (`+30 dB` Urban Noise + QRN + `+14 dB` Steady Spur + `OH2B` Beacon)**:
  - Raised Noise Floor: **`-61.0 dBFS` (`-103.0 dBm`)**
  - Steady Spur (`28.212 MHz`): **REJECTED (`true`)**, RFI Mask (`spur = true`, `CW = false`)
  - Real 10m IBP Beacon `OH2B` (`28.200 MHz`, `-4.5 dB`, `+18 Hz` mistuned): detected at **`-85.1 dBm`** (`Z = 364.9`, `mod = 1.00`), lock offset **`-18.08 Hz`**, clean decode **`"CQ DX DE OH2B OH2B K CQ DX DE OH2B"`**, auto-plotted **`HELSINKI, FINLAND (IBP)`** (`3,381 km`, Az `33.1 deg`).
- **[Test 6] Natural Earth 1:50m Map & Official Online Registry JSON Parsers**:
  - `world_geo_50m.bin`: **1,060 coastline rings**, **388 national borders** (**25,414 vertices**)
  - `W1AW` upgraded to **`NEWINGTON, CT, USA [FN31pr] (HAMDB)`**, `CT1TEST` geocoded to **`COIMBRA [IN50te]`**.
- **[Test 7] Full `6.000 MSPS -> 240 kSPS` Spectral Purity, Anti-Aliasing & Zero-Comb SFDR Proof**:
  - `7,200,000` `complex128` samples (`1.20 s` at `6.000 MSPS`) in **`0.098 s` (`12.2x` real-time on 1 core)**:
  - `+15 kHz` Passband Gain Error: **`0.000 dB`**
  - `-15 kHz` IQ Mirror Image: **`-189.5 dBc`**
  - Residual Zero-IF DC Blocker: **`-107.6 dBc`**
  - Stage 1 Alias (`+1.15 MHz -> -50 kHz`): **`-108.5 dBc`**
  - Stage 2 Alias (`+170 kHz -> -70 kHz`): **`-129.0 dBc`**
  - Full-Band SFDR (all `32,768` bins): **`108.5 dB`**
- **[Test 8] Morse Timing Engine**: Exact decode & WPM estimation across `5, 10, 15, 20, 32, 45, 60 WPM` under jitter & mid-dah fades (`0.0 WPM` error), Farnsworth `30 WPM` (`1.8x` spacing), compact `4.7`-unit contest word gaps (`24 WPM`), and fixed `60 WPM` (`PASS`).
- **[Test 9] Idle Channel Noise Rejection & Tuning/Reset State Machine**: `10 s` pure noise at `60 s` integration -> **`0` stations, `""` text, `0` contacts, unlocked**; fine-tune phase rotation, station change, and full reset verified (`PASS`).
- **[Test 10] Full IQ-to-Text Copy Under Drift, Fading, Impulses & Nearby Blocker**: Exact copy across `5 WPM` (`25 Hz` BW, `CW-U`, `+0.02 Hz` err), `20 WPM` (`-3.0 dB`, `150 Hz` BW, `CW-L`, `-0.11 Hz` err), `35 WPM` (`100 Hz` BW, `CW-U`, `+0.04 Hz` err), `60 WPM` (`250 Hz` BW, `CW-L`, `-0.02 Hz` err), and `20 WPM` with `+84 Hz` close blocker (`+0.14 Hz` err) (`PASS`).
- **[Test 11] Streaming FIR Edge Accuracy & 4m Stage-2 Alias Proof**: Maximum `-3.01 dB` edge error across all 10 presets with `-75 Hz` PBT: **`0.003 dB`**; 4m band edge (`+/- 110 kHz`) ripple: **`0.00005 dB`**; worst alias at `130 kHz`: **`-104.4 dB`** (`PASS`).
- **[Test 12] Periodic-Hann STFT COLA Bypass & Noise Attenuation**: Bypass max error **`1.40e-15`**; noise-only gain **`-12.6 dB`** (`PASS`).
- **[Test 13] SDR Stream Boundaries & Band DC Avoidance**: Verified USB gap splitting, signed IQ scaling, all 18 band edge views & `>= 100 Hz` LO clearance, and `tune_to_station(28.200 MHz)` -> `10m BCN` (`PASS`).
- **[Test 14] End-to-End 6 MSPS Signed IQ to 48 kHz Stereo Audio**: Peak `0.452`, AFC-corrected BFO vs `+30 Hz` offset rejection **`41.6 dB`**, exact `"CQ 73"` decode (`PASS`).
- **[Test 15] Fractional-kHz Offset Comb & Round-kHz Protection**: All 10 time-varying `...008 Hz` teeth rejected, `+1000 Hz` and `+2337 Hz` CW preserved, `SPUR REJ` bypass verified (`PASS`).
- **[Test 16] Headless SDL3 Decoded Text Selection, Scrollback & Clipboard**: Backward drag across soft wrap during live buffer mutation, double-click portable callsign `CT1ABC/P`, wheel scrollback without retuning, `Ctrl+A` / `Ctrl+C` / `Ctrl+Insert`, `COPY` / `COPY ALL` button, and live resumption verified (`PASS`).
- **`make test-cw` (`cw_bands_test.odin`)**: Headless multi-band verification across all 16 `CW_SURVEY_BANDS` + `4m PT`, 64 interpolated station-limit checks, `< -100 dB` capture-window filter test, `.cf32`/`.txt` disk round-trip, CW-beside-steady-tone test, and startup-surge check.
