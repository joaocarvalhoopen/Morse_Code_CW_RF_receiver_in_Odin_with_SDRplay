package main

import "core:sync"
import "core:time"

// ============================================================================
// CW-285K SIGNAL CORPS DIGITAL RECEIVER — SHARED STATE & CONFIGURATION
// All signal processing runs in f64 and complex128 precision.
// ============================================================================

// Hardware and DSP rate architecture:
//   SDRplay 14-bit ADC sample rate:  6,000,000 Hz (best 14-bit mode on RSPdx-R2)
//   Stage 1 decimation (by 5):       1,200,000 Hz
//   Stage 2 decimation (by 5):         240,000 Hz (full CW band IQ stream)
//   Stage 3 decimation (by 5):          48,000 Hz (native audio output rate)
//   Stage 4 narrowband rate (by 4):     12,000 Hz (ultra-steep CW filters)
// Exact integer ratio: 6,000,000 / (5 * 5 * 5) = 48,000 Hz exact.
SDR_SAMPLE_RATE_HZ     :: f64(6_000_000.0)
STAGE1_DECIM           :: 5
STAGE1_RATE_HZ         :: f64(1_200_000.0)
STAGE2_DECIM           :: 5
BAND_IQ_RATE_HZ        :: f64(240_000.0)
STAGE3_DECIM           :: 5
AUDIO_RATE_HZ          :: f64(48_000.0)
STAGE4_DECIM           :: 4
CW_PROC_RATE_HZ        :: f64(12_000.0)

// Full-band FFT size at 240 kHz -> bin width = 240000 / 32768 = 7.32421875 Hz
// 75% overlap hop = 8192 samples -> 34.133 ms per waterfall row (~29.3 rows/sec) so individual
// Morse dits (50-80ms), dahs, gaps, QSB fades, and beacon power steps resolve crisply in time!
BAND_FFT_SIZE          :: 32768
BAND_FFT_HOP           :: BAND_FFT_SIZE / 4
BAND_BIN_HZ            :: BAND_IQ_RATE_HZ / f64(BAND_FFT_SIZE)
WATERFALL_ROW_SEC      :: f64(BAND_FFT_HOP) / BAND_IQ_RATE_HZ

// Display buffer resolutions
SPECTRUM_DISPLAY_BINS  :: 1242
WATERFALL_WIDTH        :: 1242
WATERFALL_HEIGHT       :: 484
AUDIO_SCOPE_SAMPLES    :: 360
FILTER_RESP_POINTS     :: 240
LOCKIN_BANK_CHANNELS   :: 151  // -150 Hz to +150 Hz at 2 Hz spacing

// Maximum detected stations and decoded map contacts
MAX_DETECTED_STATIONS  :: 48
MAX_MAP_CONTACTS       :: 64
MAX_DECODED_CHARS      :: 4096
MAX_PADDLE_EVENTS      :: 256

// Home QTH: Lisbon, Portugal (Maidenhead IM58kr)
LISBON_LAT_DEG         :: f64(38.7223)
LISBON_LON_DEG         :: f64(-9.1393)
LISBON_GRID            :: "IM58kr"
EARTH_RADIUS_KM        :: f64(6371.0088)

Filter_Type :: enum i32 {
	Kaiser_FIR = 0,
	Gaussian_FIR,
	Butterworth_IIR,
	Chebyshev_IIR,
	Bessel_IIR,
	Elliptic_IIR,
	Matched_CW,
}

AGC_Mode :: enum i32 {
	Off = 0,
	Fast,
	Medium,
	Slow,
}

Enhance_Mode :: enum i32 {
	Off = 0,
	Coherent_MMSE,
	ByEar_Regen,
}

Waterfall_Palette :: enum i32 {
	P1_Green = 0,
	P7_AmberGreen,
	Tactical_Gold,
	SNR_HeatGreen,
}

Signal_Source :: enum i32 {
	SDRplay_Live = 0,
	Simulator_HF,
}

SDR_Antenna :: enum i32 {
	Ant_A = 0,
	Ant_B,
	Ant_C,
}

CW_Sideband :: enum i32 {
	CW_U = 0,  // Upper sideband convention
	CW_L,      // Lower sideband convention
}

Span_Mode :: enum i32 {
	Full_CW_Band = 0,
	Span_40kHz,
	Span_20kHz,
	Span_5kHz,
	Span_2kHz,
}

Integration_Window :: enum i32 {
	Int_Off = 0,
	Int_0_5s,
	Int_1s,
	Int_2s,
	Int_5s,
	Int_10s,
	Int_30s,
	Int_60s,
}

INTEGRATION_SECONDS := [Integration_Window]f64 {
	.Int_Off  = 0.0,
	.Int_0_5s = 0.5,
	.Int_1s   = 1.0,
	.Int_2s   = 2.0,
	.Int_5s   = 5.0,
	.Int_10s  = 10.0,
	.Int_30s  = 30.0,
	.Int_60s  = 60.0,
}

INTEGRATION_LABELS := [Integration_Window]string {
	.Int_Off  = "OFF",
	.Int_0_5s = "0.5s",
	.Int_1s   = "1s",
	.Int_2s   = "2s",
	.Int_5s   = "5s",
	.Int_10s  = "10s",
	.Int_30s  = "30s",
	.Int_60s  = "60s",
}

FILTER_TYPE_NAMES := [Filter_Type]string {
	.Kaiser_FIR      = "KAISER FIR",
	.Gaussian_FIR    = "GAUSSIAN",
	.Butterworth_IIR = "BUTTERWORTH",
	.Chebyshev_IIR   = "CHEBYSHEV",
	.Bessel_IIR      = "BESSEL IIR",
	.Elliptic_IIR    = "ELLIPTIC",
	.Matched_CW      = "MATCHED CW",
}

BANDWIDTH_PRESETS := [10]f64 {
	25.0, 50.0, 100.0, 150.0, 250.0, 400.0, 500.0, 800.0, 1200.0, 2400.0,
}

TUNING_STEP_PRESETS := [8]f64 {
	1.0, 10.0, 25.0, 50.0, 100.0, 500.0, 1000.0, 5000.0,
}

	// Detected CW carrier on the current CW band (including sub-noise-floor integrated signals)
Detected_Station :: struct {
	freq_hz:       f64,
	offset_hz:     f64,
	inst_db:       f64,
	int_db:        f64,
	dbm:           f64,   // Calibrated antenna power in -dBm
	noise_db:      f64,
	snr_db:        f64,
	z_score:       f64,
	cw_mod_index:  f64,   // Keying modulation index (distinguishes CW from steady spurs)
	is_sub_noise:  bool,  // Detected via deep time integration below instant noise floor
	active:        bool,
}

// Decoded remote CW station with Maidenhead location or Callsign TX origin plotted on the World Map
Map_Contact :: struct {
	grid_buf:       [8]u8,
	grid_len:       int,
	call_buf:       [16]u8,
	call_len:       int,
	city_buf:       [28]u8,
	city_len:       int,
	country_buf:    [28]u8,
	country_len:    int,
	region_buf:     [64]u8, // Formatted "NEAREST CITY, COUNTRY"
	region_len:     int,
	utc_time_buf:   [16]u8, // e.g. "12:04:33 UTC"
	utc_time_len:   int,
	utc_date_buf:   [12]u8, // e.g. "2026-12-12"
	utc_date_len:   int,
	utc_unix_sec:   i64,
	is_exact_grid:  bool, // true = explicit Maidenhead grid in CW; false = Callsign origin
	is_online_reg:  bool, // true = verified/enriched via official online callsign registry
	reg_source_buf: [16]u8,
	reg_source_len: int,
	lat_deg:        f64,
	lon_deg:        f64,
	cell_lat_min:   f64,
	cell_lat_max:   f64,
	cell_lon_min:   f64,
	cell_lon_max:   f64,
	distance_km:    f64,
	distance_nm:    f64,
	distance_mi:    f64,
	azimuth_deg:    f64,
	long_path_km:   f64,
	long_path_az:   f64,
	freq_hz:        f64,
	snr_db:         f64,
	timestamp_sec:  f64,
	active:         bool,
}

// Paddle animation event pushed by the Morse decoder
Paddle_Element :: enum u8 {
	None = 0,
	Dit  = 1,  // Left paddle
	Dah  = 2,  // Right paddle
}

Paddle_Event :: struct {
	elem:        Paddle_Element,
	duration_s:  f64,
	timestamp_s: f64,
}

// All user-adjustable receiver parameters (copied under mutex to DSP thread)
Receiver_Config :: struct {
	// Source & Hardware
	source:            Signal_Source,
	sdr_antenna:       SDR_Antenna,
	sdr_rf_gr_db:      i32,     // 0..59 dB gain reduction (EXTENDED_MIN_GR allows 0 dB for max sensitivity!)
	sdr_lna_state:     i32,     // 0..27 on RSPdx (0 = MAXIMUM sensitivity!)
	sdr_agc_enable:    bool,
	sdr_hdr_enable:    bool,    // RSPdx HDR mode for <2 MHz bands
	sdr_rf_notch:      bool,
	sdr_dab_notch:     bool,
	sdr_bias_t:        bool,
	sdr_if_bw_idx:     int,     // 0=200k, 1=300k, 2=600k (best high-noise CW!), 3=1.536M, 4=5.0M

	// Band & Tuning
	band_index:        int,
	center_freq_hz:    f64,     // Hardware LO / band view center Hz
	tune_freq_hz:      f64,     // Exact CW carrier frequency Hz
	cw_pitch_hz:       f64,     // BFO sidetone pitch (400..1000 Hz, default 650)
	sideband:          CW_Sideband,
	step_index:        int,     // Index into TUNING_STEP_PRESETS
	snap_to_peak:      bool,    // Smart snap within +/-150 Hz when clicking spectrum
	span_mode:         Span_Mode,
	cw_survey:         bool, // Use the narrower Region 1 test windows.

	// Filter Bank
	filter_type:       Filter_Type,
	bw_index:          int,     // Index into BANDWIDTH_PRESETS
	filter_bw_hz:      f64,
	pbt_shift_hz:      f64,     // Passband tuning shift (-400..+400 Hz)
	apf_enable:        bool,    // Audio Peak Filter
	apf_q:             f64,     // 4.0 .. 24.0
	anf_enable:        bool,    // LMS Automatic Notch Filter
	manual_notch:      bool,
	manual_notch_hz:   f64,     // Offset from pitch (-600..+600 Hz)
	nb_enable:         bool,    // Complex Impulse Noise Blanker
	nb_threshold:      f64,     // 2.0 .. 12.0 sigma
	nr_enable:         bool,    // Wiener / Ephraim-Malah Spectral NR
	nr_strength:       f64,     // 0.0 .. 1.0
	agc_mode:          AGC_Mode,

	// Deep Integration & Ultra-9 Weak Signal Enhancement
	int_window:        Integration_Window,
	spur_reject:       bool,    // Reject steady unmodulated PC/SMPS spurs in radiometer!
	rfi_comb_clean:    bool,    // Optional display cleaner for steady unmodulated external RFI combs
	clear_integration: bool,
	enhance_mode:      Enhance_Mode,
	regen_blend:       f64,     // 0.0 (pure spectral) .. 1.0 (pure regenerated tone)
	coherent_track:    bool,    // Auto-track sub-Hz carrier drift
	binaural_audio:    bool,    // Subtle stereo pitch spatialization

	// Audio & Decoder
	volume:            f64,     // 0.0 .. 2.0
	mute:              bool,
	decoder_enable:    bool,
	decoder_auto_wpm:  bool,
	decoder_fixed_wpm: f64,     // Used if auto_wpm == false
	clear_decoder:          bool,
	clear_map:              bool,
	online_callsign_lookup: bool, // Async reverse city/grid lookup from HamDB / FCC Callook / RadioID

	// Display
	waterfall_palette: Waterfall_Palette,
	spec_auto_scale:   bool,    // Automatically frame live noise floor & peaks in dBm/dBFS!
	spec_ref_dbm:      f64,     // Manual top reference level in dBm (e.g. -60 dBm)
	spec_span_db:      f64,     // Vertical dynamic range in dB (default 80 dB)
	wf_min_db:         f64,
	wf_max_db:         f64,
}

// Live snapshot exported from DSP thread -> GUI thread at ~30-60 Hz
DSP_Snapshot :: struct {
	// Spectrum display traces (mapped to current visible span)
	spec_inst_db:      [SPECTRUM_DISPLAY_BINS]f64,
	spec_peak_db:      [SPECTRUM_DISPLAY_BINS]f64,
	spec_int_db:       [SPECTRUM_DISPLAY_BINS]f64,
	spec_noise_db:     [SPECTRUM_DISPLAY_BINS]f64,
	spec_z_score:      [SPECTRUM_DISPLAY_BINS]f64,
	view_start_hz:     f64,
	view_end_hz:       f64,
	waterfall_seq:     u64,
	waterfall_row_db:  [WATERFALL_WIDTH]f64,
	waterfall_row_z:   [WATERFALL_WIDTH]f64,

	// Detected stations across CW band
	stations:          [MAX_DETECTED_STATIONS]Detected_Station,
	station_count:     int,

	// Audio scope, filter response, and Ultra-9 lock-in correlator bank
	audio_scope:       [AUDIO_SCOPE_SAMPLES]f64,
	prob_scope:        [AUDIO_SCOPE_SAMPLES]f64,
	filter_resp_db:    [FILTER_RESP_POINTS]f64,
	lockin_power:      [LOCKIN_BANK_CHANNELS]f64,
	lockin_peak_hz:    f64,
	lockin_coherence:  f64,

	// Signal meters & telemetry
	signal_dbm:        f64,     // Calibrated S-meter reading in dBm
	s_units:           f64,     // 0..9 + over-S9
	raw_snr_db:        f64,
	enhanced_snr_db:   f64,
	snr_gain_db:       f64,
	tune_freq_hz:      f64, // Dial that this lock measurement belongs to
	zero_beat_err_hz:  f64,     // Offset from exact CW carrier (-150..+150 Hz)
	carrier_locked:    bool,
	key_down:          bool,
	key_prob:          f64,
	active_element:    Paddle_Element,

	// Morse decoder telemetry
	decoded_wpm:       f64,
	dit_ms:            f64,
	decoder_conf:      f64,
	current_symbols:   [16]u8,
	current_sym_len:   int,
	decoded_text:      [MAX_DECODED_CHARS]u8,
	decoded_len:       int,
	decoded_seq:       u64,
	last_callsign:     [16]u8,
	last_call_len:     int,
	last_grid:         [8]u8,
	last_grid_len:     int,

	// Paddle animation event ring
	paddle_events:     [MAX_PADDLE_EVENTS]Paddle_Event,
	paddle_write_idx:  u64,

	// Decoded Maidenhead World Map contacts
	contacts:          [MAX_MAP_CONTACTS]Map_Contact,
	contact_count:     int,
	selected_contact:  int,

	// Hardware & Multi-core Performance Telemetry
	sdr_connected:     bool,
	sdr_device_name:   [64]u8,
	sdr_device_len:    int,
	sdr_serial:        [64]u8,
	sdr_serial_len:    int,
	sdr_overload:      bool,
	sdr_callbacks:     u64,
	sdr_dropped:       u64,     // Ring buffer overflows (0 = zero lost samples)
	sdr_usb_gaps:      u64,     // USB firstSampleNum discontinuities (0 = zero dropped packets)
	sdr_samples_sec:   f64,
	sdr_curr_gain_db:  f64,     // Real-time total RF+IF gain in dB from SDRplay API (for -dBm calibration!)
	dbm_offset_db:     f64,     // dBm = dBFS + dbm_offset_db
	band_noise_dbfs:   f64,     // Live median band noise floor per FFT bin (dBFS)
	band_noise_dbm:    f64,     // Live median band noise floor per FFT bin (dBm)
	cpu_worker_count:  int,
	dsp_load_pct:      f64,
	int_elapsed_sec:   f64,
	int_gain_db:       f64,
}

// Global synchronized bridge between GUI thread and DSP/SDR/Audio threads
App_Shared :: struct {
	cfg_mutex:       sync.Mutex,
	cfg:             Receiver_Config,
	cfg_version:     u64,

	snap_mutex:      sync.Mutex,
	snap:            DSP_Snapshot,

	// Interactive manual paddle test trigger from GUI
	manual_dit_down: bool,
	manual_dah_down: bool,

	// Shutdown coordination
	running:         bool,
	start_time:      time.Time,
}

default_receiver_config :: proc() -> Receiver_Config {
	b := AMATEUR_CW_BANDS[5] // Start on 40m CW (7.000 - 7.040 MHz) — classic global & PT CW band!
	return Receiver_Config {
		source            = .SDRplay_Live,
		sdr_antenna       = .Ant_A,
		sdr_rf_gr_db      = 20,    // High-sensitivity start (EXTENDED_MIN_GR allows 0..59 dB)
		sdr_lna_state     = 0,     // LNA state 0 = MAXIMUM sensitivity / lowest Noise Figure!
		sdr_agc_enable    = true,
		sdr_hdr_enable    = false,
		sdr_rf_notch      = false,
		sdr_dab_notch     = false,
		sdr_bias_t        = false,
		sdr_if_bw_idx     = 2,     // BW_0_600 default: rejects out-of-band broadcast QRM while 6 MSPS 14-bit runs!

		band_index        = 5,
		center_freq_hz    = b.center_hz,
		tune_freq_hz      = b.default_tune_hz,
		cw_pitch_hz       = 650.0,
		sideband          = .CW_U,
		step_index        = 2,    // 25 Hz default narrowband CW step
		snap_to_peak      = true,
		span_mode         = .Full_CW_Band,

		filter_type       = .Kaiser_FIR,
		bw_index          = 4,    // 250 Hz default narrowband CW filter
		filter_bw_hz      = 250.0,
		pbt_shift_hz      = 0.0,
		apf_enable        = true,
		apf_q             = 10.0,
		anf_enable        = false,
		manual_notch      = false,
		manual_notch_hz   = 250.0,
		nb_enable         = true,
		nb_threshold      = 5.0,
		nr_enable         = true,
		nr_strength       = 0.65,
		agc_mode          = .Medium,

		int_window        = .Int_5s,
		spur_reject       = true,
		rfi_comb_clean    = false,
		clear_integration = false,
		enhance_mode      = .Coherent_MMSE,
		regen_blend       = 0.70,
		coherent_track    = true,
		binaural_audio    = false,

		volume            = 0.85,
		mute              = false,
		decoder_enable    = true,
		decoder_auto_wpm  = true,
		decoder_fixed_wpm = 20.0,
		clear_decoder          = false,
		clear_map              = false,
		online_callsign_lookup = true,

		waterfall_palette = .P1_Green,
		spec_auto_scale   = true,
		spec_ref_dbm      = -55.0,
		spec_span_db      = 80.0,
		wf_min_db         = -90.0,
		wf_max_db         = -42.0,
	}
}

elapsed_seconds :: proc(shared: ^App_Shared) -> f64 {
	return time.duration_seconds(time.since(shared.start_time))
}
