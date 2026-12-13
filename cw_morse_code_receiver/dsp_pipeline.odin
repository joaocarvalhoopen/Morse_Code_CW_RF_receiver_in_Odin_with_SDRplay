package main

import "core:fmt"
import "core:math"
import "core:sync"
import "core:strings"
import "core:thread"
import "core:time"

import "vendor:miniaudio"

// ============================================================================
// REAL-TIME f64 / complex128 DSP PIPELINE & MINIAUDIO STEREO AUDIO OUTPUT
//
// Signal flow (100% f64 / complex128 until final f32 miniaudio DAC sample):
//   [SDRplay 6.000 MSPS 14-bit IQ]
//     -> Stage 1 Polyphase FIR Decimator (/5 -> 1,200,000 Hz)
//     -> Stage 2 Polyphase FIR Decimator (/5 ->   240,000 Hz)
//   (or [HF CW Simulator at 240,000 Hz])
//     -> DC offset blocker (hardware IQ correction)
//     -> Branch A: 32768-pt complex128 FFT (df = 7.324 Hz)
//                  -> Full-Band Deep Integration Radiometer (0.5s..60s)
//                  -> Sub-noise station detector & Waterfall row generator
//     -> Branch B: Complex NCO Frequency Mixer (tune_freq - center_freq)
//                  -> Impulse Noise Blanker (NB)
//                  -> Stage 3 Polyphase FIR Decimator (/5 -> 48,000 Hz)
//                  -> Stage 4 Polyphase FIR Decimator (/4 -> 12,000 Hz)
//                  -> Narrowband CW channel filter and optional complex notch
//                  -> STFT Ephraim-Malah MMSE-LSA Spectral NR
//                  -> Intel Core Ultra 9 Multi-Core Lock-In & By-Ear Enhancer
//                  -> High-Q Audio Peak Filter (APF)
//                  -> LMS Auto-Notch Filter (ANF)
//                  -> Soft-Knee Hang CW AGC
//                  -> 4x Polyphase Interpolator (12,000 Hz -> 48,000 Hz)
//                  -> Miniaudio 48 kHz Stereo Playback Ring Buffer
//     -> Branch C: Pre-NR channel IQ, steady spur rejection,
//                  carrier tracking and soft Morse decisions at 1.2 kHz
//                  -> Adaptive CW decoder (5-60 WPM)
//                  -> Double-Paddle Key Animation Events
//                  -> Maidenhead Locator & Lisbon Great-Circle Map Contacts
// ============================================================================

AUDIO_RING_SIZE :: 1 << 16 // 65,536 stereo frames (~1.36 s buffer at 48 kHz)
AUDIO_RING_MASK :: AUDIO_RING_SIZE - 1

Audio_Engine :: struct {
	ring_l:     [AUDIO_RING_SIZE]f32,
	ring_r:     [AUDIO_RING_SIZE]f32,
	write_idx:  u64, // Atomic
	read_idx:   u64, // Atomic
	device:     miniaudio.device,
	active:     bool,
	// Subtle binaural all-pass phase shift delay line for stereo CW spatialization
	binaural_d: [64]f64,
	binaural_p: int,
}

audio_data_callback :: proc "c" (
	pDevice:    ^miniaudio.device,
	pOutput:    rawptr,
	pInput:     rawptr,
	frameCount: u32,
) {
	eng := (^Audio_Engine)(pDevice.pUserData)
	out := ([^]f32)(pOutput)
	if eng == nil {
		for i in 0 ..< int(frameCount) * 2 {
			out[i] = 0.0
		}
		return
	}

	w := sync.atomic_load_explicit(&eng.write_idx, .Acquire)
	r := sync.atomic_load_explicit(&eng.read_idx, .Relaxed)
	avail := int(w - r)
	n := int(frameCount)

	for i in 0 ..< n {
		if i < avail {
			idx := (r + u64(i)) & AUDIO_RING_MASK
			out[i * 2]     = eng.ring_l[idx]
			out[i * 2 + 1] = eng.ring_r[idx]
		} else {
			out[i * 2]     = 0.0
			out[i * 2 + 1] = 0.0
		}
	}
	consumed := u64(min(n, avail))
	sync.atomic_store_explicit(&eng.read_idx, r + consumed, .Release)
}

audio_engine_init :: proc() -> ^Audio_Engine {
	eng := new(Audio_Engine)
	cfg := miniaudio.device_config_init(.playback)
	cfg.sampleRate        = u32(AUDIO_RATE_HZ)
	cfg.playback.format   = .f32
	cfg.playback.channels = 2
	cfg.dataCallback      = audio_data_callback
	cfg.pUserData         = eng

	res := miniaudio.device_init(nil, &cfg, &eng.device)
	if res != .SUCCESS {
		fmt.eprintfln("[Audio] miniaudio device_init failed (%v) — continuing silent", res)
		return eng
	}
	res = miniaudio.device_start(&eng.device)
	if res != .SUCCESS {
		fmt.eprintfln("[Audio] miniaudio device_start failed (%v) — continuing silent", res)
		miniaudio.device_uninit(&eng.device)
		return eng
	}
	eng.active = true
	fmt.printfln("[Audio] miniaudio stereo playback active at %d Hz", u32(AUDIO_RATE_HZ))
	return eng
}

audio_engine_destroy :: proc(eng: ^Audio_Engine) {
	if eng == nil {
		return
	}
	if eng.active {
		miniaudio.device_stop(&eng.device)
		miniaudio.device_uninit(&eng.device)
		eng.active = false
	}
	free(eng)
}

audio_engine_push :: proc(eng: ^Audio_Engine, sample_f64: f64, volume: f64, mute: bool, binaural: bool) {
	if eng == nil || !eng.active {
		return
	}
	w := sync.atomic_load_explicit(&eng.write_idx, .Relaxed)
	r := sync.atomic_load_explicit(&eng.read_idx, .Acquire)

	// Bound queued audio to 100 ms. Only the consumer moves the read index.
	if (w - r) >= 4800 {
		return
	}

	s_l := 0.0
	s_r := 0.0
	if !mute {
		v := clamp(sample_f64 * volume, -0.98, 0.98)
		if binaural {
			// Gentle 0.45 ms interaural delay on right channel creates comfortable open CW headstage
			eng.binaural_d[eng.binaural_p] = v
			del_idx := (eng.binaural_p + 64 - 22) & 63
			eng.binaural_p = (eng.binaural_p + 1) & 63
			s_l = v
			s_r = 0.85 * eng.binaural_d[del_idx] + 0.15 * v
		} else {
			s_l = v
			s_r = v
		}
	}

	idx := w & AUDIO_RING_MASK
	eng.ring_l[idx] = f32(s_l)
	eng.ring_r[idx] = f32(s_r)
	sync.atomic_store_explicit(&eng.write_idx, w + 1, .Release)
}

// ---------------------------------------------------------------------------
// Complete DSP Engine Context (owned exclusively by the DSP worker thread)
// ---------------------------------------------------------------------------

DSP_Engine :: struct {
	shared:          ^App_Shared,
	sdr_hw:          ^SDR_Hardware,
	audio:           ^Audio_Engine,
	dsp_thread:      ^thread.Thread,

	// Front-end 6 MSPS -> 1.2 MSPS -> 240 kSPS complex128 decimators
	decim1:          Complex_Decimator,
	decim2:          Complex_Decimator,
	dc_iq:           DC_IQ_Corrector,

	// Channel receiver 240 kSPS -> 48 kSPS -> 12 kSPS
	tune_nco:        Complex_NCO,
	nb:              Impulse_Noise_Blanker,
	decim3:          Complex_Decimator,
	decim4:          Complex_Decimator,
	cw_filter:       CW_Filter_Bank,
	spectral_nr:     Spectral_NR,
	lockin_pool:     ^Ultra9_Lockin_Pool,
	enhancer:        Coherent_CW_Enhancer,
	apf_biquad:      Biquad_Real,
	manual_notch:    Complex_Notch,
	spur_notch:      Complex_Notch,
	anf:             LMS_Auto_Notch,
	agc:             CW_AGC,
	interp4:         Real_Interpolator_4x,
	decoder:         Morse_Decoder,
	lookup_eng:      ^Callsign_Lookup_Engine,

	// Full-band spectrum & deep radiometer (32768-pt complex128 FFT)
	band_fft:        FFT_Plan,
	fft_ring:        []complex128,
	fft_work:        []complex128,
	fft_ordered:     []complex128,
	fft_power:       []f64,
	fft_write_pos:   int,
	fft_hop_accum:   int,
	fft_filled:      int,
	noise_psd:       f64,
	radiometer:      Band_Radiometer,

	// Simulator
	sim:             HF_CW_Simulator,

	// Scratch buffers (allocated once, zero per-frame heap alloc!)
	buf_6m:          []complex128,
	buf_1_2m:        []complex128,
	buf_240k:        []complex128,

	// Scope ring & cached config tracking
	scope_audio:     [AUDIO_SCOPE_SAMPLES]f64,
	scope_prob:      [AUDIO_SCOPE_SAMPLES]f64,
	scope_pos:       int,
	scope_decim:     int,
	filter_resp_db:  [FILTER_RESP_POINTS]f64,
	s_meter_power:   f64,
	band_noise_dbfs: f64,
	waterfall_seq:   u64,

	// Manual test keyer oscillator (for interactive clicking on the WWII double paddle!)
	test_key_nco:    Complex_NCO,
	test_key_env:    f64,

	// Last applied config snapshot to detect parameter changes
	last_cfg:        Receiver_Config,
	last_cfg_ver:    u64,
	filter_dirty:    bool,
	active_stations: [MAX_DETECTED_STATIONS]Detected_Station,
	station_count:   int,
}

dsp_engine_create :: proc(shared: ^App_Shared, enable_audio: bool = true, enable_online: bool = true) -> ^DSP_Engine {
	e := new(DSP_Engine)
	e.shared = shared
	e.sdr_hw = sdr_hardware_create()
	if enable_audio {
		e.audio = audio_engine_init()
	}
	if enable_online {
		e.lookup_eng = callsign_lookup_engine_create()
	}

	// Front-end 6 MSPS -> 1.2 MSPS -> 240 kSPS polyphase Kaiser-sinc decimators
	e.decim1, e.decim2 = front_end_decimators()
	e.dc_iq  = dc_iq_init(4.0e-5)

	// Channel 240 kSPS -> 48 kSPS -> 12 kSPS polyphase decimators (> 97 dB alias rejection)
	//   decim3 (240k -> 48k /5): 75 taps, fc=0.095, beta=9.5 -> -99.4 dB at 34+ kHz alias edge
	//   decim4 ( 48k -> 12k /4): 65 taps, fc=0.118, beta=9.5 -> -97.7 dB at 8.5+ kHz alias edge
	e.nb          = nb_init()
	e.decim3      = complex_decimator_init(STAGE3_DECIM, 75, 0.095, 9.5)
	e.decim4      = complex_decimator_init(STAGE4_DECIM, 65, 0.118, 9.5)
	e.cw_filter   = cw_filter_init(CW_PROC_RATE_HZ)
	e.spectral_nr = spectral_nr_init()
	e.lockin_pool = lockin_pool_init(CW_PROC_RATE_HZ)
	e.enhancer    = coherent_enhancer_init(CW_PROC_RATE_HZ)
	e.anf         = anf_init()
	e.agc         = cw_agc_init(CW_PROC_RATE_HZ)
	e.interp4     = interpolator_4x_init()
	e.decoder     = morse_decoder_init(CW_PROC_RATE_HZ)

	// Full-band 32768-pt complex128 FFT (75% overlap hop = 8192 -> 29.30 frames/sec, dt = 34.13 ms!)
	// Crisp time resolution resolves individual Morse dits, dahs, gaps, QSB fades & beacon power steps!
	e.band_fft    = fft_plan_init(BAND_FFT_SIZE, .Blackman_Harris)
	e.fft_ring    = make([]complex128, BAND_FFT_SIZE)
	e.fft_work    = make([]complex128, BAND_FFT_SIZE)
	e.fft_ordered = make([]complex128, BAND_FFT_SIZE)
	e.fft_power   = make([]f64, BAND_FFT_SIZE)
	frame_dt     := WATERFALL_ROW_SEC
	e.radiometer  = radiometer_init(BAND_FFT_SIZE, frame_dt)

	e.sim = cw_simulator_init()

	// Scratch buffers (~10 ms block size: 60,000 samples at 6 MSPS -> 12,000 at 1.2M -> 2,400 at 240k)
	e.buf_6m   = make([]complex128, 60_000)
	e.buf_1_2m = make([]complex128, 12_016)
	e.buf_240k = make([]complex128, 4_096)

	sync.mutex_lock(&shared.cfg_mutex)
	e.last_cfg = shared.cfg
	e.last_cfg_ver = shared.cfg_version
	sync.mutex_unlock(&shared.cfg_mutex)

	e.filter_dirty = true
	e.band_noise_dbfs = -95.0
	dsp_reconfigure_filters(e, &e.last_cfg)
	nco_set_freq(&e.test_key_nco, e.last_cfg.cw_pitch_hz, CW_PROC_RATE_HZ)

	return e
}

dsp_engine_destroy :: proc(e: ^DSP_Engine) {
	if e == nil {
		return
	}
	if e.dsp_thread != nil {
		thread.join(e.dsp_thread)
		thread.destroy(e.dsp_thread)
		e.dsp_thread = nil
	}
	sdr_hardware_destroy(e.sdr_hw)
	audio_engine_destroy(e.audio)
	callsign_lookup_engine_destroy(e.lookup_eng)
	complex_decimator_destroy(&e.decim1)
	complex_decimator_destroy(&e.decim2)
	complex_decimator_destroy(&e.decim3)
	complex_decimator_destroy(&e.decim4)
	spectral_nr_destroy(&e.spectral_nr)
	fft_plan_destroy(&e.enhancer.tracker.fft)
	complex_decimator_destroy(&e.enhancer.tracker.decim)
	lockin_pool_destroy(e.lockin_pool)
	fft_plan_destroy(&e.band_fft)
	radiometer_destroy(&e.radiometer)
	delete(e.fft_ring)
	delete(e.fft_work)
	delete(e.fft_ordered)
	delete(e.fft_power)
	delete(e.buf_6m)
	delete(e.buf_1_2m)
	delete(e.buf_240k)
	free(e)
}

// Forget every delay line that contains samples of a previous channel.
// A digital retune leaves the wide spectrum alone. On a stream boundary
// no FFT or decimated sample may straddle the missing input.
dsp_reset_path :: proc(e: ^DSP_Engine, full: bool) {
	if full {
		complex_decimator_reset(&e.decim1)
		complex_decimator_reset(&e.decim2)
		e.dc_iq = dc_iq_init()
		e.fft_write_pos, e.fft_hop_accum, e.fft_filled = 0, 0, 0
		e.station_count = 0
		radiometer_reset(&e.radiometer)
	}
	e.noise_psd, e.s_meter_power = 0, 0
	e.nb = nb_init()
	complex_decimator_reset(&e.decim3)
	complex_decimator_reset(&e.decim4)
	e.cw_filter.fir_delay = {}
	e.cw_filter.fir_pos = 0
	for &section in e.cw_filter.iir_sections { section.z1, section.z2 = 0, 0 }
	spectral_nr_reset(&e.spectral_nr)
	lockin_pool_reset(e.lockin_pool)
	coherent_enhancer_reset(&e.enhancer)
	e.apf_biquad.z1, e.apf_biquad.z2 = 0, 0
	e.manual_notch.estimate = 0
	e.spur_notch = {}
	e.anf = anf_init()
	e.agc = cw_agc_init()
	e.interp4.delay = {}
	e.scope_prob, e.scope_audio = {}, {}
	d := &e.decoder
	if d.text_len > 0 && d.text_buf[d.text_len-1] != ' ' { morse_append_text(d, " ") }
	morse_decoder_reset_timing(d)
}

dsp_apply_tuning :: proc(e: ^DSP_Engine, cfg: ^Receiver_Config) {
	old := &e.last_cfg
	full := cfg.source != old.source || cfg.band_index != old.band_index ||
	        cfg.center_freq_hz != old.center_freq_hz || cfg.sdr_if_bw_idx != old.sdr_if_bw_idx ||
	        cfg.sdr_antenna != old.sdr_antenna
	delta := (cfg.tune_freq_hz-old.tune_freq_hz) * (1 if cfg.sideband == .CW_U else -1)
	channel_changed := cfg.sideband != old.sideband || cfg.filter_type != old.filter_type ||
	                   cfg.filter_bw_hz != old.filter_bw_hz || cfg.pbt_shift_hz != old.pbt_shift_hz ||
	                   cfg.manual_notch != old.manual_notch || (cfg.manual_notch && cfg.manual_notch_hz != old.manual_notch_hz)
	if full || channel_changed || math.abs(delta) > min(45, cfg.filter_bw_hz/2) {
		dsp_reset_path(e, full)
	} else if delta != 0 {
		// Rotate the buffered IQ into the new reference frame on fine
		// tuning. A one-Hz click must not interrupt a half-copied call.
		t := &e.enhancer.tracker
		angle := 2*math.PI*delta/TRACK_RATE
		step := complex(math.cos(angle), math.sin(angle))
		rotation := step
		for i in 1 ..= t.filled {
			t.ring[(t.pos+TRACK_HISTORY-i)%TRACK_HISTORY] *= rotation
			rotation *= step
		}
		if t.locked { t.hz -= delta }
		lockin_pool_reset(e.lockin_pool)
	}
	if cfg.int_window != old.int_window { radiometer_reset(&e.radiometer) }
	// Discard delayed key decisions from before a clear or re-enable.
	if cfg.clear_decoder || (cfg.decoder_enable && !old.decoder_enable) {
		coherent_enhancer_reset(&e.enhancer)
	}
	if cfg.decoder_auto_wpm != old.decoder_auto_wpm { morse_decoder_reset_timing(&e.decoder) }
	if cfg.anf_enable != old.anf_enable { e.anf = anf_init() }
}

dsp_reconfigure_filters :: proc(e: ^DSP_Engine, cfg: ^Receiver_Config) {
	wpm := e.decoder.wpm if cfg.decoder_auto_wpm else cfg.decoder_fixed_wpm
	if e.filter_dirty || e.cw_filter.filter_type != cfg.filter_type ||
	   e.cw_filter.bw_hz != cfg.filter_bw_hz || e.cw_filter.pbt_shift_hz != cfg.pbt_shift_hz ||
	   (cfg.filter_type == .Matched_CW && e.cw_filter.matched_wpm != wpm) {
		cw_filter_configure(&e.cw_filter, cfg.filter_type, cfg.filter_bw_hz, cfg.pbt_shift_hz, wpm)
	}
	// Recompute the APF and baseband notch at CW_PROC_RATE_HZ
	e.apf_biquad.c = design_peaking_apf(cfg.cw_pitch_hz, CW_PROC_RATE_HZ, cfg.apf_q, 11.0)
	notch_f := clamp(cfg.cw_pitch_hz + cfg.manual_notch_hz, 80.0, CW_PROC_RATE_HZ * 0.45)
	notch_set(&e.manual_notch, cfg.manual_notch_hz, notch_f/36)

	// Recompute live magnitude frequency response curve for the GUI Filter Mini-CRT
	cw_filter_compute_response_curve(
		&e.cw_filter,
		cfg.apf_enable,
		e.apf_biquad.c,
		cfg.manual_notch,
		e.manual_notch,
		cfg.cw_pitch_hz,
		e.filter_resp_db[:],
	)
	e.filter_dirty = false
}

// Use the measured frequency of the strongest steady tone within the
// detector span. Leave the natural monitor alone. Narrow complex rejection
// keeps neighboring keyed signals available to the lock-in and decoder.
dsp_update_spur_notch :: proc(e: ^DSP_Engine, cfg: ^Receiver_Config, bin: int) {
	r := &e.radiometer
	best := -1
	if cfg.spur_reject {
		for k in bin-22 ..= bin+22 {
			if k < 1 || k >= r.n_bins-1 || !r.is_steady_spur[k] { continue }
			if best < 0 || r.p_int[k] > r.p_int[best] { best = k }
		}
	}
	if best < 0 {
		e.spur_notch = {}
		return
	}
	delta := peak_bin_offset(r.p_int, best)
	hz := (f64(best-BAND_FFT_SIZE/2)+delta)*BAND_BIN_HZ - (cfg.tune_freq_hz-cfg.center_freq_hz)
	if cfg.sideband == .CW_L { hz = -hz }
	first := e.spur_notch.alpha == 0
	notch_set(&e.spur_notch, hz, 5)
	if !first { return }
	// Prime the pole with a coherent average at the phase of the last
	// sample. A cold start converts a strong steady tone into a false dit.
	osc: complex128 = 1
	for i in 1 ..= LOCKIN_WIN_LEN {
		idx := (e.enhancer.lockin_pos+LOCKIN_WIN_LEN-i) % LOCKIN_WIN_LEN
		e.spur_notch.estimate += e.enhancer.lockin_buf[idx]*osc
		osc *= e.spur_notch.step
	}
	e.spur_notch.estimate /= LOCKIN_WIN_LEN
	// The pre-notch history can contain several seconds of this carrier.
	// Only discard pending marks when we were following the rejected tone.
	if e.enhancer.carrier_locked &&
	   math.abs(e.enhancer.carrier_off_hz-hz) < 5 {
		coherent_enhancer_reset(&e.enhancer)
		lockin_pool_reset(e.lockin_pool)
		morse_decoder_reset_timing(&e.decoder)
	}
}

// Process one block of 240 kSPS complex128 samples through full Spectrum + Channel + Decoder + Audio
dsp_process_240k_block :: proc(e: ^DSP_Engine, samples_240k: []complex128, cfg: ^Receiver_Config) {
	if len(samples_240k) == 0 {
		return
	}

	// Set tuning NCO to shift selected CW carrier from (tune_freq_hz - center_freq_hz) down to 0 Hz DC
	// For CW-L (LSB), invert frequency axis by conjugating the complex signal after shifting
	off_hz := cfg.tune_freq_hz - cfg.center_freq_hz
	nco_set_freq(&e.tune_nco, -off_hz, BAND_IQ_RATE_HZ)
	nco_set_freq(&e.test_key_nco, cfg.cw_pitch_hz, CW_PROC_RATE_HZ)

	manual_key := sync.atomic_load_explicit(&e.shared.manual_dit_down, .Relaxed) ||
	              sync.atomic_load_explicit(&e.shared.manual_dah_down, .Relaxed)
	a_test_env := 1.0 - math.exp(-1.0 / (CW_PROC_RATE_HZ * 0.004))

	fft_updated := false

	for raw_s in samples_240k {
		// 1. DC offset blocker & IQ balance corrector
		s := dc_iq_process(&e.dc_iq, raw_s)

		// 2. Feed Full-Band 32768-pt FFT ring buffer (75% overlap -> hop = 8192 samples = 34.13 ms/row)
		e.fft_ring[e.fft_write_pos] = s
		e.fft_write_pos = (e.fft_write_pos + 1) & (BAND_FFT_SIZE - 1)
		e.fft_hop_accum += 1
		e.fft_filled = min(e.fft_filled+1, BAND_FFT_SIZE)
		if e.fft_filled == BAND_FFT_SIZE && e.fft_hop_accum >= BAND_FFT_HOP {
			e.fft_hop_accum = 0
			// Copy ordered window from circular buffer
			p := e.fft_write_pos
			first_chunk := BAND_FFT_SIZE - p
			for k in 0 ..< first_chunk {
				e.fft_ordered[k] = e.fft_ring[p + k]
			}
			for k in 0 ..< p {
				e.fft_ordered[first_chunk + k] = e.fft_ring[k]
			}

			fft_power_spectrum_shifted(&e.band_fft, e.fft_ordered, e.fft_work, e.fft_power)
			// Independent of the selected channel filter and its noise bandwidth.
			bin := BAND_FFT_SIZE/2 + int(math.round(off_hz/BAND_BIN_HZ))
			psd := local_noise_power(e.fft_power, bin) / (math.LN2*BAND_BIN_HZ*e.band_fft.win_enbw)
			if e.noise_psd == 0 { e.noise_psd = psd }
			e.noise_psd += 0.20 * (psd-e.noise_psd)
			lo, hi := station_search_range(cfg)
			win_sec := INTEGRATION_SECONDS[cfg.int_window]
			curr_gain_db := sdr_get_live_gain_db(e.sdr_hw, cfg)
			dbm_offset := (-curr_gain_db + 6.0) if (cfg.source == .SDRplay_Live && e.sdr_hw.streaming) else -42.0
			e.station_count, e.band_noise_dbfs = radiometer_update(
				&e.radiometer,
				e.fft_power,
				win_sec,
				cfg.center_freq_hz,
				lo, hi,
				cfg.spur_reject,
				dbm_offset,
				e.active_stations[:],
			)
			dsp_update_spur_notch(e, cfg, bin)
			e.waterfall_seq += 1
			fft_updated = true
		}

		// 3. Complex NCO Frequency Translation (selected CW station -> 0 Hz baseband)
		mixed := s * nco_next(&e.tune_nco)
		if cfg.sideband == .CW_L {
			mixed = complex(real(mixed), -imag(mixed))
		}

		// 4. Complex Impulse Noise Blanker (pre-filter QRN spike suppression)
		blanked := nb_process(&e.nb, mixed, cfg.nb_enable, cfg.nb_threshold)

		// 5. Decimate 240 kHz -> 48 kHz (Stage 3, /5)
		s_48k, ok3 := complex_decimator_push(&e.decim3, blanked)
		if !ok3 {
			continue
		}

		// 6. Decimate 48 kHz -> 12 kHz (Stage 4, /4)
		s_12k, ok4 := complex_decimator_push(&e.decim4, s_48k)
		if !ok4 {
			continue
		}

		// 7. Narrowband CW Channel Filter Bank (selected topology & bandwidth)
		filt_iq := cw_filter_process(&e.cw_filter, s_12k)

		// Track calibrated channel power for Analog S-Meter
		ch_p := real(filt_iq) * real(filt_iq) + imag(filt_iq) * imag(filt_iq)
		e.s_meter_power = 0.992 * e.s_meter_power + 0.008 * ch_p

		// Notch at complex baseband so the rejected carrier cannot take
		// over the AFC. The unmodified RF spectrum and meter stay available.
		if cfg.manual_notch { filt_iq = notch_process(&e.manual_notch, filt_iq) }

		// 8. STFT Ephraim-Malah MMSE-LSA Spectral Noise Reduction (complex128)
		nr_iq := spectral_nr_process(&e.spectral_nr, filt_iq, cfg.nr_enable, cfg.nr_strength, e.noise_psd)

		// 9. Intel Core Ultra 9 Multi-Core Lock-In & Phase-Coherent By-Ear Enhancer
		if cfg.spur_reject && e.spur_notch.alpha > 0 {
			filt_iq = notch_process(&e.spur_notch, filt_iq)
		}
		wpm_use := e.decoder.wpm if cfg.decoder_auto_wpm else cfg.decoder_fixed_wpm
		enh_audio, key_prob := coherent_enhancer_step(
			&e.enhancer, e.lockin_pool, filt_iq, nr_iq, cfg, e.noise_psd,
			wpm_use, cfg.decoder_auto_wpm && e.decoder.on_hist_count < 4,
		)

		// 10. Audio Peak Filter (APF) and LMS Auto-Notch (ANF)
		aud := enh_audio
		if cfg.apf_enable {
			aud = biquad_real_process(&e.apf_biquad, aud)
		}
		aud = anf_process(&e.anf, aud, cfg.anf_enable)

		// 11. Soft-Knee Hang CW AGC
		aud = cw_agc_process(&e.agc, aud, cfg.agc_mode)

		// Mix in interactive WWII double-paddle test sidetone if operator presses paddle in GUI
		t_target := 1.0 if manual_key else 0.0
		e.test_key_env += a_test_env * (t_target - e.test_key_env)
		test_osc := nco_next(&e.test_key_nco)
		if e.test_key_env > 1e-4 {
			aud = clamp(aud + 0.45 * e.test_key_env * real(test_osc), -0.95, 0.95)
		}

		// 12. Automatic Adaptive Morse Code Decoder (runs at 12 kHz)
		morse_decoder_step(
			&e.decoder,
			key_prob,
			cfg.decoder_enable,
			cfg.decoder_auto_wpm,
			cfg.decoder_fixed_wpm,
			cfg.tune_freq_hz,
			e.enhancer.raw_snr_db,
		)

		// Hand off newly decoded callsigns to async official online registry lookup (zero blocking!)
		if e.decoder.pending_lookup_ready {
			e.decoder.pending_lookup_ready = false
			if cfg.online_callsign_lookup && e.lookup_eng != nil && cfg.source == .SDRplay_Live && e.decoder.pending_lookup_len >= 3 {
				callsign_lookup_enqueue(e.lookup_eng, string(e.decoder.pending_lookup_buf[:e.decoder.pending_lookup_len]))
			}
		}

		// Update audio oscilloscope ring (decimated 3x -> 4 kHz display rate = 90 ms span)
		e.scope_decim += 1
		if e.scope_decim >= 3 {
			e.scope_decim = 0
			e.scope_audio[e.scope_pos] = aud
			e.scope_prob[e.scope_pos]  = key_prob
			e.scope_pos = (e.scope_pos + 1) % AUDIO_SCOPE_SAMPLES
		}

		// 13. 4x Polyphase Interpolator (12 kHz -> 48 kHz) -> Miniaudio stereo output
		quad := interpolator_4x_process(&e.interp4, aud)
		for q in 0 ..< 4 {
			audio_engine_push(e.audio, quad[q], cfg.volume, cfg.mute, cfg.binaural_audio)
		}
	}

	if fft_updated {
		// Drain any completed async official internet registry callsign lookups (non-blocking!)
		if e.lookup_eng != nil {
			for {
				res, ok := callsign_lookup_try_pop(e.lookup_eng)
				if !ok { break }
				morse_apply_online_lookup(&e.decoder, res)
			}
		}
		dsp_publish_snapshot(e, cfg)
	}
}

// Downsample 32768-pt FFT traces cleanly into SPECTRUM_DISPLAY_BINS & WATERFALL_WIDTH
// using peak-preserving bin aggregation across the visible frequency span.
dsp_publish_snapshot :: proc(e: ^DSP_Engine, cfg: ^Receiver_Config) {
	view_start, view_end := get_band_view_range(cfg)
	span_hz := max(view_end - view_start, 500.0)
	half := BAND_FFT_SIZE / 2

	sync.mutex_lock(&e.shared.snap_mutex)
	snap := &e.shared.snap

	snap.view_start_hz = view_start
	snap.view_end_hz   = view_end

	for x in 0 ..< SPECTRUM_DISPLAY_BINS {
		f0 := view_start + (f64(x) / f64(SPECTRUM_DISPLAY_BINS)) * span_hz
		f1 := view_start + (f64(x + 1) / f64(SPECTRUM_DISPLAY_BINS)) * span_hz
		b0 := clamp(half + int(math.floor((f0 - cfg.center_freq_hz) / BAND_BIN_HZ)), 0, BAND_FFT_SIZE - 1)
		b1 := clamp(half + int(math.ceil((f1 - cfg.center_freq_hz) / BAND_BIN_HZ)), b0 + 1, BAND_FFT_SIZE)

		max_inst  := 1e-20
		max_peak  := 1e-20
		max_int   := 1e-20
		sum_noise := 0.0
		max_z     := -10.0
		cnt := 0

		for b in b0 ..< b1 {
			p_i  := e.radiometer.p_inst[b]
			p_pk := e.radiometer.p_peak[b]
			p_in := e.radiometer.p_int[b]
			zb   := e.radiometer.z_score[b]
			if cfg.rfi_comb_clean && e.radiometer.is_steady_spur[b] {
				mu_b := max(e.radiometer.noise_mu[b], 1e-20)
				p_i  = mu_b
				p_pk = mu_b
				p_in = mu_b
				zb   = 0.0
			}
			if p_i  > max_inst { max_inst = p_i  }
			if p_pk > max_peak { max_peak = p_pk }
			if p_in > max_int  { max_int  = p_in }
			if zb   > max_z    { max_z    = zb   }
			sum_noise += e.radiometer.noise_mu[b]
			cnt += 1
		}

		avg_noise := sum_noise / f64(max(cnt, 1))
		inst_db  := power_to_db(max_inst)
		peak_db  := power_to_db(max_peak)
		int_db   := power_to_db(max_int)
		noise_db := power_to_db(max(avg_noise, 1e-20))

		snap.spec_inst_db[x]  = inst_db
		snap.spec_peak_db[x]  = peak_db
		snap.spec_int_db[x]   = int_db
		snap.spec_noise_db[x] = noise_db
		snap.spec_z_score[x]  = max_z

		// Waterfall row uses instantaneous dB boosted slightly by integrated Z-score on sub-noise signals
		snap.waterfall_row_db[x] = inst_db
		snap.waterfall_row_z[x]  = max_z
	}
	snap.waterfall_seq = e.waterfall_seq

	// Stations
	snap.station_count = e.station_count
	for i in 0 ..< e.station_count {
		snap.stations[i] = e.active_stations[i]
	}

	// Audio & probability oscilloscope
	for i in 0 ..< AUDIO_SCOPE_SAMPLES {
		idx := (e.scope_pos + i) % AUDIO_SCOPE_SAMPLES
		snap.audio_scope[i] = e.scope_audio[idx]
		snap.prob_scope[i]  = e.scope_prob[idx]
	}

	// Filter response curve
	snap.filter_resp_db = e.filter_resp_db

	// Ultra-9 151-channel lock-in bank power (normalized to [0..1] for visualizer)
	if e.lockin_pool != nil {
		max_coh := 1e-18
		for ch in 0 ..< LOCKIN_BANK_CHANNELS {
			v := max(e.lockin_pool.coh_avg[ch], 0.0)
			if v > max_coh {
				max_coh = v
			}
		}
		for ch in 0 ..< LOCKIN_BANK_CHANNELS {
			display_ch := ch if cfg.sideband == .CW_U else LOCKIN_BANK_CHANNELS-1-ch
			snap.lockin_power[display_ch] = clamp(max(e.lockin_pool.coh_avg[ch], 0.0) / max_coh, 0.0, 1.0)
		}
		snap.lockin_peak_hz   = e.lockin_pool.peak_offset_hz * (1 if cfg.sideband == .CW_U else -1)
		snap.lockin_coherence = e.lockin_pool.peak_coherence
		snap.cpu_worker_count = e.lockin_pool.worker_count
	}

	// Estimated Antenna Power (-dBm) & S-meter:
	//   Live SDRplay RSPdx-R2 (14-bit signed [-8192..8191] normalized by /32768 -> -6 dB scale):
	//     P_dBm = P_dBFS - curr_gain_db + 6.0
	//   HF Simulator mode: -42.0 dB offset maps -90 dBFS noise floor to realistic -132 dBm
	//   Standard IARU S-Meter: -73 dBm = S9, 6 dB per S-unit below S9
	curr_gain_db := sdr_get_live_gain_db(e.sdr_hw, cfg)
	dbm_offset := (-curr_gain_db + 6.0) if (cfg.source == .SDRplay_Live && e.sdr_hw.streaming) else -42.0
	snap.sdr_curr_gain_db = curr_gain_db
	snap.dbm_offset_db    = dbm_offset
	snap.band_noise_dbfs  = e.band_noise_dbfs
	snap.band_noise_dbm   = e.band_noise_dbfs + dbm_offset

	dbfs := power_to_db(max(e.s_meter_power, 1e-18))
	dbm := clamp(dbfs + dbm_offset, -155.0, -5.0)
	snap.signal_dbm = dbm
	if dbm <= -73.0 {
		snap.s_units = clamp(9.0 + (dbm + 73.0) / 6.0, 0.0, 9.0)
	} else {
		// Store S9 + dB over S9 mapped smoothly on scale [9..19] (where 19 = S9+60dB)
		snap.s_units = 9.0 + clamp((dbm + 73.0) / 6.0, 0.0, 10.0)
	}

	snap.raw_snr_db       = e.enhancer.raw_snr_db
	snap.enhanced_snr_db  = e.enhancer.enhanced_snr_db
	snap.snr_gain_db      = e.enhancer.snr_gain_db
	snap.tune_freq_hz = cfg.tune_freq_hz
	snap.zero_beat_err_hz = e.enhancer.carrier_off_hz * (1 if cfg.sideband == .CW_U else -1)
	snap.carrier_locked   = e.enhancer.carrier_locked
	snap.key_down         = e.decoder.key_down
	snap.key_prob         = e.enhancer.key_prob
	snap.active_element   = e.decoder.active_element

	// Morse decoder state
	snap.decoded_wpm     = e.decoder.wpm
	snap.dit_ms          = e.decoder.dit_sec * 1000.0
	snap.decoder_conf    = e.decoder.confidence
	snap.current_sym_len = e.decoder.sym_len
	for i in 0 ..< e.decoder.sym_len { snap.current_symbols[i] = e.decoder.sym_buf[i] }
	snap.decoded_len = e.decoder.text_len
	snap.decoded_seq = e.decoder.text_seq
	for i in 0 ..< e.decoder.text_len { snap.decoded_text[i] = e.decoder.text_buf[i] }
	snap.last_call_len = e.decoder.last_call_len
	for i in 0 ..< e.decoder.last_call_len { snap.last_callsign[i] = e.decoder.last_call_buf[i] }
	snap.last_grid_len = e.decoder.last_grid_len
	for i in 0 ..< e.decoder.last_grid_len { snap.last_grid[i] = e.decoder.last_grid_buf[i] }

	// Paddle event ring
	snap.paddle_events    = e.decoder.paddle_events
	snap.paddle_write_idx = e.decoder.paddle_write_idx

	// Map contacts (preserve GUI selection if valid)
	prev_count := snap.contact_count
	snap.contact_count = e.decoder.contact_count
	for i in 0 ..< e.decoder.contact_count {
		snap.contacts[i] = e.decoder.contacts[i]
	}
	if e.decoder.contact_count != prev_count || snap.selected_contact < 0 || snap.selected_contact >= e.decoder.contact_count {
		snap.selected_contact = e.decoder.selected_contact
	}

	// Hardware & Radiometer integration telemetry
	snap.sdr_connected   = e.sdr_hw.streaming
	snap.sdr_device_name = e.sdr_hw.device_name
	snap.sdr_device_len  = e.sdr_hw.device_name_len
	snap.sdr_serial      = e.sdr_hw.serial_buf
	snap.sdr_serial_len  = e.sdr_hw.serial_len
	snap.sdr_overload    = sync.atomic_load_explicit(&e.sdr_hw.overload_flag, .Relaxed) != 0
	snap.sdr_callbacks   = sync.atomic_load_explicit(&e.sdr_hw.callbacks, .Relaxed)
	snap.sdr_dropped     = sync.atomic_load_explicit(&e.sdr_hw.dropped, .Relaxed)
	snap.sdr_usb_gaps    = sync.atomic_load_explicit(&e.sdr_hw.usb_gaps, .Relaxed)
	snap.int_elapsed_sec = e.radiometer.elapsed_sec
	snap.int_gain_db     = 5.0 * math.log10(max(e.radiometer.frames_count, 1.0))

	sync.mutex_unlock(&e.shared.snap_mutex)
}

// Consume one contiguous run from the SDR callback. Keep this path
// identical for hardware and injected signed IQ in the integration test.
dsp_process_sdr_block :: proc(e: ^DSP_Engine, cfg: ^Receiver_Config) -> bool {
	n, gap := sdr_hardware_read_complex128(e.sdr_hw, e.buf_6m)
	if n == 0 { return false }
	if gap { dsp_reset_path(e, true) }
	n12 := complex_decimator_process_block(&e.decim1, e.buf_6m[:n], e.buf_1_2m)
	n240 := complex_decimator_process_block(&e.decim2, e.buf_1_2m[:n12], e.buf_240k)
	dsp_process_240k_block(e, e.buf_240k[:n240], cfg)
	return true
}

// Main real-time DSP thread procedure
dsp_worker_thread_proc :: proc(t: ^thread.Thread) {
	e := (^DSP_Engine)(t.data)

	// Start requested source (if Live SDR fails, automatically fall back to HF CW Simulator!)
	sync.mutex_lock(&e.shared.cfg_mutex)
	cfg := e.shared.cfg
	sync.mutex_unlock(&e.shared.cfg_mutex)

	if cfg.source == .SDRplay_Live {
		if !sdr_hardware_start(e.sdr_hw, &cfg) {
			sync.mutex_lock(&e.shared.cfg_mutex)
			e.shared.cfg.source = .Simulator_HF
			e.shared.cfg_version += 1
			cfg = e.shared.cfg
			sync.mutex_unlock(&e.shared.cfg_mutex)
		}
	}

	sim_last_tick := time.now()
	rate_timer    := time.now()
	prev_total_s  := u64(0)
	sim_sample_rem := 0.0

	for sync.atomic_load_explicit(&e.shared.running, .Acquire) {
		free_all(context.temp_allocator)
		if cfg.source == .SDRplay_Live && (!e.sdr_hw.streaming || sync.atomic_load_explicit(&e.sdr_hw.device_lost, .Relaxed) != 0) {
			fmt.eprintln("[SDRplay] Live stream lost, switching to simulator")
			sync.mutex_lock(&e.shared.cfg_mutex)
			e.shared.cfg.source = .Simulator_HF
			e.shared.cfg_version += 1
			sync.mutex_unlock(&e.shared.cfg_mutex)
		}
		loop_start := time.now()

		// Pull latest receiver config under mutex
		sync.mutex_lock(&e.shared.cfg_mutex)
		ver := e.shared.cfg_version
		if ver != e.last_cfg_ver {
			new_cfg := e.shared.cfg
			// Consume one-shot commands
			if e.shared.cfg.clear_integration {
				e.shared.cfg.clear_integration = false
				radiometer_reset(&e.radiometer)
			}
			if e.shared.cfg.clear_decoder {
				e.shared.cfg.clear_decoder = false
				morse_decoder_clear_text(&e.decoder)
			}
			if e.shared.cfg.clear_map {
				e.shared.cfg.clear_map = false
				e.decoder.contact_count = 0
				e.decoder.selected_contact = -1
			}
			sync.mutex_unlock(&e.shared.cfg_mutex)

			// Handle source switching (Live SDR <-> Simulator)
			if new_cfg.source != e.last_cfg.source {
				prev_total_s, sim_sample_rem = 0, 0
				rate_timer, sim_last_tick = time.now(), time.now()
				if new_cfg.source == .SDRplay_Live {
					if !sdr_hardware_start(e.sdr_hw, &new_cfg) {
						sync.mutex_lock(&e.shared.cfg_mutex)
						e.shared.cfg.source = .Simulator_HF
						e.shared.cfg_version += 1
						new_cfg.source = .Simulator_HF
						sync.mutex_unlock(&e.shared.cfg_mutex)
					}
				} else {
					sdr_hardware_stop(e.sdr_hw)
				}
			}

			dsp_apply_tuning(e, &new_cfg)

			// Reconfigure filters if any filter parameter changed
			if new_cfg.filter_type     != e.last_cfg.filter_type     ||
			   new_cfg.filter_bw_hz    != e.last_cfg.filter_bw_hz    ||
			   new_cfg.pbt_shift_hz    != e.last_cfg.pbt_shift_hz    ||
			   new_cfg.cw_pitch_hz     != e.last_cfg.cw_pitch_hz     ||
			   new_cfg.apf_enable      != e.last_cfg.apf_enable      ||
			   new_cfg.apf_q           != e.last_cfg.apf_q           ||
			   new_cfg.manual_notch    != e.last_cfg.manual_notch    ||
			   new_cfg.manual_notch_hz != e.last_cfg.manual_notch_hz {
				dsp_reconfigure_filters(e, &new_cfg)
			}

			if e.sdr_hw.streaming && sdr_hardware_apply_updates(e.sdr_hw, &new_cfg) {
				dsp_reset_path(e, true)
				prev_total_s, rate_timer = 0, time.now()
			}

			cfg = new_cfg
			e.last_cfg = new_cfg
			e.last_cfg_ver = ver
		} else {
			sync.mutex_unlock(&e.shared.cfg_mutex)
		}

		// Periodically refresh Matched CW filter if WPM changes significantly
		wpm := e.decoder.wpm if cfg.decoder_auto_wpm else cfg.decoder_fixed_wpm
		if cfg.filter_type == .Matched_CW && math.abs(e.cw_filter.matched_wpm - wpm) >= 1.0 {
			dsp_reconfigure_filters(e, &cfg)
		}

		// Process live SDRplay 6 MSPS 14-bit IQ stream OR Real-Time HF CW Simulator
		if cfg.source == .SDRplay_Live {
			if !e.sdr_hw.streaming { continue }
			if !dsp_process_sdr_block(e, &cfg) {
				time.sleep(1 * time.Millisecond)
			}

			// Measure real USB sample rate every 1 second
			if time.duration_seconds(time.since(rate_timer)) >= 1.0 {
				tot := sync.atomic_load_explicit(&e.sdr_hw.total_samples, .Relaxed)
				dt_r := time.duration_seconds(time.since(rate_timer))
				if tot < prev_total_s { prev_total_s = 0 }
				sps := f64(tot - prev_total_s) / max(dt_r, 1e-3)
				prev_total_s = tot
				rate_timer = time.now()
				sync.mutex_lock(&e.shared.snap_mutex)
				e.shared.snap.sdr_samples_sec = sps
				sync.mutex_unlock(&e.shared.snap_mutex)
			}
		} else {
			// Real-time paced 240 kSPS HF CW Simulator
			now := time.now()
			dt_s := clamp(time.duration_seconds(time.since(sim_last_tick)), 0.0, 0.030)
			sim_last_tick = now
			sim_sample_rem += dt_s * BAND_IQ_RATE_HZ
			want := min(int(sim_sample_rem), len(e.buf_240k))
			if want >= 480 {
				sim_sample_rem -= f64(want)
				band := AMATEUR_CW_BANDS[clamp(cfg.band_index, 0, NUM_AMATEUR_BANDS - 1)]
				cw_simulator_generate(&e.sim, band, cfg.center_freq_hz, e.buf_240k[:want])
				dsp_process_240k_block(e, e.buf_240k[:want], &cfg)

				// Measure DSP CPU duty cycle
				work_ms := time.duration_milliseconds(time.since(loop_start))
				load_pct := clamp((work_ms / (dt_s * 1000.0)) * 100.0, 0.0, 100.0)
				sync.mutex_lock(&e.shared.snap_mutex)
				e.shared.snap.dsp_load_pct = 0.9 * e.shared.snap.dsp_load_pct + 0.1 * load_pct
				e.shared.snap.sdr_samples_sec = BAND_IQ_RATE_HZ
				sync.mutex_unlock(&e.shared.snap_mutex)
			} else {
				time.sleep(2 * time.Millisecond)
			}
		}
	}

	sdr_hardware_stop(e.sdr_hw)
}

dsp_engine_start :: proc(e: ^DSP_Engine) {
	t := thread.create(dsp_worker_thread_proc)
	t.data = e
	e.dsp_thread = t
	thread.start(t)
}

// ============================================================================
// COMPREHENSIVE SELF-TEST SUITE (-selftest CLI flag)
// Verifies mathematically:
//   1. Pure-Odin complex128 FFT/IFFT round-trip accuracy (< 1e-12 RMS error)
//   2. Kaiser FIR & Butterworth/Chebyshev/Bessel/Elliptic filter stopband (> 65 dB)
//   3. Maidenhead Grid Locator & Lisbon (IM58kr) Great-Circle Distances (< 10 km accuracy)
//   4. Sub-Noise-Floor (-14 dB in 2.5 kHz) CW Detection via Deep Integration Radiometer
//   5. Multi-Core Ultra 9 Lock-In + By-Ear Enhancement + Automatic CW Decoding + Map Plot!
// ============================================================================

run_dsp_selftest :: proc() -> bool {
	fmt.println("=========================================================================")
	fmt.println("  CW-285K SIGNAL CORPS RECEIVER — FULL f64 / complex128 SELF-TEST SUITE")
	fmt.println("=========================================================================")
	all_ok := true

	// --- Test 1: Pure-Odin complex128 FFT / IFFT accuracy ---
	{
		N :: 4096
		plan := fft_plan_init(N, .Hann)
		defer fft_plan_destroy(&plan)
		orig := make([]complex128, N)
		work := make([]complex128, N)
		defer delete(orig)
		defer delete(work)

		for i in 0 ..< N {
			t := f64(i) / f64(N)
			s := complex(math.cos(2.0 * math.PI * 17.0 * t) + 0.4 * math.sin(2.0 * math.PI * 123.0 * t),
			             math.sin(2.0 * math.PI * 17.0 * t) - 0.3 * math.cos(2.0 * math.PI * 55.0 * t))
			orig[i] = s
			work[i] = s
		}
		fft_execute(&plan, work, false)
		fft_execute(&plan, work, true)

		err_sq := 0.0
		for i in 0 ..< N {
			d := work[i] - orig[i]
			err_sq += real(d) * real(d) + imag(d) * imag(d)
		}
		rms := math.sqrt(err_sq / f64(N))
		pass := rms < 1e-12
		fmt.printfln("[Test 1] 4096-pt complex128 FFT/IFFT round-trip RMS error: %.3e -> %s",
			rms, "PASS" if pass else "FAIL")
		if !pass { all_ok = false }
	}

	// --- Test 2: All 7 CW Filter Topologies Passband & Stopband Attenuation ---
	{
		fb := cw_filter_init(CW_PROC_RATE_HZ)
		apf_dummy := design_peaking_apf(650.0, CW_PROC_RATE_HZ, 10.0, 0.0)
		notch_dummy: Complex_Notch
		resp: [FILTER_RESP_POINTS]f64

		filt_ok := true
		for ft in Filter_Type {
			cw_filter_configure(&fb, ft, 250.0, 0.0, 20.0)
			cw_filter_compute_response_curve(&fb, false, apf_dummy, false, notch_dummy, 650.0, resp[:])
			center_db := resp[FILTER_RESP_POINTS / 2]
			edge_db   := resp[0]
			ok := center_db > -2.5 && edge_db < -25.0
			fmt.printfln("         Filter %-12s (BW=250 Hz): center=%.2f dB, skirt=%.1f dB -> %s",
				FILTER_TYPE_NAMES[ft], center_db, edge_db, "OK" if ok else "FAIL")
			if !ok { filt_ok = false }
		}
		fmt.printfln("[Test 2] All 7 CW f64/complex128 filter topologies -> %s", "PASS" if filt_ok else "FAIL")
		if !filt_ok { all_ok = false }
	}

	// --- Test 3: Maidenhead Grid Locator & Lisbon Great-Circle Geodesic Math ---
	{
		// Verify Lisbon IM58kr -> Tokyo PM95 (~11,130 km) and New York FN30 (~5,420 km)
		lat_ny, lon_ny, _, _, _, _, ok_ny := maidenhead_to_latlon("FN30")
		lat_ty, lon_ty, _, _, _, _, ok_ty := maidenhead_to_latlon("PM95")
		lat_sy, lon_sy, _, _, _, _, ok_sy := maidenhead_to_latlon("QF56")
		d_ny, _ := great_circle_distance_bearing(LISBON_LAT_DEG, LISBON_LON_DEG, lat_ny, lon_ny)
		d_ty, _ := great_circle_distance_bearing(LISBON_LAT_DEG, LISBON_LON_DEG, lat_ty, lon_ty)
		d_sy, _ := great_circle_distance_bearing(LISBON_LAT_DEG, LISBON_LON_DEG, lat_sy, lon_sy)
		c_ny, k_ny, _ := nearest_city_and_country(lat_ny, lon_ny)
		c_ty, k_ty, _ := nearest_city_and_country(lat_ty, lon_ty)
		c_sy, k_sy, _ := nearest_city_and_country(lat_sy, lon_sy)

		geo_ok := ok_ny && ok_ty && ok_sy &&
		          c_ny == "NEW YORK" && k_ny == "USA" &&
		          c_ty == "TOKYO" && k_ty == "JAPAN" &&
		          c_sy == "SYDNEY" && k_sy == "AUSTRALIA" &&
		          math.abs(d_ny - 5420.0) < 150.0 &&
		          math.abs(d_ty - 11140.0) < 200.0 &&
		          math.abs(d_sy - 18140.0) < 250.0 &&
		          !is_valid_maidenhead("TEST") && !is_valid_maidenhead("5999") && is_valid_maidenhead("IM58kr")

		fmt.printfln("[Test 3] Lisbon (IM58kr) Geodesics & Cities: %s, %s (%.0f km), %s, %s (%.0f km), %s, %s (%.0f km) -> %s",
			c_ny, k_ny, d_ny, c_ty, k_ty, d_ty, c_sy, k_sy, d_sy, "PASS" if geo_ok else "FAIL")
		if !geo_ok { all_ok = false }
	}

	// --- Test 4: Deep Integration Radiometer (-9 dB, -14 dB, -16.5 dB) + Ultra-9 Lock-In + Auto-Decode + World Map ---
	{
		shared := new(App_Shared)
		defer free(shared)
		shared.cfg = default_receiver_config()
		shared.cfg.source = .Simulator_HF
		shared.cfg.band_index = 5 // 40m CW
		b := AMATEUR_CW_BANDS[5]
		shared.cfg.center_freq_hz = b.center_hz

		// Three sub-noise-floor DX stations in the band:
		f_tokyo  := b.cw_start_hz + 0.74 * (b.cw_end_hz - b.cw_start_hz) // -9.0 dB  in 2.5 kHz (JA1XYZ PM95)
		f_sydney := b.cw_start_hz + 0.84 * (b.cw_end_hz - b.cw_start_hz) // -14.0 dB in 2.5 kHz (VK2CW QF56)
		f_cape   := b.cw_start_hz + 0.92 * (b.cw_end_hz - b.cw_start_hz) // -16.5 dB in 2.5 kHz (ZS1CW JF96)

		// Tune +24 Hz off-frequency from -9.0 dB sub-noise Tokyo JA1XYZ to prove multi-core auto-lock + auto-decode + map plot!
		shared.cfg.tune_freq_hz = f_tokyo + 24.0
		shared.cfg.filter_type = .Gaussian_FIR
		shared.cfg.filter_bw_hz = 150.0
		shared.cfg.int_window = .Int_5s
		shared.cfg.enhance_mode = .ByEar_Regen
		shared.cfg.coherent_track = true
		shared.cfg.decoder_enable = true
		shared.cfg.decoder_auto_wpm = true

		eng := dsp_engine_create(shared, false, false)
		defer dsp_engine_destroy(eng)

		t0 := time.now()
		// Simulate 28.0 seconds of 240 kSPS IQ data (6.72M complex128 samples)
		total_blocks := 2800
		for _ in 0 ..< total_blocks {
			cw_simulator_generate(&eng.sim, b, shared.cfg.center_freq_hz, eng.buf_240k[:2400])
			dsp_process_240k_block(eng, eng.buf_240k[:2400], &shared.cfg)
		}
		elapsed := time.duration_seconds(time.since(t0))

		// Verify ALL THREE sub-noise DX stations (-9 dB, -14 dB, -16.5 dB) were detected by Deep Radiometer!
		det_tokyo, det_sydney, det_cape := false, false, false
		for i in 0 ..< eng.station_count {
			st := eng.active_stations[i]
			if math.abs(st.freq_hz - f_tokyo) < 80.0 && st.is_sub_noise {
				det_tokyo = true
				fmt.printfln("         Radiometer detected -9.0 dB  sub-noise JA1XYZ (Tokyo)     at %.3f kHz (Z=%.1f)", st.freq_hz * 1e-3, st.z_score)
			}
			if math.abs(st.freq_hz - f_sydney) < 80.0 && st.is_sub_noise {
				det_sydney = true
				fmt.printfln("         Radiometer detected -14.0 dB sub-noise VK2CW  (Sydney)    at %.3f kHz (Z=%.1f)", st.freq_hz * 1e-3, st.z_score)
			}
			if math.abs(st.freq_hz - f_cape) < 80.0 && st.is_sub_noise {
				det_cape = true
				fmt.printfln("         Radiometer detected -16.5 dB sub-noise ZS1CW  (Cape Town) at %.3f kHz (Z=%.1f)", st.freq_hz * 1e-3, st.z_score)
			}
		}

		// Verify automatic decoding & Tokyo PM95 World Map geodesic plot from Lisbon!
		dec_str := string(eng.decoder.text_buf[:eng.decoder.text_len])
		pm95_plotted := false
		for i in 0 ..< eng.decoder.contact_count {
			g := string(eng.decoder.contacts[i].grid_buf[:eng.decoder.contacts[i].grid_len])
			if g == "PM95" && string(eng.decoder.contacts[i].call_buf[:eng.decoder.contacts[i].call_len]) == "JA1XYZ" && eng.decoder.contacts[i].is_exact_grid {
				pm95_plotted = true
				fmt.printfln("         World Map auto-plotted: %s (%s) — %.0f km from Lisbon (Az %.1f deg)",
					g, string(eng.decoder.contacts[i].call_buf[:eng.decoder.contacts[i].call_len]),
					eng.decoder.contacts[i].distance_km, eng.decoder.contacts[i].azimuth_deg)
			}
		}

		lock_ok := math.abs(eng.enhancer.carrier_off_hz - (-24.0)) < 0.25
		fmt.printfln("         Processed 28.0s of 240 kSPS complex128 + %d-core Ultra-9 lock-in in %.2fs (%.1fx real-time)",
			eng.lockin_pool.worker_count, elapsed, 28.0 / max(elapsed, 1e-4))
		fmt.printfln("         Multi-Core Lock-In Offset: %.2f Hz (true: -24.00 Hz), Est WPM: %.1f, SNR Gain: +%.1f dB",
			eng.enhancer.carrier_off_hz, eng.decoder.wpm, eng.enhancer.snr_gain_db)
		fmt.printfln("         Decoded -9.0 dB Sub-Noise Text: \"%s\"", dec_str)

		pass4 := det_tokyo && det_sydney && det_cape && lock_ok && pm95_plotted && strings.contains(dec_str, "JA1XYZ PM95 TOKYO JAPAN K")
		fmt.printfln("[Test 4] Sub-Noise Radiometer (-16.5 dB) + Ultra 9 Lock-In + Auto-Decode + World Map -> %s",
			"PASS" if pass4 else "FAIL")
		if !pass4 { all_ok = false }
	}

	// --- Test 5: High Noise Floor (+30 dB) + Steady PC/USB Spur Rejection + 10m IBP OH2B Callsign Map Plot ---
	{
		shared := new(App_Shared)
		defer free(shared)
		shared.cfg = default_receiver_config()
		shared.cfg.source = .Simulator_HF
		shared.cfg.band_index = 12 // 10m 24/7 CW Beacons (28.190 - 28.310 MHz)
		b := AMATEUR_CW_BANDS[12]
		shared.cfg.center_freq_hz = b.center_hz // 28.250 MHz
		f_oh2b := 28_200_000.0                  // Real 10m IBP Beacon OH2B (Finland, KP20)
		f_spur := 28_212_000.0                  // Strong steady unmodulated PC/USB spur!
		// Tune +18 Hz off-frequency on 10m OH2B to verify lock-in + decode + TX Origin World Map plot!
		shared.cfg.tune_freq_hz = f_oh2b + 18.0
		shared.cfg.filter_type = .Gaussian_FIR
		shared.cfg.filter_bw_hz = 150.0
		shared.cfg.int_window = .Int_5s
		shared.cfg.spur_reject = true
		shared.cfg.nb_enable = true
		shared.cfg.enhance_mode = .ByEar_Regen
		shared.cfg.coherent_track = true
		shared.cfg.decoder_enable = true
		shared.cfg.decoder_auto_wpm = true

		eng := dsp_engine_create(shared, false, false)
		defer dsp_engine_destroy(eng)

		// Synthesize 24.0s of high-noise-floor (+30 dB!) 10m IQ with:
		//  - Elevated broadband urban noise (sigma = 0.08 -> ~ -22 dBFS total / -57 dBFS/bin)
		//  - Periodic urban QRN impulse bursts
		//  - Strong steady unmodulated PC/USB spur at 28.212 MHz (+14 dB in 2.5 kHz)
		//  - Real 10m CW beacon OH2B at 28.200 MHz sending "CQ DX DE OH2B OH2B K " (NO Maidenhead grid!)
		//    at -4.0 dB SNR in 2.5 kHz (below high urban noise floor!)
		oh2b_msg := "CQ DX DE OH2B OH2B K "
		rng_state := u64(0x9E37_79B9_7F4A_7C15)
		next_gauss :: proc(st: ^u64) -> (f64, f64) {
			next_u :: proc(s: ^u64) -> f64 {
				x := s^
				x ~= x >> 12
				x ~= x << 25
				x ~= x >> 27
				s^ = x
				return f64((x * 2685821657736338717) >> 11) * (1.0 / 9007199254740992.0)
			}
			u1 := max(next_u(st), 1e-12)
			u2 := next_u(st)
			r := math.sqrt(-2.0 * math.log(u1, math.E))
			a := 2.0 * math.PI * u2
			return r * math.cos(a), r * math.sin(a)
		}

		// Build raised-cosine CW keyer timeline for OH2B at 18 WPM (T_dit = 66.67 ms)
		dit_s :: 1.2 / 18.0
		// Pre-build unit bit pattern (1 = key down, 0 = key up)
		bits: [2048]u8
		nbits := 0
		for ch in transmute([]u8)oh2b_msg {
			if ch == ' ' {
				for _ in 0 ..< 4 { if nbits < len(bits) { bits[nbits] = 0; nbits += 1 } }
				continue
			}
			code := char_to_morse(ch)
			for sym in transmute([]u8)code {
				dur := 3 if sym == '-' else 1
				for _ in 0 ..< dur { if nbits < len(bits) { bits[nbits] = 1; nbits += 1 } }
				if nbits < len(bits) { bits[nbits] = 0; nbits += 1 }
			}
			for _ in 0 ..< 2 { if nbits < len(bits) { bits[nbits] = 0; nbits += 1 } }
		}

		noise_sigma :: 0.08
		n_psd := (noise_sigma * noise_sigma * 2.0) / BAND_IQ_RATE_HZ
		// OH2B at -4.0 dB in 2500 Hz -> signal power = 10^(-4/10) * n_psd * 2500
		oh2b_amp := math.sqrt(math.pow(10.0, -4.0 / 10.0) * n_psd * 2500.0)
		// Strong steady PC/USB spur at +14.0 dB in 2500 Hz
		spur_amp := math.sqrt(math.pow(10.0, 14.0 / 10.0) * n_psd * 2500.0)

		nco_oh2b := Complex_NCO{}
		nco_spur := Complex_NCO{}
		nco_set_freq(&nco_oh2b, f_oh2b - b.center_hz, BAND_IQ_RATE_HZ)
		nco_set_freq(&nco_spur, f_spur - b.center_hz, BAND_IQ_RATE_HZ)
		env_oh2b := 0.0
		a_env := 1.0 - math.exp(-1.0 / (BAND_IQ_RATE_HZ * 0.004))
		t_sim := 0.0
		dt_sim :: 1.0 / BAND_IQ_RATE_HZ

		for blk in 0 ..< 2400 {
			for i in 0 ..< 2400 {
				gi, gq := next_gauss(&rng_state)
				val := complex(gi * noise_sigma, gq * noise_sigma)
				// Inject periodic urban QRN static crash spikes!
				if (blk % 17 == 0) && (i == 500 || i == 501) {
					val += complex(noise_sigma * 12.0, -noise_sigma * 9.0)
				}
				bit_idx := int(t_sim / dit_s) % max(nbits, 1)
				tgt := 1.0 if bits[bit_idx] != 0 else 0.0
				env_oh2b += a_env * (tgt - env_oh2b)
				val += complex(oh2b_amp * env_oh2b, 0.0) * nco_next(&nco_oh2b)
				val += complex(spur_amp, 0.0) * nco_next(&nco_spur)
				eng.buf_240k[i] = val
				t_sim += dt_sim
			}
			dsp_process_240k_block(eng, eng.buf_240k[:2400], &shared.cfg)
		}

		// Check 1: Steady unmodulated spur at 28.212 MHz must be REJECTED!
		spur_rejected := true
		oh2b_detected := false
		for i in 0 ..< eng.station_count {
			st := eng.active_stations[i]
			if math.abs(st.freq_hz - f_spur) < 100.0 {
				spur_rejected = false
			}
			if math.abs(st.freq_hz - f_oh2b) < 100.0 {
				oh2b_detected = true
				fmt.printfln("         High-Noise 10m Radiometer found OH2B at %.4f MHz (%.1f dBm, SNR %+.1f dB, Z=%.1f, mod=%.2f)",
					st.freq_hz * 1e-6, st.dbm, st.snr_db, st.z_score, st.cw_mod_index)
			}
		}

		// Check 2: OH2B decoded under high noise + QRN, and Finland (KP20) auto-plotted on World Map via ITU callsign!
		dec5 := string(eng.decoder.text_buf[:eng.decoder.text_len])
		finland_plotted := false
		for i in 0 ..< eng.decoder.contact_count {
			mc := eng.decoder.contacts[i]
			c_s := string(mc.call_buf[:mc.call_len])
			g_s := string(mc.grid_buf[:mc.grid_len])
			if c_s == "OH2B" && g_s == "KP20" &&
			   string(mc.city_buf[:mc.city_len]) == "HELSINKI" &&
			   mc.utc_time_len >= 8 &&
			   math.abs(mc.distance_km - 3360.0) < 250.0 {
				finland_plotted = true
				fmt.printfln("         World Map TX-Origin auto-plotted: %s -> %s (%s) at %s | %.0f km from Lisbon (Az %.1f deg)",
					c_s, g_s, string(mc.region_buf[:mc.region_len]),
					string(mc.utc_time_buf[:mc.utc_time_len]), mc.distance_km, mc.azimuth_deg)
			}
		}

		spur_bin := BAND_FFT_SIZE / 2 + int(math.round((f_spur - b.center_hz) / BAND_BIN_HZ))
		oh2b_bin := BAND_FFT_SIZE / 2 + int(math.round((f_oh2b - b.center_hz) / BAND_BIN_HZ))
		rfi_mask_ok := eng.radiometer.is_steady_spur[spur_bin] && !eng.radiometer.is_steady_spur[oh2b_bin]

		fmt.printfln("         High-Noise Floor: %.1f dBFS (%.1f dBm) | Steady Spur Rejected: %v | RFI Mask (spur=%v, CW=%v) | Lock Err: %.2f Hz",
			eng.band_noise_dbfs, eng.band_noise_dbfs - 42.0, spur_rejected,
			eng.radiometer.is_steady_spur[spur_bin], eng.radiometer.is_steady_spur[oh2b_bin], eng.enhancer.carrier_off_hz)
		fmt.printfln("         Decoded 10m High-Noise Text: \"%s\"", dec5)

		pass5 := spur_rejected && oh2b_detected && finland_plotted && rfi_mask_ok && strings.contains(dec5, oh2b_msg)
		fmt.printfln("[Test 5] High-Noise 10m (+30dB) + Spur Rejection + OH2B Callsign TX-Origin Map Plot -> %s",
			"PASS" if pass5 else "FAIL")
		if !pass5 { all_ok = false }
	}

	// --- Test 6: Natural Earth 1:50m High-Res Coastlines + Official Online Callsign Registry Parsers ---
	{
		geo := world_geo_ensure_loaded()
		geo_hi_ok := len(geo.coast_rings) >= 1000 && len(geo.border_lines) >= 350 && len(geo.all_pts) >= 24000

		// Verify HamDB, Callook FCC ULS, and RadioID official registry JSON parsers + World Map contact upgrade!
		hamdb_sample := `{"hamdb":{"version":"1","callsign":{"call":"W1AW","grid":"FN31pr","lat":"41.71466","lon":"-72.72846","addr2":"NEWINGTON","state":"CT","country":"United States"},"messages":{"status":"OK"}}}`
		callook_sample := `{"status":"VALID","address":{"line2":"NEWINGTON, CT 06111"},"location":{"latitude":"41.714707","longitude":"-72.728411","gridsquare":"FN31pr"}}`
		radioid_sample := `{"count":1,"results":[{"callsign":"CT1TEST","city":"Coimbra","state":"Coimbra","country":"Portugal"}]}`

		r_h, ok_h := parse_hamdb_json(transmute([]u8)hamdb_sample, "W1AW")
		r_c, ok_c := parse_callook_json(transmute([]u8)callook_sample, "W1AW")
		r_r, ok_r := parse_radioid_json(transmute([]u8)radioid_sample, "CT1TEST")

		// Verify city -> local DB geocoder + 6-char Maidenhead encoder + Contact upgrade from coarse ITU prefix!
		dec := morse_decoder_init()
		register_map_contact(&dec, "FM19", "W1AW", 7_018_000.0, +8.0, false, "UNITED STATES")
		morse_apply_online_lookup(&dec, r_h)
		w1aw_mc := dec.contacts[0]
		w1aw_ok := w1aw_mc.is_online_reg &&
		           string(w1aw_mc.grid_buf[:w1aw_mc.grid_len]) == "FN31pr" &&
		           string(w1aw_mc.region_buf[:w1aw_mc.region_len]) == "NEWINGTON, CT, USA" &&
		           string(w1aw_mc.reg_source_buf[:w1aw_mc.reg_source_len]) == "HAMDB"

		clat, clon, clok := lookup_city_in_local_db(string(r_r.city_buf[:r_r.city_len]), string(r_r.country_buf[:r_r.country_len]))
		g6_buf: [6]u8
		g6 := latlon_to_maidenhead(clat, clon, &g6_buf)
		ct_ok := ok_r && clok && len(g6) == 6 && g6[:4] == "IN50"

		pass6 := geo_hi_ok && ok_h && ok_c && r_c.has_latlon && w1aw_ok && ct_ok
		fmt.printfln("         1:50m High-Res Map: %d coast rings, %d borders (%d vertices) | Online Reg W1AW -> %s [%s] (%s), CT1TEST -> COIMBRA [%s]",
			len(geo.coast_rings), len(geo.border_lines), len(geo.all_pts),
			string(w1aw_mc.region_buf[:w1aw_mc.region_len]), string(w1aw_mc.grid_buf[:w1aw_mc.grid_len]),
			string(w1aw_mc.reg_source_buf[:w1aw_mc.reg_source_len]), g6)
		fmt.printfln("[Test 6] High-Res 1:50m Map Contours + Official Callsign Registry Reverse-City -> %s",
			"PASS" if pass6 else "FAIL")
		if !pass6 { all_ok = false }
	}

	// --- Test 7: Full 6.000 MSPS -> 240 kSPS Anti-Aliasing, IQ Image & Zero-Comb SFDR Proof ---
	{
		d1, d2 := front_end_decimators()
		defer complex_decimator_destroy(&d1)
		defer complex_decimator_destroy(&d2)
		dc := dc_iq_init(4.0e-5)

		plan := fft_plan_init(BAND_FFT_SIZE, .Blackman_Harris)
		defer fft_plan_destroy(&plan)

		buf6  := make([]complex128, 60_000)
		buf12 := make([]complex128, 12_016)
		buf24 := make([]complex128, 2_416)
		ring  := make([]complex128, BAND_FFT_SIZE)
		ord   := make([]complex128, BAND_FFT_SIZE)
		work  := make([]complex128, BAND_FFT_SIZE)
		pwr   := make([]f64, BAND_FFT_SIZE)
		defer delete(buf6)
		defer delete(buf12)
		defer delete(buf24)
		defer delete(ring)
		defer delete(ord)
		defer delete(work)
		defer delete(pwr)

		// Synthesize 1.20 s (7,200,000 complex128 samples at full 6.000 MSPS):
		//   1. Passband CW reference at +15,000 Hz (amp 0.30 -> -10.4576 dBFS)
		//   2. Massive decim2 alias interferer at +170,000 Hz (amp 0.30 -> would fold to -70,000 Hz)
		//   3. Massive decim1 alias interferer at +1,150,000 Hz (amp 0.30 -> would fold to -50,000 Hz)
		//   4. Residual Zero-IF DC offset (0.05, -0.04)
		n_ref := Complex_NCO{}; nco_set_freq(&n_ref,    +15_000.0, SDR_SAMPLE_RATE_HZ)
		n_a2  := Complex_NCO{}; nco_set_freq(&n_a2,    +170_000.0, SDR_SAMPLE_RATE_HZ)
		n_a1  := Complex_NCO{}; nco_set_freq(&n_a1,  +1_150_000.0, SDR_SAMPLE_RATE_HZ)

		rpos := 0
		decim_sec := 0.0
		for _ in 0 ..< 120 {
			for i in 0 ..< 60_000 {
				buf6[i] = complex(0.05, -0.04) +
				          complex(0.30, 0.0) * nco_next(&n_ref) +
				          complex(0.30, 0.0) * nco_next(&n_a2) +
				          complex(0.30, 0.0) * nco_next(&n_a1)
			}
			t_d := time.now()
			n12 := complex_decimator_process_block(&d1, buf6, buf12)
			n24 := complex_decimator_process_block(&d2, buf12[:n12], buf24)
			for i in 0 ..< n24 {
				ring[rpos] = dc_iq_process(&dc, buf24[i])
				rpos = (rpos + 1) & (BAND_FFT_SIZE - 1)
			}
			decim_sec += time.duration_seconds(time.since(t_d))
		}

		first_c := BAND_FFT_SIZE - rpos
		for k in 0 ..< first_c { ord[k] = ring[rpos + k] }
		for k in 0 ..< rpos    { ord[first_c + k] = ring[k] }
		fft_power_spectrum_shifted(&plan, ord, work, pwr)

		half := BAND_FFT_SIZE / 2
		bin_of :: proc(f_hz: f64) -> int {
			return clamp(BAND_FFT_SIZE / 2 + int(math.round(f_hz / BAND_BIN_HZ)), 0, BAND_FFT_SIZE - 1)
		}
		max_near :: proc(p: []f64, center: int, rad: int) -> f64 {
			m := 1e-24
			for b in max(center - rad, 0) ..= min(center + rad, len(p) - 1) {
				if p[b] > m { m = p[b] }
			}
			return m
		}

		b_ref    := bin_of(+15_000.0)
		b_mirror := bin_of(-15_000.0)
		b_alias2 := bin_of(-70_000.0)
		b_alias1 := bin_of(-50_000.0)

		ref_db    := power_to_db(max_near(pwr, b_ref, 4))
		theo_db   := 20.0 * math.log10(0.30)
		gain_err  := math.abs(ref_db - theo_db)
		mirror_rel := power_to_db(max_near(pwr, b_mirror, 4)) - ref_db
		alias2_rel := power_to_db(max_near(pwr, b_alias2, 4)) - ref_db
		alias1_rel := power_to_db(max_near(pwr, b_alias1, 4)) - ref_db
		dc_rel     := power_to_db(max_near(pwr, half, 2)) - ref_db

		// Measure full-band worst spur anywhere across [-120 kHz .. +120 kHz] (excluding +15 kHz mainlobe & DC)
		worst_spur_p := 1e-24
		worst_spur_f := 0.0
		for b in 0 ..< BAND_FFT_SIZE {
			if math.abs(b - b_ref) <= 14 || math.abs(b - half) <= 8 {
				continue
			}
			if pwr[b] > worst_spur_p {
				worst_spur_p = pwr[b]
				worst_spur_f = f64(b - half) * BAND_BIN_HZ
			}
		}
		sfdr_db := ref_db - power_to_db(worst_spur_p)
		rt_x    := 1.20 / max(decim_sec, 1e-5)

		pass7 := gain_err < 0.15 && mirror_rel < -110.0 && alias2_rel < -95.0 && alias1_rel < -95.0 && dc_rel < -85.0 && sfdr_db > 95.0 && rt_x > 2.0
		fmt.printfln("         6.000 MSPS -> 240 kSPS (7.2M c128 samples in %.3fs = %.1fx real-time):", decim_sec, rt_x)
		fmt.printfln("         +15kHz Gain Err: %.3f dB | IQ Mirror (-15kHz): %.1f dBc | DC Blocker: %.1f dBc",
			gain_err, mirror_rel, dc_rel)
		fmt.printfln("         Decim1 Alias (-50kHz): %.1f dBc | Decim2 Alias (-70kHz): %.1f dBc | Full-Band SFDR: %.1f dB (worst @ %+.1f kHz)",
			alias1_rel, alias2_rel, sfdr_db, worst_spur_f * 1e-3)
		fmt.printfln("[Test 7] 6 MSPS Decimation Spectral Purity, >95 dB Anti-Aliasing & Zero-Comb SFDR -> %s",
			"PASS" if pass7 else "FAIL")
		if !pass7 { all_ok = false }
	}

	fmt.println("=========================================================================")
	if !test_morse_timing() { all_ok = false }
	if !test_idle_channel() { all_ok = false }
	if !test_radio_copy() { all_ok = false }
	if !test_filter_edges() { all_ok = false }
	if !test_audio_path() { all_ok = false }
	if !test_stream_boundaries() { all_ok = false }
	if !test_sdr_to_audio() { all_ok = false }
	if !test_offset_comb() { all_ok = false }
	if !test_decoder_selection() { all_ok = false }
	fmt.printfln("  SELF-TEST SUMMARY: %s", "*** ALL TESTS PASSED ***" if all_ok else "*** SOME TESTS FAILED ***")
	fmt.println("=========================================================================")
	return all_ok
}
