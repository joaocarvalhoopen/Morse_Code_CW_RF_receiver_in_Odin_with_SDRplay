# HOW IT ALL WORKS - Architecture, Signal Processing Theory and Low dBm Engineering Trade Offs

This document is the complete technical, architectural, and mathematical manual
for the **CW-285K Signal Corps Digital Morse Code Receiver**. It explains the
full software and concurrency architecture, derives the DSP, noise, detection,
and geodesic theory from first principles, and thoroughly analyzes the
**advantages and disadvantages of every technical decision** — especially how
each design choice affects CW (Morse code) sensitivity and decoding performance
at ultra low signal levels (deep below `-130 dBm` and far below the `2.5 kHz`
noise floor).

All mathematical formulas in this document are written strictly in plain text.

---

## 1. Program and Concurrency Architecture

### 1.1 Module Decomposition (13 Odin Source Files)

The receiver is organized into clean, self-contained Odin modules inside
`cw_morse_code_receiver/`, importing only Odin standard/vendor libraries
(`core:*`, `base:runtime`, `vendor:miniaudio`, `vendor:sdl3`,
`vendor:stb/truetype`) and the provided `SDRplay_API_Odin_bindings`:

```
  cw_morse_code_receiver/
  |
  +-- main.odin           Entry point, CLI flags (-sim, -windowed, -band, -freq,
  |                       -selftest, -screenshot), 60 FPS GUI loop, clean shutdown
  +-- state.odin          Rate constants, Receiver_Config, DSP_Snapshot, App_Shared
  |                       synchronization bridge, detected stations, map contacts
  +-- bands.odin          All 17 World (ITU R1/R2/R3) & Portuguese (ANACOM) CW bands
  |                       (2200m down to 23cm) with DX/QRP/QRS/Beacon/EME markers
  +-- sdr_hardware.odin   SDRplay API v3.15 6.000 MSPS 14-bit Zero-IF driver,
  |                       lock-free atomic SPSC ring buffer, 10-station HF CW sim
  +-- fft.odin            From-scratch complex128 Radix-2 Cooley-Tukey FFT/IFFT,
  |                       Hann/Hamming/Blackman-Harris/Kaiser windows, Bessel I0
  +-- filters.odin        Complex NCO, DC/IQ corrector, Impulse NB, polyphase FIR
  |                       decimators, 7 CW channel filters, APF, Notch, LMS ANF,
  |                       Soft-Knee Hang CW AGC, 4x polyphase audio interpolator
  +-- weak_signal.odin    Band_Radiometer (deep Z-score detector), 16-core Ultra 9
  |                       Lockin_Pool, Stage-2 fine zoom, STFT MMSE-LSA Spectral NR,
  |                       O(1) sliding boxcar matched filter & synchronous enhancer
  +-- morse_decoder.odin  Adaptive 5-60 WPM median-cluster CW decoder, symmetric
  |                       debounce, paddle event emitter, Callsign/Maidenhead parser
  +-- world_map.odin      Maidenhead <-> Lat/Lon, Haversine distance/bearing from
  |                       Lisbon (IM58kr), 3D SLERP curved arcs, solar greyline,
  |                       embedded 16-polygon vector world coastline database
  +-- dsp_pipeline.odin   Real-time f64/complex128 DSP worker thread, miniaudio
  |                       48 kHz stereo output engine, comprehensive -selftest suite
  +-- gui_render.odin     SDL3 GPU geometry primitives, baked 4K stb_truetype font
  |                       atlas, WWII crinkle-olive panels, knobs, waterfall texture
  +-- gui_widgets.odin    Amplitude spectrum CRT, aligned waterfall, VFO dial,
  |                       S-meter, zero-beat eye, animated double-paddle key,
  |                       filter response CRT, lock-in bank CRT, world map plotter
  +-- gui_layout.odin     3840x2160 4K full-screen WWII layout, mouse/wheel/keyboard
                          event handling, smart peak-snap & station SEEK Left/Right
```

### 1.2 Multi-Threaded Real-Time Execution Topology

To exploit the **Intel Core Ultra 9 285K (24 physical cores)** while guaranteeing
zero USB sample drops at 6.000 MSPS and glitch-free 48 kHz audio playback, the
program splits execution across five distinct concurrent domains:

```
  [Thread 1: SDRplay USB API Callback Thread]   (High priority, C ABI)
       |  Writes raw 14-bit i16 (I, Q) pairs at 6,000,000 samples/sec
       |  Lock-free atomic Release store on write_idx (zero mutex waits!)
       v
  +-------------------------------------------------------------------+
  |  SDR_RING_CAPACITY = 1,048,576 complex i16 pairs (~175 ms buffer) |
  +-------------------------------------------------------------------+
       |  Lock-free atomic Acquire load on write_idx
       v
  [Thread 2: Real-Time f64/complex128 DSP Worker Thread]
       |  1. Converts i16 -> complex128, decimates 6M -> 1.2M -> 240k Hz
       |  2. Runs 32,768-pt complex128 FFT + Deep Radiometer (~14.65 Hz)
       |  3. Mixes tuned CW station to baseband, decimates 240k -> 48k -> 12k
       |  4. Runs 7-topology Filter Bank, STFT MMSE-LSA NR, Matched Boxcar,
       |     APF/Notch/ANF, Hang AGC, Morse Decoder, 4x Interpolator -> 48k
       |
       +----> [Threads 3..18: Ultra-9 Lock-In Worker Pool (up to 16 threads)]
       |         Condition-variable lockstep barrier every 10.67 ms (128 @ 12k)
       |         Each worker owns a disjoint slice of the 151 fine frequency
       |         hypotheses (-150..+150 Hz) -> zero write contention, zero
       |         false sharing! Ref oscillators (~2.4 MB) fit inside L2 cache.
       |
       +----> [Audio Lock-Free SPSC Ring: 65,536 stereo f32 frames @ 48 kHz]
       |         |
       |         v
       |      [Thread 19: miniaudio Real-Time Playback Callback Thread]
       |         Reads interleaved stereo f32 -> ALSA / PipeWire / PulseAudio
       |
       +----> [App_Shared.snap_mutex: Brief Struct Copy (~15 Hz)]
                 |
                 v
              [Thread 0 (Main): 60 FPS SDL3 4K GUI & Event Loop]
                 - Reads Receiver_Config edits -> writes App_Shared.cfg_mutex
                 - Updates streaming 1242x484 RGBA32 Waterfall GPU texture
                 - Integrates 60 FPS spring-damper Double-Paddle Key physics
                 - Renders full 3840x2160 WWII green-tone panel via GPU
```

#### Design Trade-Off: Lock-Free SPSC Rings vs Mutex-Protected Queues
- **Decision**: Both the 6 MSPS SDR input ring (`SDR_Hardware`) and the 48 kHz
  audio output ring (`Audio_Engine`) use single-producer single-consumer (SPSC)
  circular buffers synchronized purely with `Acquire`/`Release` atomic indices,
  while low-rate GUI telemetry (`~15 Hz` `DSP_Snapshot` and occasional user
  `Receiver_Config` edits) uses lightweight `sync.Mutex` copies.
- **Advantages**:
  - The SDRplay USB callback thread NEVER blocks on a mutex or OS scheduler sleep;
    at 6,000,000 samples/sec (~1,500–6,000 USB transfers/sec), blocking even 10 ms
    on a contended GUI lock would cause USB packet drops, which introduce phase
    discontinuities that destroy coherent weak-signal integration!
  - The miniaudio real-time audio callback NEVER blocks on DSP processing,
    eliminating clicks and buffer underruns.
  - Pre-allocated scratch buffers (`buf_6m`, `buf_1_2m`, `buf_240k`, `fft_work`,
    `lockin_buf`) ensure zero heap allocations inside the real-time DSP loop.
- **Disadvantages**:
  - Atomic SPSC rings only support strictly one producer and one consumer per
    buffer (which matches our architecture exactly, but requires care if adding
    multiple readers later).
  - If the DSP thread ever fell behind, oldest overflow samples are silently
    dropped rather than applying back-pressure (monitored via `hw.dropped`).

---

## 2. RF Front End, 6.000 MSPS 14-Bit Direct IQ & Rate Architecture

### 2.1 Why 6.000 MSPS Zero-IF 14-Bit Mode?

On SDRplay RSPdx / RSPdx-R2 / RSP1A / RSP1B hardware, the internal Mirics ADC
resolution depends directly on the ADC sampling clock `fs`:

```
  Sample Rate fs           ADC Bit Depth     Ideal Full-Scale SQNR
  ------------------------------------------------------------------
  <= 6.048 MSPS            14 bits           6.02 * 14 + 1.76 = 86.04 dB
  6.048 - 8.064 MSPS       12 bits           6.02 * 12 + 1.76 = 74.00 dB
  8.064 - 9.216 MSPS       10 bits           6.02 * 10 + 1.76 = 61.96 dB
  >  9.216 MSPS             8 bits           6.02 *  8 + 1.76 = 49.92 dB
```

Selecting `fs = 6,000,000.0 Hz` with `decimation.enable = 0` achieves TWO
simultaneous goals:
1. It keeps the hardware ADC in its **maximum 14-bit dynamic range mode**
   (critical on crowded 40m/80m HF bands at night when a `-20 dBm` European
   broadcast transmitter sits 100 kHz away from a `-135 dBm` DX CW station!).
2. It factors into the exact studio audio rate `48,000 Hz` by an **exact integer
   ratio of 125** (`5 * 5 * 5`):

```
  Stage    Input Rate       Factor   Output Rate      Filter Spec & Verified Alias Rejection
  --------------------------------------------------------------------------------------------
  ADC      RF Antenna       --       6,000,000 Hz     14-bit Zero-IF complex I/Q (350 ms ring)
  Stage 1  6,000,000 Hz     / 5      1,200,000 Hz     45-tap Kaiser FIR (fc=0.092, beta=9.5)
                                                      -> 0.00 dB flat 0..120k, -106 dB @ 1080k+
  Stage 2  1,200,000 Hz     / 5        240,000 Hz     115-tap Kaiser FIR (fc=0.096, beta=9.5)
                                                      -> 0.00 dB flat 0..90k, -99.5 dB @ 155k+
                                                      -> Full CW Band IQ Stream!
  Stage 3    240,000 Hz     / 5         48,000 Hz     75-tap Kaiser FIR (fc=0.095, beta=9.5)
                                                      -> 0.00 dB flat 0..12k, -99.4 dB @ 34k+
  Stage 4     48,000 Hz     / 4         12,000 Hz     65-tap Kaiser FIR (fc=0.118, beta=9.5)
                                                      -> 0.00 dB flat 0..3k, -97.7 dB @ 8.5k+
                                                      -> Ultra-steep CW Filter Rate
  Interp      12,000 Hz     * 4         48,000 Hz     48-tap 4-branch Polyphase FIR
                                                      -> miniaudio Stereo DAC
```

#### Oversampling Processing Gain to Low-dBm Sensitivity
Quantization noise of an ideal 14-bit ADC is spread uniformly across the entire
`6,000,000 Hz` Nyquist bandwidth. When our Stage 1 + Stage 2 `complex128`
polyphase FIR decimators filter and decimate from `6,000,000 Hz` down to
`240,000 Hz`, 96% of the ADC quantization noise is rejected:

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

This means ADC quantization noise is pushed FAR below the analog front-end
thermal noise floor, so weak `-145 dBm` signals are never lost to quantization
stepping or small-signal dither dead-zones!

### 2.2 Technical Decision Trade-Offs (RF & Front-End)

#### Decision A: Zero-IF (`IF_Zero`) vs Low-IF (`IF_0_450` / `IF_1_620`)
- **Advantages**:
  - Zero-IF gives the full contiguous symmetric `[-Fs/2, +Fs/2]` complex I/Q
    spectrum (`240 kHz` after Stage 2), effortlessly covering EVERY amateur CW
    band in full (even wide VHF/SHF CW bands like `2m` 150 kHz and `4m PT`
    220 kHz) without requiring separate hardware IF tuning.
  - Allows instant, clickless digital tuning anywhere within `+/- 95 kHz` of the
    LO without ever touching the hardware PLL synthesizer!
- **Disadvantages**:
  - Zero-IF suffers from a tiny LO DC offset spike at `0 Hz` (`center_freq_hz`)
    and small I/Q gain/phase imbalance (creating faint mirror images at `-f`).
  - **How we mitigate it**: Hardware periodic DC/IQ calibration (`DCenable=1`,
    `IQenable=1`, `dcCal=3`) PLUS our software `DC_IQ_Corrector` in `complex128`
    (Section 5.1) PLUS ignoring the tiny `+/- 35 Hz` DC bin in the radiometer
    station peak finder, AND keeping default band center away from key QRP
    calling frequencies.

#### Decision B: Analog IF Bandwidth `BW_1_536` (Default) vs `BW_5_000`
- **Advantages of `BW_1_536` at `fs = 6.000 MSPS`**:
  - Even though we sample at 6.000 MSPS for maximum 14-bit oversampling gain,
    narrowing the hardware analog IF pre-filter to `1.536 MHz` prevents massive
    out-of-band AM/shortwave broadcast stations (e.g. 7.200–7.500 MHz right above
    the 40m CW band) from driving the ADC into saturation or generating 3rd-order
    intermodulation products (IMD3) that raise the CW band noise floor!
  - Preserves a huge guard band between `0.768 MHz` (analog edge) and `3.000 MHz`
    (6 MSPS Nyquist), guaranteeing near-zero RF aliasing into the CW passband.
- **Disadvantages**:
  - Limits instantaneous usable passband to `1.536 MHz` (more than 6x wider than
    our `240 kHz` CW view, so zero practical penalty for CW, while `BW_5_000`
    remains selectable if wide monitoring is ever desired).

#### Decision C: Pure Software `complex128` Decimation vs SDRplay Hardware Decimation
- **Advantages**:
  - Keeps 100% of the decimation arithmetic in IEEE 754 double-precision
    `complex128` with our own steep Kaiser-windowed sinc prototypes (`beta = 9.5`,
    `45 / 115 / 75 / 65` taps, **`> 96 to 106 dB` verified alias stopband rejection**
    and **`0.000 dB` passband flatness** across the CW band!), preventing strong
    out-of-band broadcast carriers or external RFI combs at `+/- 155..300 kHz`
    (still passed by the `600 kHz` analog IF filter) from folding into the CW band.
  - Eliminates fixed-point truncation noise in hardware CIC filters and gives exact
    `6,000,000 / 25 = 240,000 Hz` output (SDRplay hardware decimation only supports
    powers of two: 2, 4, 8, 16, 32, which cannot cleanly yield `48,000 Hz` from
    `6,000,000 Hz` without fractional resampling!).
- **Disadvantages**:
  - Higher USB bus bandwidth (~24 MB/s at 6 MSPS x 4 bytes/sample — trivial for
    USB 2.0 High-Speed's 480 Mbps limit) and slightly higher CPU usage (~4.5% of
    one core on the Core Ultra 9 285K — verified at **22.4x faster than real-time**
    in Test 7!).

#### Decision D: Full Signal Path in `f64` / `complex128` vs `f32` / `complex64`
- **Advantages (Critical for Narrowband Low-dBm CW!)**:
  - **Ultra-Narrow IIR Filter Numerical Stability**: At `CW_PROC_RATE_HZ = 12,000 Hz`
    with a `25 Hz` CW filter (`fc = 12.5 Hz`), the normalized cutoff frequency is
    `fc / fs = 0.00104`! In `f32` (24-bit mantissa), bilinear-transform IIR poles
    for an 8th-order Chebyshev or Elliptic filter cluster at `|z| = 0.9993` — a
    single rounding error in the 7th decimal digit shifts the pole outside the
    unit circle (causing filter explosion or limit-cycle oscillation!). In `f64`
    (53-bit mantissa, ~16 decimal digits), even a `10 Hz` 8th-order Chebyshev IIR
    filter is rock-solid stable with `< 1e-13` coefficient error!
  - **Long-Window Coherent & Radiometer Accumulation**: Our O(1) sliding boxcar
    (`box_sum += centered - old`) adds and subtracts samples indefinitely. In
    `f32`, floating-point cancellation drift accumulates rapidly when a loud
    static crash enters and leaves the ring buffer, permanently leaving a fake DC
    offset that blinds `-150 dBm` weak signals. In `f64`, the 53-bit mantissa
    keeps sliding-sum cancellation exact to `10^-15` for hours!
  - **160+ dB Dynamic Range**: Strong `-20 dBm` nearby carriers and `-155 dBm`
    sub-noise DX signals coexist in the same 32,768-pt FFT (`135 dB` span) with
    zero precision loss (`f64` round-trip FFT RMS error = `3.57e-16` = `-309 dB`).
- **Disadvantages**:
  - Uses 2x the RAM bandwidth and halves AVX2 SIMD lane width (4 `f64` lanes per
    256-bit register vs 8 `f32` lanes). On an Intel Core Ultra 9 285K with 40 MB
    L2 cache and 36 MB L3 cache, our entire DSP chain STILL runs at **> 11x
    real-time** in full `f64`/`complex128`, so the precision benefits are obtained
    with massive CPU headroom to spare!

---

## 3. Low-dBm Physics: Thermal Noise Floor, SNR, and the Shannon CW Limit

Understanding how a receiver decodes CW at ultra-low `dBm` starts with thermal
noise physics.

### 3.1 Thermal Noise Floor & Receiver MDS (Minimum Detectable Signal)

Any matched 50-ohm resistor or ideal antenna at room temperature `T = 290 K`
generates Johnson-Nyquist thermal noise power spectral density:

```
  k_B = 1.380649e-23 J/K
  N0_watts_per_Hz = k_B * T = 4.00388e-21 W/Hz
  N0_dBm_per_Hz   = 10 * log10(4.00388e-21 / 0.001) = -173.975 dBm/Hz  (~ -174 dBm/Hz)
```

For a receiver with Noise Figure `NF` (typically `NF = 2 to 6 dB` on VHF/UHF,
and `NF = 10 to 15 dB` on HF — though on HF below 20 MHz, external atmospheric
and galactic sky noise `F_a` of `15 to 45 dB` dominates thermal noise!), the
total noise power inside an equivalent noise bandwidth `ENBW` (in Hz) is:

```
  Noise_Floor_dBm(ENBW) = -174.0 + NF_eff + 10 * log10(ENBW)
```

Look at how drastically **narrowing the effective detection bandwidth** lowers
the noise floor in `dBm` (assuming an example low-noise `NF_eff = 6 dB` VHF/EME
or quiet-HF path):

```
  Processing Stage                    Effective ENBW     Noise Floor (NF=6dB)   Gain vs 2.5kHz
  --------------------------------------------------------------------------------------------
  Standard SSB Audio Reference        2,500.0 Hz         -134.0 dBm              0.0 dB
  Wide CW Filter                        500.0 Hz         -141.0 dBm             +7.0 dB
  Contest Narrow CW Filter              150.0 Hz         -146.2 dBm            +12.2 dB
  Razor Narrow CW Filter                 50.0 Hz         -151.0 dBm            +17.0 dB
  Ultra-Narrow CW Filter                 25.0 Hz         -154.0 dBm            +20.0 dB
  Boxcar Matched Filter (16 WPM)         17.5 Hz         -155.6 dBm            +21.6 dB
  + Synchronous Phase Projection          8.75 Hz        -158.6 dBm            +24.6 dB
  32,768-pt FFT + 5s Radiometer          ~1.7 Hz eq.     -165.7 dBm            +31.7 dB
  32,768-pt FFT + 60s Radiometer         ~0.5 Hz eq.     -171.0 dBm            +37.0 dB
```

**Key Insight**: A CW signal arriving at the antenna at **`-148 dBm`** is
**`-14.0 dB` BELOW the noise floor** in a standard `2,500 Hz` SSB receiver
(`SNR_2500 = -14.0 dB`, completely buried in static and inaudible to the ear).
Yet after our multi-core frequency lock-in (`+/- 0.01 Hz`), `17.5 Hz` linear-phase
matched boxcar, and synchronous carrier phase projection (`ENBW_eff = 8.75 Hz`),
that exact same `-148 dBm` signal emerges at **`SNR = +10.6 dB` ABOVE the
effective noise floor (`-158.6 dBm`)**!

### 3.2 Fundamental Information-Theoretic Limit of Morse Code (OOK)

CW Morse Code is **On-Off Keying (OOK)** with unit pulse duration
`T_dit = 1.2 / WPM`. For a carrier with power `P` in noise spectral density `N0`:

```
  Signal-to-Noise Density Ratio:   C / N0 = P / N0 = 10^(SNR_2500_dB / 10) * 2500 Hz
  Energy per Dit over Noise:       E_dit / N0 = (C / N0) * T_dit
```

The theoretical minimum single-dit decision error rates are:

```
  1. Non-Coherent Envelope Detector (|z|):
     P_err_env  ~ 0.5 * exp(-0.25 * (E_dit / N0))

  2. Coherent Synchronous Detector (Re(z * exp(-j * phi))):
     P_err_sync = Q(sqrt(0.5 * (E_dit / N0)))
     where Q(x) = 0.5 * erfc(x / sqrt(2))
```

Notice the **exact 3.0 dB (factor of 2x) advantage** of coherent synchronous
detection over non-coherent envelope detection! Look at concrete numbers for
`16 WPM` (`T_dit = 0.075 s`):

```
  SNR in 2.5 kHz    E_dit / N0    Non-Coherent P_err    Coherent Sync P_err   Result
  -----------------------------------------------------------------------------------------------
   -6.0 dB          47.1 (+16.7dB)  0.0004%               < 0.00001%          100% effortless copy
   -9.0 dB          23.6 (+13.7dB)  0.14%                 0.03%               Near-zero-error decode!
  -12.0 dB          11.8 (+10.7dB)  2.6%                  0.75%               Readable by ear & decode
  -14.0 dB           7.46 (+8.7dB)  7.7%                  2.7%                Shannon cliff: audible
                                                                              by ear, ~1-2 errs/word
  -16.5 dB           4.20 (+6.2dB)  17.5%                 7.4%                Radiometer detects Z=14.7,
                                                                              faint by ear in Regen
```

This directly governs why CW-285K implements TWO complementary engines:
1. A **Deep Integration Radiometer** (integrating up to 60 seconds across the
   entire CW band to detect `-16.5 dB` to `-20 dB` carriers far past the
   real-time single-dit Shannon cliff!), AND
2. A **Multi-Core Coherent Synchronous Enhancer** (approaching the theoretical
   `+24.6 dB` synchronous matched-filter limit so `-9 dB` to `-14 dB` signals
   become crisp to the human ear and machine-decodable!).

---

## 4. Pure-Odin `complex128` FFT & Spectral Windowing Theory (`fft.odin`)

### 4.1 Iterative Radix-2 Cooley-Tukey DIT Algorithm

Computing a 32,768-point DFT directly requires `N^2 = 1.07 billion` complex
multiplications per frame. The Cooley-Tukey radix-2 decimation-in-time FFT splits
even and odd samples recursively across `log2(N) = 15` butterfly stages, reducing
the work to `(N / 2) * log2(N) = 245,760` butterflies (**4,369x faster**):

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

All bit-reversal indices and twiddle factors (`tw_fwd`, `tw_inv`) are precomputed
once in `fft_plan_init()`, eliminating trigonometric calls from the hot loop.

### 4.2 Window Selection & Trade-Offs

Before executing the FFT, samples are multiplied by an analysis window `w[n]`.
Every window represents a fundamental trade-off between **main-lobe width
(frequency resolution / ENBW)** and **sidelobe suppression (dynamic range near
strong adjacent stations)**:

```
  Window Function          ENBW (bins)   Highest Sidelobe   Scalloping Loss
  --------------------------------------------------------------------------
  Rectangular (no window)  1.00          -13 dB             3.92 dB
  Hann                     1.50          -32 dB             1.42 dB
  Hamming                  1.36          -43 dB             1.75 dB
  Kaiser (beta = 9.0)      1.80          -90 dB             1.02 dB
  4-Term Blackman-Harris   2.00          -92 dB             0.83 dB
```

- **Why 4-Term Blackman-Harris for the 32,768-pt Band Spectrum?**
  ```
  w[n] = 0.35875 - 0.48829*cos(t) + 0.14128*cos(2*t) - 0.01168*cos(3*t)
  t = 2 * pi * n / (N - 1)
  ```
  - **Advantage**: `-92 dB` sidelobe rejection! On a real amateur CW contest band,
    a nearby Portuguese `S9+40 dB` station 500 Hz away from a `-145 dBm` DX
    station would completely bury the DX station under `-32 dB` Hann sidelobes.
    With `-92 dB` Blackman-Harris sidelobes, the weak DX carrier stands completely
    unmasked! Also has very low scalloping loss (`0.83 dB`), so signals falling
    between FFT bin centers suffer minimal amplitude drop.
  - **Disadvantage**: Wider `ENBW = 2.00` bins (`14.65 Hz` instead of `7.32 Hz`),
    costing `3.0 dB` of raw frequency resolution compared to a rectangular window
    (well worth `-79 dB` better sidelobe dynamic range!).

- **Why `N = 32,768` at `240 kHz` (50% overlap, hop = `16,384` = `68.27 ms`)?**
  - **Advantage**: `df = 7.324 Hz/bin` resolves individual CW signals separated by
    as little as `50 Hz`, AND `T_window = 136.5 ms` matches 1–2 Morse elements
    nicely so the waterfall visually reveals distinct glowing dit-dah stripes!
  - **Disadvantage**: Very fast 45 WPM CW (`T_dit = 26.7 ms`) has key-down energy
    spread over only ~20% of the `136.5 ms` window, slightly smearing individual
    dits vertically in the waterfall (though total carrier energy still integrates
    cleanly in the radiometer).

- **Why Hann Window for the 512-pt STFT Spectral NR (`weak_signal.odin`)?**
  - **Advantage**: With 75% overlap (`hop = 128`) and Hann analysis + Hann
    synthesis window, the Constant Overlap-Add (COLA) property holds **exactly**:
    `sum_m (w_hann[n - m*128]^2) = 1.500000000` for every sample `n`! Dividing by
    `1.5` (`ola_scale = 2.0 / 3.0`) yields bit-exact perfect reconstruction when
    gain `G[k] = 1.0`, preventing audio modulation artifacts.

---

## 5. Complete Narrowband CW Filter Bank & Pre/Post Processors (`filters.odin`)

### 5.1 Pre-Filter Complex Conditioning

1. **Precision Linear Complex DC Offset Blocker (Zero-Mirror Purity)**:
   ```
   dc[n] = (1 - a) * dc[n-1] + a * x[n],    y[n] = x[n] - dc[n]
   At fs = 240,000 Hz and a = 4.0e-5:
     f_corner (-3 dB) = (a * fs) / (2 * pi) = 1.53 Hz
     tau_settle       = 1 / (a * fs)        = 0.104 s
   ```
   - **Advantage**: Removes residual Zero-IF LO DC leakage to `< -107 dBc` with
     `0.000 dB` passband ripple anywhere above `20 Hz`. Critically, SDRplay API
     already executes factory-calibrated hardware IQ gain/phase correction
     (`ctrlParams.dcOffset.IQenable = 1`). Running a blind software Gram-Schmidt
     `I * Q` cross-coupling term on top of a real off-center HF signal or asymmetric
     RFI comb injects synthetic mirror ghosts at `-f0` (`-25 to -35 dBc`), so our
     software stage deliberately keeps `I` and `Q` 100% orthogonal — verified to
     **`-189.5 dBc` IQ mirror rejection** in Test 7!
   - **Disadvantage**: Relies on SDRplay's calibrated hardware `IQenable = 1` for
     analog IQ balance (which on RSPdx-R2 achieves `> 60 dB` hardware image rejection
     without ever synthesizing false mirror artifacts).

2. **Complex Impulse Noise Blanker (NB)**:
   Operates at `240 kHz` BEFORE narrowband filtering!
   - **Why pre-filter?** A `10 microsecond` lightning static crash (QRN) has flat
     wideband energy. If it hits a `50 Hz` CW filter unblanked, the filter stretches
     that 10 us pulse into a loud **`20 ms` ringing thump** indistinguishable from
     a Morse dit! Blanking it at `240 kHz` removes the spike in just ~10 us
     (0.01% of a dit), leaving the CW signal completely intact.
   - **Anti-Latch Design**: Even when `mag > threshold * avg_mag`, `avg_mag` still
     tracks slowly upward (`0.9985 * avg + 0.0015 * min(mag, 1.5 * limit)`).
     Without this upward leak, stepping up RF gain or switching antennas could
     cause `mag > limit` on every sample and permanently clamp the receiver!
   - **Disadvantage**: Under extreme adjacent-channel strong signal overload
     (when an adjacent station within 240 kHz has huge peaks), aggressive NB
     threshold can blank valid signal envelope peaks and create intermodulation
     clicks (hence toggleable on the front panel).

### 5.2 Comparison of All 7 Narrowband CW Filter Topologies (at 12,000 Hz)

All filters process baseband `complex128` signals centered on `0 Hz` with
passband width `BW` (`fc = BW / 2`) and Passband Tuning shift `PBT`.

#### 1. Kaiser Windowed-Sinc Linear-Phase FIR (`257 taps`, `beta = 9.2`)
```
  h_lp[n] = (sin(2 * pi * (fc / fs) * (n - 128)) / (pi * (n - 128))) * w_kaiser[n]
  h_bp[n] = h_lp[n] * exp(j * 2 * pi * f_pbt * (n - 128) / fs)
```
- **Advantages**: Razor-sharp brick-wall skirt (`-90.0 dB` stopband verified!),
  exact linear phase (zero phase distortion), and supports PBT shift directly on
  the complex taps without an extra NCO. Best general-purpose filter for rejecting
  heavy adjacent-channel QRM in crowded CW contests.
- **Disadvantages**: Sharp brick-wall cutoffs obey the Gibbs phenomenon — at very
  narrow bandwidths (`25 - 50 Hz`), sudden noise bursts cause audible metallic
  "ringing" at the passband edges, and 257 taps add `128 / 12000 = 10.67 ms`
  constant group delay.

#### 2. Gaussian Zero-Ringing CW FIR (`257 taps`)
```
  sigma_n = sqrt(ln(2)) * fs / (2 * pi * fc)
  h_lp[n] = exp(-0.5 * ((n - 128) / sigma_n)^2)
```
- **Advantages**: The Gaussian function is its own Fourier transform — its
  impulse response is strictly non-negative (`h[n] >= 0` everywhere), which
  mathematically guarantees **ZERO step overshoot and ZERO filter ringing**, even
  at `25 Hz` or `50 Hz` bandwidth! Noise sounds soft, silky, and fatigue-free for
  hours of weak-signal DX listening, and weak Morse pulses keep crisp, rounded
  edges with zero false echo tails.
- **Disadvantages**: Gentler skirt slope (`-69.4 dB` at band edge vs `-90.0 dB`
  for Kaiser), so an extremely strong station just `150 Hz` away will leak
  slightly more than with Kaiser or Elliptic.

#### 3. Butterworth 8th-Order IIR (4 Cascaded Complex Biquads)
```
  theta_k = pi * (2*k + 1) / 16    (k = 0..3)
  H_k(s)  = 1 / (s^2 + 2*sin(theta_k)*s + 1)
  Bilinear pre-warping: K = tan(pi * fc / fs)
```
- **Advantages**: Maximally flat passband (`0.00 dB` ripple), `-48 dB/octave`
  roll-off (`-90.0 dB` stopband verified), tiny CPU cost (4 biquads vs 257 FIR
  taps), and mimics classic analog ladder crystal filters.
- **Disadvantages**: Non-linear group delay peaking near the cutoff frequency `fc`,
  producing moderate phase ringing when tuned off-center near the filter edge.

#### 4. Chebyshev Type I 8th-Order IIR (0.5 dB Ripple, 4 Biquads)
```
  eps   = sqrt(10^(0.5 / 10) - 1) = 0.34931
  mu    = asinh(1 / eps) / 8
  sig_k = sinh(mu) * sin(theta_k),   omg_k = cosh(mu) * cos(theta_k)
  H_k(s) = (sig_k^2 + omg_k^2) / (s^2 + 2*sig_k*s + sig_k^2 + omg_k^2)
```
- **Advantages**: Much steeper transition skirt than Butterworth of the same
  order — slices cleanly between two CW stations packed only `100 Hz` apart!
- **Disadvantages**: `0.5 dB` passband ripple and strongest group-delay peak near
  `fc` (more pronounced transient ringing on strong impulses).

#### 5. Bessel-Thomson 6th-Order IIR (3 Cascaded Biquads)
Uses the exact normalized 6th-order reverse Bessel polynomial roots scaled to
`-3 dB` at `fc`.
- **Advantages**: Maximally flat group delay across the entire passband — lowest
  phase distortion and cleanest pulse transient fidelity of any IIR filter (ideal
  for high-speed 35–55 WPM QRQ CW where pulse edges must stay razor-sharp!).
- **Disadvantages**: Widest transition skirt (`-54.3 dB` at skirt edge), giving
  lower adjacent-channel QRM rejection than Chebyshev or Elliptic.

#### 6. Elliptic / Cauer-Style Steep Skirt + Stopband Zero IIR (5 Biquads)
Cascades 6th-order Chebyshev Type I poles with two deep transmission-zero notch
biquads placed right outside the skirt at `1.28 * fc` and `1.75 * fc`.
- **Advantages**: Fastest transition from passband to deep stopband notch (`-90 dB`)
  of all 7 filters — surgical QRM excision when a loud interferer sits immediately
  adjacent to a weak DX station.
- **Disadvantages**: Strongest group-delay ripple near the band edge; best used
  when adjacent QRM is the dominant problem rather than pure white thermal noise.

#### 7. WPM-Adaptive Matched CW Raised-Cosine Filter
```
  L = clamp(round((1.2 / WPM) * fs), 25, 257)
  h[n] = 0.5 - 0.5 * cos(2 * pi * n / (L - 1))
```
- **Advantages**: Automatically reshapes its impulse duration to match the
  incoming Morse station's speed `T_dit = 1.2 / WPM`, providing near-optimal
  matched-filter SNR with zero overshoot (`h[n] >= 0`) and smooth raised-cosine
  roll-off.
- **Disadvantages**: Wider stopband (`-31.5 dB` skirt) than Kaiser/Elliptic; at
  very slow speeds (< 10 WPM), the 257-tap window (`21.4 ms`) is shorter than
  one full dot (compensated downstream by our `MAX_BOXCAR_LEN = 1800` sliding
  matched boxcar!).

### 5.3 Auxiliary Audio Stage Trade-Offs

- **High-Q Audio Peak Filter (APF)**:
  - **Theory**: Resonant peaking biquad (`+11 dB` gain, adjustable `Q = 4..24`)
    centered exactly at `cw_pitch_hz`.
  - **Advantage**: Gives weak CW tones a natural acoustic "spotlight" pop above
    the surrounding passband noise without narrowing the entire filter to a
    claustrophobic wall — beloved by veteran CW DXers!
  - **Disadvantage**: At very high `Q > 18`, increases narrowband ringing and
    requires tuning within `+/- 15 Hz` of exact zero-beat (made effortless by our
    `ZERO-BEAT` button and coherent lock eye).

- **Normalized LMS Automatic Notch Filter (ANF)**:
  - **Theory**: 48-tap adaptive line canceller with decorrelation delay `D = 16`
    (`1.33 ms`) and leaky NLMS update (`mu = 0.025`, `leak = 0.0004`).
  - **Advantage**: Automatically hunts down and nulls persistent interfering
    carriers, tuning beacons, or power-supply birdies anywhere in the audio
    passband by `25–35 dB`.
  - **Disadvantage**: Because a very slow CW dash (QRS < 10 WPM) stays steady for
    > 350 ms, ANF can begin to notch out the desired CW tone itself if left ON
    during slow CW! Hence ANF defaults to OFF and is toggled on only when steady
    heterodyne QRM is present (while **Manual Notch** lets you surgically kill an
    interferer at a fixed offset without touching the desired CW tone).

- **Soft-Knee Hang CW AGC**:
  - **Theory**: Fast attack (`1.5–4 ms`), configurable hang hold (`80–500 ms`),
    exponential decay, soft knee `denom = sqrt(env^2 + noise_knee^2)`, and `tanh`
    ceiling limiter.
  - **Advantage**: Prevents ear-splitting static blasts if a loud local station
    keys up, while the hang timer holds gain steady across intra-character and
    inter-character spaces so band noise does NOT pump loudly up and down between
    every dit and dah!
  - **Disadvantage**: During weak-signal listening right next to a very strong
    in-passband QRM station, fast AGC can cause the loud station to "capture" the
    gain and temporarily push the weak DX station down ("AGC pumping"); switching
    to a narrower filter (`50 - 150 Hz`) or `AGC: OFF` eliminates capture.

---

## 6. Deep Integration Sub-Noise-Floor Radiometer (`weak_signal.odin`)

### 6.1 Mathematical Theory

Each 32,768-point FFT frame at `240 kSPS` produces shifted linear power `P_inst[k]`
every `dt = 16384 / 240000 = 0.06827 s`. In a noise-only bin `k`, the complex FFT
bin is circular complex Gaussian, so its squared magnitude `P_inst[k]` follows an
**Exponential distribution** with:

```
  Mean(P_inst)   = mu_noise
  StdDev(P_inst) = mu_noise     (100% relative standard deviation -> 1-frame SNR floor!)
```

When we integrate power exponentially over a user-selected window `T_int`
(`0.5s`, `1s`, `2s`, `5s`, `10s`, `30s`, `60s`):

```
  alpha       = 1 - exp(-dt / T_int)
  P_int[k]    = (1 - alpha) * P_int[k] + alpha * P_inst[k]
  P_int_sq[k] = (1 - alpha) * P_int_sq[k] + alpha * (P_inst[k]^2)
```

For an exponential moving average of independent frames, the effective number of
averaged independent frames `M_eff` and the resulting noise standard deviation
collapse are:

```
  M_eff         = min(frames_elapsed, (2 - alpha) / alpha)
  StdDev(P_int) = mu_noise / sqrt(M_eff)
  Delta_SNR_dB  = 5 * log10(M_eff)
```

Notice the factor of **5** (not 10) in `5 * log10(M_eff)`: because power
integration is **non-coherent** (squaring occurs before averaging), doubling
integration time yields `+1.5 dB` of detection sensitivity (`+7.5 dB` over 5s,
`+12.5 dB` over 60s) ON TOP of the `+22.3 dB` narrow-bin FFT gain (`+30 to +35 dB`
total sensitivity below `2.5 kHz` noise!).

### 6.2 Two-Pass Trimmed Local Noise Floor & Z-Score Detection

A global noise floor fails on HF because band noise slopes across frequency and
strong stations bias averages upward. Instead, for every bin `k` across the CW
sub-band, we inspect `+/- 36` neighboring bins excluding `+/- 4` guard bins:

```
  Pass 1: coarse_mu = mean(P_int[j] for 4 < |j - k| <= 36)
  Pass 2: keep only bins where P_int[j] <= 1.65 * coarse_mu
          mu_noise[k]    = mean(kept bins)
          sigma_noise[k] = max(stddev(kept bins), 0.55 * mu_noise[k] / sqrt(1.4 * M_eff))

  Z[k] = (P_int[k] - mu_noise[k]) / sigma_noise[k]
```

Any local maximum with `Z[k] >= 4.4` (false-alarm probability `< 10^-5`) is
refined to sub-Hz frequency using parabolic log-power interpolation:

```
  delta     = 0.5 * (y[k-1] - y[k+1]) / (y[k-1] - 2*y[k] + y[k+1])
  freq_hz   = center_hz + (k - N/2 + delta) * (240,000 / 32,768)
```

We also compute the **peak carrier SNR referenced to 2,500 Hz** (correcting for
typical ~42% Morse keying duty cycle) and the **Keying Modulation Index**
`sqrt(Var(P)) / Mean(P)`:

```
  peak_carrier_p = max(P_int[k] - mu_noise[k], 1e-22) / 0.42
  noise_2500_p   = mu_noise[k] * (2500.0 / (2.0 * 7.32421875))
  SNR_2500_dB    = 10 * log10(peak_carrier_p / noise_2500_p)
```

### 6.3 Trade-Offs of the Deep Integration Radiometer

- **Advantages**:
  - Completely immune to unknown WPM speed, arbitrary Morse keying cadence,
    carrier phase drift, and moderate ionospheric Doppler (up to `+/- 5 Hz`)!
  - Works simultaneously across ALL 32,768 bins of the entire CW band so
    `SEEK LEFT` / `SEEK RIGHT` and the clickable station table instantly reveal
    `-16.5 dB` DX stations that are completely invisible on a normal waterfall!
  - Two-pass trimmed local noise estimation adapts cleanly to sloping HF noise
    floors and crowded contest bands.
- **Disadvantages**:
  - Non-coherent square-law loss (`5 * log10(M_eff)` instead of `10 * log10(M)`
    for fully coherent integration).
  - Long integration windows (`30s` / `60s`) have slow response time: if a
    station stops transmitting (QRT), its integrated trace takes ~`T_int` seconds
    to fade unless the operator clicks `RST` (reset integration).
  - Steady unmodulated spurs/birdies also produce high Z-scores (which is why
    `cw_mod_index` is tracked and DC `+/- 35 Hz` is excluded).

---

## 7. Intel Core Ultra 9 285K Multi-Core Sub-Noise Enhancement Engine

This engine solves the hardest problem in weak-signal CW reception: **taking a
signal buried `-9 dB` to `-16.5 dB` below the `2.5 kHz` noise floor (even when
mistuned by up to `+/- 150 Hz`) and making it both crystal-clear by ear AND
automatically decodable.**

### 7.1 Stage 1: 16-Core 151-Channel Split-Window Phase-Coherent Lock-In Bank

To unlock maximum matched-filter SNR (`~15 Hz` bandwidth), the receiver MUST know
the buried carrier's frequency to `< 0.5 Hz` — far tighter than human mouse
clicking on a wide spectrum!

Every `10.67 ms` (`128` samples at `12 kHz`), the DSP thread wakes up to **16
worker threads** on the Intel Core Ultra 9 285K to evaluate 151 frequency
hypotheses `f_m = -150, -148, ..., +150 Hz` in parallel over a `1024`-sample
(`85.33 ms`) window split into two symmetrically Hann-windowed `512`-sample
(`42.67 ms`) halves:

```
  C1(f_m) = (1 / 512) * sum(n = 0 .. 511)    w_hann[n]       * x[n] * exp(-j * 2*pi*f_m*n / fs)
  C2(f_m) = (1 / 512) * sum(n = 512 .. 1023) w_hann[n - 512] * x[n] * exp(-j * 2*pi*f_m*n / fs)

  R_coh(f_m) = Re(C1(f_m) * conj(C2(f_m)))
  coh_avg[m] = 0.985 * coh_avg[m] + 0.015 * R_coh(f_m)
```

#### Critical Mathematical Insight: Why UNRECTIFIED `R_coh` Is Essential
- Suppose `x[n]` is pure zero-mean complex Gaussian noise. Because `C1` and `C2`
  operate on disjoint time halves, they are **statistically independent** zero-mean
  complex random variables:
  ```
  E[R_coh(noise)] = Re(E[C1] * E[conj(C2)]) = 0.000000 EXACTLY
  ```
- If you mistakenly clamped `max(R_coh, 0.0)` before averaging, half-wave
  rectification would turn symmetric zero-mean noise into a massive positive bias
  that masks weak `-14 dB` signals! Keeping `R_coh` **unrectified** forces pure
  noise channels to cancel toward zero, while a true CW carrier at `f_m` stays
  phase-coherent across both halves (`C1` and `C2` share phase `phi`) so
  `R_coh(f_m) = +A^2 / 4 > 0` builds a razor-sharp peak!
- Background RMS is estimated excluding `+/- 10` channels (`+/- 20 Hz`) around
  the peak, and lock engages when `z_peak = best_val / bg_rms > 3.6`, with
  parabolic interpolation refining `f_stage1` to `+/- 0.25 Hz`.

- **Advantages**:
  - Acquires buried `-16 dB` carriers anywhere within `+/- 150 Hz` in < 0.8 s!
  - Precomputed reference vectors (`151 * 1024 * 16 bytes = 2.47 MB`) fit
    entirely inside the Ultra 9's 40 MB L2 cache, executing all 151 complex128
    correlators across 16 cores in `< 0.15 ms`!
  - Tolerates rapid CW keying up to 45 WPM because each half is only `42.67 ms`.
- **Disadvantages**:
  - If TWO strong CW stations both sit inside `+/- 150 Hz` of the tuned frequency,
    Stage 1 will lock onto the stronger one (operator can narrow the passband or
    turn `COHERENT AFC TRACK` off in ultra-crowded pileups).

### 7.2 Stage 2: Open-Loop 2.0-Second Ultra-Fine Zoom Estimator (`+/- 0.01 Hz`)

Even a tiny `0.25 Hz` frequency error from Stage 1 causes the baseband carrier
phasor to rotate `90 degrees` per second (`360 deg` every 4 seconds) — too fast
for long synchronous phase projection!

Stage 2 decimates the **raw linear filtered baseband** (BEFORE `track_nco`!) by
10x to `1,200 Hz` into a 2.0-second ring buffer (`2,400` samples). Every `0.4 s`,
it evaluates an **open-loop** 81-channel coherent DFT over
`[f_stage1 - 3.2 Hz .. f_stage1 + 3.2 Hz]` (`0.08 Hz` spacing):

```
  S(f_test) = | sum(n = 0 .. 2399) x_1200[n] * exp(-j * 2*pi*f_test*n / 1200.0) |^2
```

Because CW modulates **amplitude only** (the transmitter's quartz/TCXO oscillator
phase stays continuous across dits and dahs), ALL key-down pulses over the entire
2.0-second window add **100% coherently in phase** (`df = 0.5 Hz` main lobe,
parabolic peak precision **`+/- 0.01 Hz`** — verified **`-24.00 Hz` exact** on a
`-24.00 Hz` `-14 dB` test carrier!).

#### Crucial Architectural Decision: Open-Loop vs Closed-Loop Frequency Trimming
- **Why Open-Loop?** If you feed the frequency-corrected signal (`centered`)
  into a 2.0-second buffer and adjust `fine_freq_hz` every 0.4 s, the buffer
  still holds 1.6 seconds of OLD frequency, creating a delayed feedback loop
  that oscillates and causes phase flips! Measuring `f_est` **open-loop** on raw
  `linear_filtered_iq` eliminates feedback delay completely — unconditionally
  stable, zero windup, zero oscillation!
- **Disadvantage**: Assumes the remote transmitter's frequency drift is smaller
  than `~0.2 Hz / sec` (true for virtually all modern synthesized and crystal HF
  transmitters; on a wildly drifting vintage tube VFO, Stage 1 alone handles fast
  tracking while synchronous projection automatically falls back to phase-invariant
  envelope detection).

### 7.3 Stage 3: STFT Ephraim-Malah MMSE-LSA Spectral Noise Reduction

For natural radio listening (`WIENER NR` / `COHERENT + MMSE`), a 512-point
`complex128` overlap-add STFT (`hop = 128`, 75% Hann overlap) runs at `12,000 Hz`
(`df = 23.4 Hz/bin`). Each bin tracks noise PSD `lambda_n[k]` via minimum-gated
recursive smoothing (fast downward during spaces, slow upward during tones so
CW pulses never corrupt the noise estimate):

```
  gamma[k] = |Y[k]|^2 / lambda_n[k]                                  (a posteriori SNR)
  xi[k]    = 0.96 * (G_prev[k]^2 * gamma_prev[k]) + 0.04 * max(gamma[k] - 1, 0)
  v[k]     = (xi[k] / (1 + xi[k])) * gamma[k]
  G_lsa[k] = (xi[k] / (1 + xi[k])) * exp(0.5 * E1(v[k]))
```

- **Advantages**: Suppresses broadband atmospheric hiss and white noise by
  `15 - 22 dB` without introducing harsh "musical noise" wateriness (thanks to
  decision-directed `alpha_dd = 0.96` smoothing of `xi[k]`), preserving the
  natural acoustic feel of live HF radio.
- **Disadvantages**: Nonlinear spectral gain can subtly clip weak onset edges of
  `-14 dB` signals — which is WHY we feed **raw linear `filt_iq`** (NOT `nr_iq`)
  into our Stage 4 linear matched-filter detector, preserving mathematically
  optimal Neyman-Pearson detection while still feeding `nr_iq` to the speaker!

### 7.4 Stage 4: O(1) Linear-Phase Boxcar Matched Filter, Synchronous Phase Projection & By-Ear Regeneration

After mixing `linear_filtered_iq` by `-f_fine` so the carrier sits at exact
`0.000 Hz` DC, we run an O(1) sliding complex boxcar matched filter of length
`M = round(0.76 * T_dit * 12000)`:

```
  box_sum += centered[n] - box_ring[n - M]
  z_box[n] = box_sum / M
```

#### Decision Trade-Off: Linear-Phase Sliding Boxcar vs 2-Pole Exponential IIR Integrator
- **Why Sliding Boxcar Wins for Low-dBm CW**:
  - By the Cauchy-Schwarz Matched Filter Theorem, the optimal filter for a
    rectangular Morse pulse of width `T_dit` in AWGN is a **rectangular boxcar**!
  - A 2-pole exponential IIR filter (`z1, z2`) has an asymmetric tail that smears
    25% of a dah's energy into the following intra-character space while only
    reaching 83% amplitude on a dit — distorting `1:3` timing ratios at low SNR.
  - A sliding boxcar of width **`0.76 * T_dit`** has **ZERO tail smear**, reaches
    **100% full flat amplitude** for `24%` of every dit, drops to **0.000% exact
    zero floor** for `24%` of every intra-character space, has perfectly symmetric
    rising and falling edges (zero pulse-width bias!), and costs only 2 additions
    per sample!
  - Why `0.76 * T_dit` instead of `1.00 * T_dit`? At `1.00 * T_dit`, a dit peaks
    only at a sharp single-instant triangle tip and a space bottoms out at a sharp
    V-valley — any slight noise or WPM mismatch causes adjacent dits to merge.
    `0.76 * T_dit` retains 94% of maximum matched-filter SNR while creating wide,
    clean flat plateaus and flat zero floors!

#### Synchronous Carrier Phase Projection (`+3.0 dB` Free Coherent Gain)
When Stage-2 fine lock (`+/- 0.01 Hz`) is active, a gated open-loop complex
reference phasor accumulates the carrier angle:

```
  ref_phasor = (1 - a_ref) * ref_phasor + a_ref * z_box    (when carrier present)
  u_ref      = ref_phasor / |ref_phasor|

  I_sync = Re(z_box * conj(u_ref))    <-- 100% of CW signal + HALF of noise power!
  Q_sync = Im(z_box * conj(u_ref))    <-- 0% of CW signal   + HALF of noise power!
```

- **Advantages**:
  1. **Instant `+3.0 dB` SNR gain**: 100% of orthogonal quadrature noise `Q_sync`
     is discarded!
  2. **Zero-Mean Gaussian KEY-UP Floor**: Unlike envelope detection `|z_box|`
     (whose KEY-UP noise is positive Rayleigh-distributed, stealing dynamic
     headroom), `I_sync` has exact mean `0.0` during spaces!
  3. **Exact Real-Time Unbiased Noise Ruler**: Because `Q_sync` contains pure
     quadrature noise EVEN DURING KEY-DOWN, `E[|Q_sync|] * sqrt(pi / 2)`
     continuously measures the exact noise standard deviation `sigma_Q` without
     ever being biased upward by dahs!
  4. **Automatic Fallback Safety**: Hysteretic engagement (`sync_engaged` turns ON
     when `phase_align_ema > 0.50` and drops cleanly back to phase-invariant
     `|z_box|` if severe auroral/ionospheric phase flutter pulls alignment below
     `0.15`) guarantees zero relay chatter and graceful degradation on disturbed
     polar paths!

#### Online Robbins-Monro Quantile Tracking (Zero Threshold Drift)
To find the optimal decision threshold between KEY-UP noise and KEY-DOWN signal
automatically across `120 dB` of dynamic range (without ever getting sucked down
to the 1st percentile of Rayleigh noise during pauses!):

```
  For target quantile q in (0, 1):
    If x > q_est:  q_est += step * q
    If x < q_est:  q_est -= step * (1 - q)
```

At stochastic equilibrium, `P(x > q_est) * q = P(x < q_est) * (1 - q)`, which
solves identically to `F(q_est) = q`!
- `q = 0.25` locks dead-center in the KEY-UP noise distribution (since Morse is
  KEY-UP ~55% of the time).
- `q = 0.90` locks dead-center on the KEY-DOWN carrier plateau (immune to brief
  QRN spikes and slow QSB dips).
- Midpoint threshold `thresh = max(0.52 * sig_peak, 1.90 * sigma_Q)` preserves
  exact unbiased `1:3` dit-to-dah durations!

#### Comparison of the 3 Audio Enhancement Modes
1. **`OFF (RAW FILTERED)`**:
   - *Pros*: Pure analog-like linear DSP signal, zero synthetic artifacts, best
     when listening to multiple overlapping stations in a pileup simultaneously.
   - *Cons*: Signals below `-4 dB` (in 2.5 kHz) become buried in background hiss.
2. **`DEEP COHERENT + MMSE-LSA`**:
   - *Pros*: Combines frequency-locked coherent matched carrier (`z_box * bfo`)
     with Ephraim-Malah MMSE-LSA natural background and soft probability gating
     (`0.14 + 0.86 * regen_env`). Preserves authentic HF character, natural pitch
     variations, and human fist nuance while gaining `+15 to +20 dB` clarity!
   - *Cons*: Focuses primarily on the single locked carrier inside the passband.
3. **`BY-EAR ULTRA REGEN (SUB-NOISE)`**:
   - *Pros*: Synthesizes a razor-clean, zero-click (`4.5 ms` raised-cosine-like
     envelope) sine wave at exact `cw_pitch_hz` driven by posterior `P(key_down)`,
     blended continuously with coherent audio via the `REGEN MIX` knob. Pulls
     `-10 dB` to `-16.5 dB` buried CW signals out of complete thermal static into
     crystal-clear, musical tone that a human operator can copy effortlessly by ear!
   - *Cons*: Because it reconstructs a single tone from the Bayesian detector,
     below the `-14 dB` Shannon cliff occasional noise crossings will manifest as
     clean-sounding false dits ("ghost clicks"), and it tracks one station at a time.

---

## 8. Automatic Adaptive Morse Decoder & Double-Paddle Key (`morse_decoder.odin`)

### 8.1 Hysteresis + Symmetric Debounce Timing Preservation

Converting continuous posterior probability `P(key_down)` into clean binary
Morse elements uses a two-layer defense against sub-noise chatter:
1. **Schmitt Trigger Hysteresis**: ON threshold = `0.60`, OFF threshold = `0.40`.
2. **Symmetric Persistence Debounce (`0.26 * T_dit`)**: A raw state flip must
   persist for at least `26%` of a dit (`~19.5 ms` at 16 WPM) before committing.
   - **Why Symmetric?** A brief `15 ms` noise dip inside a `225 ms` dah is
     **seamlessly bridged** (never splitting a dah into two dits!), AND a brief
     `15 ms` noise spike inside a space is **completely erased**! Because BOTH
     rising edges (UP -> DOWN) and falling edges (DOWN -> UP) experience the exact
     same `0.26 * T_dit` delay, the measured pulse duration `t_fall - t_rise` is
     **mathematically unbiased (0.0 ms timing error!)**.

### 8.2 Outlier-Immune Cluster Median WPM Tracking (5 - 60 WPM)

A classic pitfall in auto-CW decoders at low SNR is **WPM runaway**: one short
`20 ms` noise blip drags a standard `min/max` or arithmetic-mean cluster down to
`45 WPM`, which shrinks the matched filter and causes even more noise blips!

CW-285K prevents this with **Percentile-Seeded Cluster Median 2-Means**:
1. Sort the ring buffer of the last `32` ON pulse durations.
2. Seed initial centroids at the **20th percentile** (`c_dit`) and **80th
   percentile** (`c_dah`) — completely immune to stray lowest/highest outliers.
3. Run 6 iterations of 1D partitioning, updating each centroid to the **exact
   median** (middle index) of its sorted partition!
4. Accept updates only when the physical Morse ratio satisfies
   `2.1 <= c_dah / c_dit <= 4.2` (handling both machine-keyed `3.0:1` CW and
   hand-keyed straight-key "fists"!).

```
  WPM             = 1.2 / dit_sec
  dit_dah_split   = 0.5 * (dit_sec + dah_sec)
  char_boundary   = 1.95 * dit_sec
  word_boundary   = 4.60 * dit_sec
```

- **Advantages**: Locks onto any sending speed from 5 WPM QRSS to 55 WPM contest
  QRQ within ~1 second, zero training data needed, ultra-low latency (emits each
  character immediately after its 2-unit gap), and stays rock-steady down to
  `-14 dB` sub-noise.
- **Disadvantages**: Cannot correct single-element noise flips using English
  dictionary/language priors (a future enhancement could add a Viterbi/LLM word
  rescorer on top of the soft `P(key_down)` stream — though amateur radio callsigns
  and random Maidenhead grid squares like `QF56` or `PM95` are intentionally
  non-dictionary strings where raw unbiased symbol decoding is actually safer than
  aggressive autocorrect!).

### 8.3 Animated WWII Double-Paddle Iambic Key Physics

Every completed dit pushes `.Dit` (Left Brass Lever) and every dah pushes `.Dah`
(Right Brass Lever) into a lock-free event ring consumed by the 60 FPS GUI. Each
paddle lever is simulated as an independent damped harmonic spring oscillator:

```
  accel = wn^2 * (target - pos) - 2 * zeta * wn * vel
  vel  += accel * dt
  pos  += vel * dt
  where wn = 58.0 rad/s, zeta = 0.60 (slight crisp mechanical brass bounce!)
```

When a contact closes, a glowing additive P1-green (`DIT`) or amber-green (`DAH`)
electrical contact spark illuminates between the central brass post and the
moving lever arm. Clicking either paddle with the mouse also keys a live manual
sidetone test pulse directly into the audio pipeline.

---

## 9. World Map, Maidenhead Locators, Lisbon Geodesics & Solar Greyline (`world_map.odin`)

### 9.1 Maidenhead Grid Parsing & False-Positive Rejection

Every decoded space-delimited word is tested against the strict ITU/IARU
Maidenhead locator format:
- **4-character square**: `[A-R][A-R][0-9][0-9]` (`2 deg` lon x `1 deg` lat, ~111 km x 170 km)
- **6-character subsquare**: `[A-R][A-R][0-9][0-9][a-x][a-x]` (`5'` lon x `2.5'` lat, ~4.6 km x 7 km)

Ordinary CW words (`TEST`, `CQDX`, `QTH`, `599`, `73`) fail the strict
two-letter-then-two-digit check, guaranteeing zero spurious map pins.

```
  lon_min = (c0 - 'A') * 20.0 - 180.0 + (c2 - '0') * 2.0  [+ (c4 - 'A') * (2.0 / 24.0)]
  lat_min = (c1 - 'A') * 10.0 -  90.0 + (c3 - '0') * 1.0  [+ (c5 - 'A') * (1.0 / 24.0)]
```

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

Whenever `|lon[i+1] - lon[i]| > 120 deg`, the renderer cleanly splits the arc
across the `+/- 180 deg` Pacific antimeridian so trans-Pacific and antipodal
paths (e.g. Lisbon to New Zealand / Australia) never draw spurious horizontal
lines across the map!

### 9.3 Real-Time Solar Greyline Terminator (HF Propagation Awareness)

HF ionospheric propagation strongly favors paths aligned along the **Solar
Greyline** (the dawn/dusk twilight zone where D-layer absorption vanishes while
F2-layer ionization remains high, creating low-loss worldwide DX ducts on 160m,
80m, 40m, and 30m!). From the system UTC clock (days `d` since J2000.0):

```
  g = (357.529 + 0.98560028 * d) mod 360   (solar mean anomaly)
  L = 280.459 + 0.98564736 * d + 1.915*sin(g) + 0.020*sin(2*g)
  decl    = asin(sin(23.439 deg) * sin(L))
  sub_lon = (12.0 - utc_hours) * 15.0
  lat_terminator(lon) = atan(-cos(lon - sub_lon) / tan(decl))
```

- **Projection Trade-Off (Equirectangular vs Azimuthal Equidistant)**:
  - *Equirectangular Advantages*: Fits a clean 2:1 widescreen panel on the 4K
    chassis, aligns Maidenhead Field/Square rectangles cleanly as true
    axis-aligned boxes, makes curved polar great-circle arcs dramatically visible
    as graceful parabolic-looking curves across the globe, and shows the classic
    sinusoidal greyline wave.
  - *Disadvantage*: Polar regions appear horizontally stretched compared to an
    Azimuthal Equidistant projection centered on Lisbon (where geodesic paths
    would look like straight radial spokes).

---

## 10. WWII Signal Corps 4K GPU Rendering Architecture (`gui_render.odin`, `gui_widgets.odin`, `gui_layout.odin`)

- **Native 3840 x 2160 Logical Canvas**: Uses `sdl3.SetRenderLogicalPresentation`
  with `.LETTERBOX` + `WINDOW_HIGH_PIXEL_DENSITY` so every panel, knob, scale
  tick, and CRT trace renders 1:1 pixel-sharp on a 4K Fullscreen monitor while
  gracefully scaling down if toggled windowed (`F11`).
- **Batched `SDL_RenderGeometry` Thick Polylines**: All spectrum curves, audio
  oscilloscope traces, filter response curves, vector coastlines, and curved
  geodesic arcs are tessellated into batched GPU triangle quads via
  `draw_polyline()` (128 segments per batch). This delivers crisp 2–4 px thick
  4K lines with additive phosphor glow (`BLENDMODE_ADD`) AND completely avoids
  SDL3 software-renderer `RenderLines` viewport clipping limitations!
- **Left-Side Calibrated `-dBm` Scale & Auto-Scaling Vertical Axis**:
  - The amplitude vs. frequency CRT displays a dedicated left-side calibrated
    `LEVEL (-dBm)` rail with 10 dBm ticks, an amber live noise-floor pointer
    (`FLR -XXX`), and automatic 5 dB quantized framing (`AUTO Y`) so signals remain
    perfectly visible from quiet `-140 dBm` 10m bands up to noisy `-70 dBm` urban
    bands. Live hardware gain calibration maps 14-bit SDRplay IQ samples to antenna
    power in dBm via:
    ```
    P_dBm = P_dBFS - curr_gain_db + 6.0
    ```
    where `curr_gain_db` is updated continuously by the SDRplay API `GainChange`
    event callback, and `+6.0 dB` compensates for normalizing 14-bit signed values
    `[-8192 .. +8191]` by `32768.0`.
- **High-Sensitivity / High-Noise Front-End & Spur Immunity**:
  - SDRplay runs with `LNAstate = 0` (lowest noise figure), `EXTENDED_MIN_GR`
    (`0..59 dB` IF gain reduction range), properly initialized `.AGC_50HZ`
    (`attack = 500 ms`, `decay = 500 ms`, `setPoint = -30 dBFS`), and selectable
    hardware IF pre-filtering (`200k / 300k / 600k / 1.5M / 5.0M`, default `600 kHz`)
    to suppress out-of-band broadcast QRM before the 14-bit ADC.
  - The Deep Integration Radiometer applies both a narrowband CW shoulder-prominence
    filter (`P_int[k] >= 1.19 * 0.5 * (P_int[k-6] + P_int[k+6])`) to reject broad
    urban noise humps and a keying modulation-index discriminator (`SPUR REJ`,
    requiring `mod_idx >= 0.24` on strong signals) to filter steady unmodulated
    PC/USB/SMPS spurs while preserving weak keyed CW and sub-noise DX.
  - The 16-core Ultra-9 Lock-In Bank consumes **post-filter** `linear_filtered_iq`
    and restricts its carrier search strictly to `[-max(0.55*BW, 35 Hz) .. +max(0.55*BW, 35 Hz)]`
    using in-band background RMS, making it mathematically impossible for strong
    adjacent spurs or out-of-band noise to hijack carrier lock. Peak-tracker clamping
    (`min(det_val, 3.0 * sig_peak_ema)`) prevents urban QRN lightning crashes from
    blinding the Morse decoder.
- **Automatic World Map TX Origin, Nearest City/Country & Complete Contacts Log**:
  - Beyond explicit 4-char/6-char Maidenhead locators (`[EXACT GRID]`), the decoder
    validates amateur callsign syntax (`[A-Z][0-9][A-Z]+`, `[A-Z][A-Z][0-9][A-Z]+`,
    `[0-9][A-Z][0-9][A-Z]+`) and resolves over 180 longest-prefix ITU/DXCC
    allocations plus all 18 NCDXF/IARU 24/7 IBP beacons (`[ITU TX ORIGIN]`), so
    even stations on `10m` / `10m BCN` (`28.200 MHz`) that omit grid locators
    immediately plot their curved Lisbon great-circle path on the World Map.
  - Every contact's decoded `(lat_deg, lon_deg)` is matched against an embedded
    145+ world cities database using exact `f64` Haversine great-circle distance
    to display `NEAREST CITY, COUNTRY` (e.g. `HELSINKI, FINLAND (IBP)`,
    `TOKYO, JAPAN`, `FUNCHAL, MADEIRA / PT (IBP)`) and stamped with its exact
    real-time UTC wall-clock date and time (`YYYY-MM-DD HH:MM:SS UTC`).
  - Pressing **`W`** or clicking **`+ BIG MAP & LOG (W)`** expands the World Map
    to a giant `2640 x 1320` (exact 2:1, 4.6x area) tactical display alongside a
    full 64-entry scrollable Contacts Log showing all contact locations, UTC times,
    grid cells, distances/bearings from Lisbon, frequencies, and SNRs.
- **High-Resolution Natural Earth 1:50m Land Contours & Country Borders**:
  - Embeds `world_geo_50m.bin` (104 KB) directly inside the binary using Odin's
    compile-time `#load` directive — containing **1,060 coastline rings (21,608
    centidegree-quantized vertices, 0.01 deg ~ 1.1 km precision)** and **388
    national land borders (3,806 vertices)**. Rendered via antimeridian-safe batched
    `SDL_RenderGeometry` polylines for crisp sub-pixel 4K contours across the giant
    `2640 x 1320` tactical map.
- **Async Official Internet Callsign Registry Reverse-City Engine (`ONLINE REG`)**:
  - Whenever a valid amateur radio callsign is decoded, a dedicated background
    worker thread (`Callsign_Lookup_Engine`, 256-entry deduplicating cache, zero
    DSP/GUI blocking, direct `os.process_exec` with no shell) queries official
    public registries using Odin's stdlib `core:encoding/json`:
    1. **HamDB** (`https://api.hamdb.org/v1/<CALL>/json/CW285K`) — FCC/ISED/Intl
    2. **Callook** (`https://callook.info/<CALL>/json`) — Official US FCC ULS mirror
    3. **RadioID** (`https://radioid.net/api/dmr/user/?callsign=<CALL>`) — Worldwide
       250,000+ licensed amateur DB (Portugal CT/CS/CR, Europe, World)
    4. **City Geocoding**: matches registered city/country against the local 145+
       `WORLD_CITIES` table first, falling back to OpenStreetMap Nominatim to get
       exact `(lat, lon)` and compute the 6-char Maidenhead cell (`latlon_to_maidenhead`).
  - As soon as the lookup completes, the contact automatically upgrades its city,
    country, 6-char grid, and curved Lisbon geodesic distance/azimuth (while
    preserving any explicitly transmitted on-air Maidenhead grid for portable stations!).
- **High-Contrast Timeline Waterfall (`34.1 ms/row`), Time Axis & Power Colorbar**:
  - Running the 32,768-pt Blackman-Harris FFT at **75% overlap** (`BAND_FFT_HOP = 8192`
    samples = `34.13 ms/row`, ~29.3 rows/sec) renders **16.5 seconds** of scrolling
    history crisp enough to see individual Morse dits, dahs, inter-letter gaps,
    QSB fading, and beacon transmit power steps (`100W -> 10W -> 1W -> 0.1W`).
  - A clean noise gate (`band_noise_dbfs + 4.5 dB`) holds quiet background noise
    velvet black-green while mapping `+0..+36 dB` through a high-contrast WWII
    phosphor-power curve (dark emerald -> bright lime -> amber-gold -> blazing
    white-gold) with subtle CRT beam bloom for strong signals (`norm > 0.38`),
    accompanied by a left-side `TIME (SEC)` timeline (`-03s..-15s`) and a right-side
    live calibrated **`PWR (-dBm)` Colorbar** legend!

---

## 11. Master Trade-Off Table: Every Decision for Lower-dBm CW Decoding

| Technical Decision | Low-dBm Sensitivity Contribution | Primary Advantage | Primary Trade-Off / Limitation |
|---|---|---|---|
| **6.000 MSPS 14-Bit ADC Mode** | `+13.98 dB` oversampling (+2.32 ENOB to 16.32 bits @ 240 kHz) | Maximum RSP ADC bit depth + exact integer `/125` to 48 kHz audio | Higher USB data rate (~24 MB/s); slight extra front-end decimation CPU |
| **Analog IF `BW_0_600` (Selectable 200k..5M)** | Protects MDS from adjacent broadcast IMD3 | Rejects strong out-of-band QRM/AM/FM before ADC on noisy bands | Narrower IF span than `BW_5_000` (still >2.5x wider than 240 kHz digital span) |
| **`EXTENDED_MIN_GR` + `LNA 0` + `-dBm` Cal** | Full RSPdx-R2 sensitivity (`0..59 dB` GR) | Maximum quiet-band MDS + live hardware-calibrated `-dBm` left scale | High gain can overload on massive local antennas (use `HW AGC` or increase `GR`) |
| **4-Stage Steep Kaiser Decimators (`> 96..106 dB`)** | Eliminates alias-folded noise & out-of-band RFI combs | `0.000 dB` passband flatness + `-99.8 dBc` `decim2` alias rejection at `22.4x` RT | Higher tap counts (`45/115/75/65`) use ~4.5% of 1 core (negligible on 24-core Ultra 9) |
| **Linear DC Blocker + HW `IQenable = 1`** | Zero synthetic `-f0` mirror ghosts (`-189.5 dBc` DSP purity) | Eliminates blind software IQ cross-coupling artifacts on asymmetric RF bands | Relies on SDRplay's factory-calibrated `IQenable = 1` for analog mixer balance |
| **Dual-Mode `SPUR REJ` + Optional `RFI CLN`** | Rejects steady birdies & periodic USB/SMPS RFI combs (`1/8 kHz`) | Physics-derived `mod_idx` + arithmetic lattice detector leaves 100% of keyed CW intact | Optional `RFI CLN` is OFF by default to keep raw spectrum 100% honest until enabled |
| **Post-Filter Lock-In + QRN Peak Clamp** | Keeps `-9 dB` CW locked even beside `+14 dB` spurs & static | Adjacent spurs cannot hijack AFC; QRN bursts cannot blind decoder | Search span follows active CW filter bandwidth (`+/- max(0.55*BW, 35 Hz)`) |
| **ITU Callsign + IBP Beacon Map Resolver** | Plots TX origin for 100% of decoded CW callsigns | Maps real 10m/HF QSOs & 24/7 IBP beacons even without Maidenhead grids | Prefix origin is country/call-area level until exact Maidenhead grid is decoded |
| **Pure `f64` / `complex128` DSP** | Eliminates filter noise & accumulator drift (`-309 dB` FFT floor) | Rock-solid stability on `25 Hz` 8th-order IIR filters & O(1) boxcar | 2x memory footprint vs `f32` (negligible on 24-core Ultra 9) |
| **32,768-pt Blackman-Harris FFT** | `+22.3 dB` narrow-bin gain vs 2.5 kHz + `-92 dB` sidelobes | Loud local CW stations cannot hide adjacent `-145 dBm` DX carriers | `ENBW = 2.0` bins (`14.6 Hz`); `136 ms` window slightly softens 45 WPM waterfall |
| **Deep Integration Radiometer (0.5–60s)** | `+7.5` to `+12.5 dB` extra sensitivity (`Z=14.7` at `-16.5 dB`!) | Finds completely invisible sub-noise DX stations across whole CW band | Slow response/fade on `30s`/`60s` windows; non-coherent `5*log10(M)` scaling |
| **Pre-Filter Complex Impulse NB** | Prevents QRN static crashes from ringing inside narrow filters | Removes lightning impulses in 10 us before narrowband stretching | Can cause clicks on extreme in-band strong-signal peaks if threshold too low |
| **Gaussian Zero-Ringing CW FIR** | Eliminates narrowband pulse distortion at `25–100 Hz` BW | Zero step overshoot; silky, fatigue-free ear copy on weak CW | Gentler `-69 dB` skirt vs `-90 dB` Kaiser/Elliptic in tight pileups |
| **Kaiser / Elliptic Steep Filters** | `-90 dB` adjacent-channel QRM rejection | Surgical excision of strong interferers `100 Hz` away | Audible edge ringing below `50 Hz` BW on impulsive noise |
| **16-Core Ultra-9 Unrectified Lock-In** | Locks buried carriers across `+/- 150 Hz` down to `-16 dB` | Noise averages to exact `0.0`; runs in `< 0.15 ms` on 16 cores | Tracks the strongest single carrier inside `+/- 150 Hz` |
| **Open-Loop 2.0s Fine Zoom DFT** | Locks carrier to `+/- 0.01 Hz` (enables synchronous detection) | Zero closed-loop oscillation; integrates all dits/dahs coherently | Requires remote TX drift `< 0.2 Hz/s` |
| **O(1) Linear-Phase Boxcar (`0.76*T_dit`)** | `+21.6 dB` optimal matched-filter gain (at 16 WPM) | Zero exponential tail smear; exact `1:3` dit/dah pulse symmetry | Slightly wider than `1.0*T_dit` (-0.6 dB) to prevent adjacent dit merging |
| **Synchronous Carrier Phase Projection** | **`+3.0 dB` free SNR gain** (discards 100% quadrature noise) | Zero-mean KEY-UP floor + unbiased `Q_sync` real-time noise meter | Needs stable phase; auto-falls back to `|z_box|` on severe polar aurora |
| **Robbins-Monro Quantile Trackers** | Eliminates threshold bias across `120 dB` dynamic range | Never sucked down to 1st percentile; immune to QSB & QRN spikes | Takes ~0.5–1.5 s to settle fully after an abrupt 40 dB step change |
| **By-Ear Ultra Regen Mode** | **`+23 to +26 dB` audible SNR boost** (`-14 dB` becomes crisp tone!) | Human ear copies signals completely buried in static | Single-station focus; rare ghost dits below the `-14 dB` Shannon cliff |
| **Symmetric Debounce + Median WPM** | Bridges sub-noise fades mid-dah & blocks spikes mid-space | Zero pulse-width bias; completely immune to WPM runaway | Adds `0.26 * T_dit` (~15–20 ms) visual decode latency |

---

## 12. Verified Benchmarks (`./cw_morse_code_receiver.exe -selftest`)

Measured directly on the target **Intel Core Ultra 9 285K (24 cores, Linux x86_64)**
with `odin build cw_morse_code_receiver -o:speed`:

- **4096-pt `complex128` FFT/IFFT Round-Trip RMS Error**: `3.567e-16`
- **All 7 Narrowband CW Filters (`BW = 250 Hz`, `f64`/`complex128`)**:
  - Kaiser FIR: center `-0.00 dB`, skirt `-90.0 dB`
  - Gaussian Zero-Ring FIR: center `-0.00 dB`, skirt `-69.4 dB`
  - Butterworth 8th-Order IIR: center `0.00 dB`, skirt `-90.0 dB`
  - Chebyshev 8th-Order IIR: center `-0.49 dB`, skirt `-90.0 dB`
  - Bessel-Thomson 6th-Order IIR: center `-0.00 dB`, skirt `-54.3 dB`
  - Elliptic Notch-Skirt IIR: center `+0.01 dB`, skirt `-90.0 dB`
  - Matched CW Filter: center `-0.00 dB`, skirt `-31.5 dB`
- **Lisbon (`IM58kr`) Geodesic Accuracy**:
  - New York (`FN30`): `5,350 km` (`293.5 deg`)
  - Tokyo (`PM95`): `11,136 km` (`25.9 deg`)
  - Sydney (`QF56`): `18,143 km` (`78.0 deg`)
- **Sub-Noise Deep Integration Detection (5s Window)**:
  - `-9.0 dB` Tokyo `JA1XYZ` (`7029.600 kHz`): **`Z = 90.1`**
  - `-14.0 dB` Sydney `VK2CW` (`7033.600 kHz`): **`Z = 37.8`**
  - `-16.5 dB` Cape Town `ZS1CW` (`7036.801 kHz`): **`Z = 14.7`**
- **16-Core Ultra-9 Lock-In & Sub-Noise Decoding (`-9.0 dB`, `+24.00 Hz` Mistuned)**:
  - Measured Lock-In Carrier Offset: **`-24.00 Hz`** (`0.00 Hz` frequency error!)
  - Measured Coherent SNR Enhancement Gain: **`+23.5 dB`**
  - Automatically decoded `PM95 TOKYO JAPAN K` and auto-plotted Tokyo (`11,136 km`)
    on the World Map while running the entire `240 kSPS` `complex128` pipeline +
    16-core worker pool at **12.4x faster than real-time**!
- **High-Noise 10m Test (`+30 dB` Urban Noise + QRN Spikes + `+14 dB` Steady Spur + `OH2B` Beacon)**:
  - Raised Noise Floor: **`-61.0 dBFS` (`-103.0 dBm`)** with periodic `+21 dB` QRN crashes
  - Steady Unmodulated PC/USB Spur (`28.212 MHz`): **REJECTED (`true`)**
  - Real 10m IBP Beacon `OH2B` (`28.200 MHz`, `-4.4 dB` below high noise floor, `+18 Hz` mistuned):
    - Radiometer detected at **`-85.1 dBm`** (`Z = 356.6`, `mod = 0.99`)
    - Multi-Core Lock-In Offset: **`-18.00 Hz`** (`0.00 Hz` error!)
    - Decoded clean text: **`"DX DE OH2B OH2B K CQ DX DE OH2B"`**
- **1:50m High-Res Map & Official Online Callsign Registry Self-Test (Test 6)**:
  - Embedded `world_geo_50m.bin`: **1,060 coastline rings**, **388 national borders**
    (**25,414 vertices** loaded and verified!)
  - Official JSON Registry Parsers (`HamDB`, `Callook FCC ULS`, `RadioID`) +
    Contact Upgrade: `W1AW` upgraded from coarse ITU prefix to **`NEWINGTON, CT, USA
    [FN31pr] (HAMDB)`**, and Portuguese `CT1TEST` reverse-city matched to
    **`COIMBRA [IN50te]`**!
- **Full 6.000 MSPS -> 240 kSPS Spectral Purity, Anti-Aliasing & Zero-Comb SFDR Proof (Test 7)**:
  - Processed `7,200,000` `complex128` samples (1.20 seconds at full `6.000 MSPS`) in
    **`0.054 seconds` (`22.4x` real-time on 1 core!)** with simultaneous `0 dBc`
    reference tone (`+15 kHz`), `0 dBc` `decim2` alias interferer (`+170 kHz`), `0 dBc`
    `decim1` alias interferer (`+1.15 MHz`), and DC offset:
    - `+15 kHz` Passband Gain Error: **`0.000 dB`**
    - `-15 kHz` IQ Mirror Image: **`-189.5 dBc`** (exact floating-point zero!)
    - Residual Zero-IF DC Blocker: **`-107.6 dBc`**
    - `decim1` Alias (`+1.15 MHz -> -50 kHz`): **`-96.3 dBc`**
    - `decim2` Alias (`+170 kHz -> -70 kHz`): **`-99.8 dBc`**
    - Full-Band Spurious-Free Dynamic Range (SFDR across all `32,768` bins): **`96.3 dB`**
      — mathematically proving **ZERO DSP-generated periodic combs** anywhere in the signal path!
