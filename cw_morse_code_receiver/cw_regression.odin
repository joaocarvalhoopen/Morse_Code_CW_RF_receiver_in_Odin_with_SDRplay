package main

import "core:fmt"
import "core:math"
import "core:strings"
import "vendor:sdl3"
import sdr "../SDRplay_API_Odin_bindings/sdrplay_api_bindings"

// Deterministic fixtures. Test the timing engine without the RF detector first,
// then exercise real 240 kHz blocks through the complete receiver.
test_key_run :: proc(d: ^Morse_Decoder, down: bool, seconds: f64, auto: bool = true, wpm: f64 = 20) {
	for _ in 0 ..< int(math.round(seconds*d.fs)) {
		morse_decoder_step(d, 1 if down else 0, true, auto, wpm, 7_018_000, 10)
	}
}

test_key_message :: proc(d: ^Morse_Decoder, msg: string, wpm, spacing: f64, auto: bool = true, word_units := 7.0) {
	unit := 1.2 / wpm
	for ch, i in transmute([]u8)msg {
		if ch == ' ' { continue }
		code := char_to_morse(ch)
		for s, j in transmute([]u8)code {
			// A little hand-key jitter and a short dropout within long marks.
			dur := unit * (1.0 + 0.06 * math.sin(f64(3*i+j)))
			if s == '-' {
				test_key_run(d, true, dur, auto, wpm)
				test_key_run(d, false, 0.06*unit, auto, wpm)
				test_key_run(d, true, 1.94*dur, auto, wpm)
			} else {
				test_key_run(d, true, dur, auto, wpm)
			}
			gap := 1.0
			if j == len(code)-1 {
				gap = spacing * (word_units if i+1 == len(msg) || msg[i+1] == ' ' else 3.0)
			}
			test_key_run(d, false, unit*gap, auto, wpm)
		}
	}
}

test_morse_timing :: proc() -> bool {
	ok := true
	speeds := [7]f64{5, 10, 15, 20, 32, 45, 60}
	for wpm in speeds {
		d := morse_decoder_init()
		msg := "CQ DE CT1ABC/P IM58KR 599 73?"
		test_key_message(&d, msg, wpm, 1)
		text := strings.trim_space(string(d.text_buf[:d.text_len]))
		pass := text == msg && math.abs(d.wpm/wpm-1) < 0.10
		fmt.printfln("         Auto %2.0f WPM, estimated %4.1f | %s | %v", wpm, d.wpm, text, pass)
		ok = ok && pass
	}
	d := morse_decoder_init()
	test_key_message(&d, "CQ CQ DE W1AW", 30, 1.8)
	text := strings.trim_space(string(d.text_buf[:d.text_len]))
	ok = ok && text == "CQ CQ DE W1AW"
	fmt.printfln("         Farnsworth 30 WPM | %s", text)
	compact := morse_decoder_init()
	test_key_message(&compact, "CQ W1AW TEST W1AW W1AW", 24, 1, true, 4.7)
	text = strings.trim_space(string(compact.text_buf[:compact.text_len]))
	ok = ok && text == "CQ W1AW TEST W1AW W1AW"
	fmt.printfln("         Compact word gaps at 24 WPM | %s", text)
	f := morse_decoder_init()
	test_key_message(&f, "VVV 12345", 60, 1, false)
	ok = ok && strings.trim_space(string(f.text_buf[:f.text_len])) == "VVV 12345"
	fmt.printfln("[Test 8] Timing, jitter, fades, extended spacing and fixed speed -> %v", ok)
	return ok
}

test_idle_channel :: proc() -> bool {
	shared := new(App_Shared)
	defer free(shared)
	shared.cfg = default_receiver_config()
	shared.cfg.source = .Simulator_HF
	shared.cfg.int_window = .Int_60s
	eng := dsp_engine_create(shared, false, false)
	defer dsp_engine_destroy(eng)
	worst := 0
	for blk in 0 ..< 1000 {
		for &x in eng.buf_240k[:2400] {
			i, q := sim_gaussian_pair(&eng.sim)
			x = complex(i, q)*0.008
		}
		dsp_process_240k_block(eng, eng.buf_240k[:2400], &shared.cfg)
		if blk > 100 { worst = max(worst, eng.station_count) }
	}
	fmt.printfln("[Test 9] 10 s noise, long integration | max stations %d, text \"%s\"", worst, string(eng.decoder.text_buf[:eng.decoder.text_len]))
	ok := worst == 0 && eng.decoder.text_len == 0 && eng.decoder.contact_count == 0 && !eng.enhancer.carrier_locked
	// A fine adjustment should preserve timing and correct the offset.
	// A station change should keep the log and discard pending elements.
	t := &eng.enhancer.tracker
	t.locked, t.hz = true, 6
	eng.decoder.key_down = true
	eng.decoder.contact_count = 1
	morse_append_text(&eng.decoder, "CQ")
	cfg := eng.last_cfg
	cfg.tune_freq_hz += 1
	dsp_apply_tuning(eng, &cfg)
	ok = ok && t.locked && t.hz == 5 && eng.decoder.key_down
	cfg.tune_freq_hz += 200
	dsp_apply_tuning(eng, &cfg)
	ok = ok && !t.locked && t.filled == 0 && !eng.decoder.key_down && eng.decoder.contact_count == 1 &&
	     string(eng.decoder.text_buf[:eng.decoder.text_len]) == "CQ " && eng.fft_filled == BAND_FFT_SIZE
	dsp_reset_path(eng, true)
	ok = ok && eng.fft_filled == 0 && eng.radiometer.weight_sum == 0
	fmt.printfln("         Noise rejection, fine tuning, station change and stream reset -> %v", ok)
	return ok
}

test_radio_message :: proc(wpm, snr, offset, drift, bw: f64, side: CW_Sideband, msg: string, blocker_hz: f64 = 250, lead: f64 = 0, dial_hz: f64 = 0) -> bool {
	shared := new(App_Shared)
	defer free(shared)
	shared.cfg = default_receiver_config()
	cfg := &shared.cfg
	cfg.source = .Simulator_HF
	if dial_hz != 0 {
		tune_to_station(cfg, dial_hz)
		cfg.cw_survey = true
	}
	cfg.filter_bw_hz = bw
	cfg.sideband = side
	eng := dsp_engine_create(shared, false, false)
	defer dsp_engine_destroy(eng)
	st := Sim_CW_Station{message = msg}
	sim_compile_message_bits(&st)
	dot := 1.2/wpm
	duration := f64(st.bit_len-10)*dot
	target, blocker := Complex_NCO{}, Complex_NCO{}
	dial := cfg.tune_freq_hz-cfg.center_freq_hz
	nco_set_freq(&blocker, dial+blocker_hz, BAND_IQ_RATE_HZ)
	sigma :: 0.008
	ref := sigma*math.sqrt(2*2500/BAND_IQ_RATE_HZ)
	amp := ref*math.pow(10, snr/20)
	env := 0.0
	smooth := 1-math.exp(-1/(0.003*BAND_IQ_RATE_HZ))
	lock_error := 1.0e6
	for blk in 0 ..< int((lead+duration+1.6)*100) {
		t := f64(blk)*0.01-lead
		f := offset + drift*t
		nco_set_freq(&target, dial+f, BAND_IQ_RATE_HZ)
		fade := 0.8+0.2*math.cos(2*math.PI*0.26*t)
		for &x, i in eng.buf_240k[:2400] {
			idx := int((t+f64(i)/BAND_IQ_RATE_HZ)/dot)
			key := t >= 0 && idx >= 0 && idx < st.bit_len && st.bit_stream[idx] == 1
			env += smooth*((1.0 if key else 0.0)-env)
			gi, gq := sim_gaussian_pair(&eng.sim)
			x = complex(gi, gq)*sigma + nco_next(&target)*complex(amp*fade*env, 0)
			x += nco_next(&blocker)*complex(ref*6, 0)
			if blk%19 == 0 && i < 3 { x += complex(0.35, -0.5) }
		}
		dsp_process_240k_block(eng, eng.buf_240k[:2400], cfg)
		if t >= 0 && t < duration && shared.snap.carrier_locked {
			lock_error = shared.snap.zero_beat_err_hz - (f-0.5*drift)
		}
	}
	d := &eng.decoder
	text := strings.trim_space(string(d.text_buf[:d.text_len]))
	ok := text == msg && math.abs(lock_error) < 1.0
	if dial_hz != 0 {
		fmt.printf("   %.6f MHz | ", cfg.tune_freq_hz/1e6)
	}
	fmt.printfln("         %2.0f WPM, %+.1f dB, %3.0f Hz BW, %v, error %+.2f Hz | %s | %v", wpm, snr, bw, side, lock_error, text, ok)
	return ok
}

test_radio_copy :: proc() -> bool {
	ok := test_radio_message(5, 6, 4, 0.10, 25, .CW_U, "CQ")
	if !test_radio_message(20, -3, 20, 0.65, 150, .CW_L, "CQ DE CT1ABC 73") { ok = false }
	if !test_radio_message(35, 2, -13, -0.40, 100, .CW_U, "CQ CQ DE G3ABC K") { ok = false }
	if !test_radio_message(60, 10, 8, 0.50, 250, .CW_L, "CQ DE W1AW 599") { ok = false }
	if !test_radio_message(20, 1, -8, 0, 250, .CW_U, "CQ DE CS3B K", 84, 2.5) { ok = false }
	fmt.printfln("[Test 10] IQ to text with drift, fading, impulse noise and a nearby blocker -> %v", ok)
	return ok
}

// Exercise the actual streaming filters at their labelled edges, including
// the signed PBT shift. Response plot clipping must not affect these tests.
test_filter_edges :: proc() -> bool {
	fb := cw_filter_init()
	max_error := 0.0
	for kind in Filter_Type {
		if kind != .Kaiser_FIR && kind != .Gaussian_FIR { continue }
		for bw in BANDWIDTH_PRESETS {
			cw_filter_configure(&fb, kind, bw, -75, 20)
			for side in -1 ..= 1 {
				h: complex128
				f := -75 + f64(side)*0.5*bw
				for tap, i in fb.fir_taps[:fb.fir_len] {
					w := -2*math.PI*f*f64(i)/CW_PROC_RATE_HZ
					h += tap*complex(math.cos(w), math.sin(w))
				}
				want := 0.0 if side == 0 else -3.0103
				max_error = max(max_error, math.abs(power_to_db(power_of(h))-want))
			}
		}
	}
	d1, d2 := front_end_decimators()
	defer complex_decimator_destroy(&d1)
	defer complex_decimator_destroy(&d2)
	edge, alias := 0.0, -200.0
	for k in 0 ..= 250 {
		freq := 110_000.0 - 20*f64(k)
		for j in 0 ..= 1 {
			f := freq if j == 0 else BAND_IQ_RATE_HZ-freq
			sum: complex128
			for c, i in d2.taps {
				w := 2*math.PI*f*f64(i)/STAGE1_RATE_HZ
				sum += complex(c*math.cos(w), c*math.sin(w))
			}
			db := power_to_db(power_of(sum))
			if j == 0 { edge = max(edge, math.abs(db)) } else { alias = max(alias, db) }
		}
	}
	fmt.printfln("[Test 11] FIR max edge error %.3f dB | 4 m edge ripple %.5f dB, worst alias %.1f dB", max_error, edge, alias)
	return max_error < 0.10 && edge < 0.01 && alias < -95
}

test_audio_path :: proc() -> bool {
	nr := spectral_nr_init()
	defer spectral_nr_destroy(&nr)
	sim := cw_simulator_init()
	past: [STFT_N]complex128
	err, p_in, p_out := 0.0, 0.0, 0.0
	for i in 0 ..< 24000 {
		a, b := sim_gaussian_pair(&sim)
		x := complex(a, b)
		y := spectral_nr_process(&nr, x, i >= 12000, 0.9, 2/CW_PROC_RATE_HZ)
		slot := i%STFT_N
		if i < 12000 { err = max(err, power_of(y-past[slot])) }
		if i > 14000 {
			p_in += power_of(past[slot])
			p_out += power_of(y)
		}
		past[slot] = x
	}
	nr_db := power_to_db(p_out/p_in)
	fmt.printfln("[Test 12] STFT bypass max error %.2e, noise-only gain %.1f dB", math.sqrt(err), nr_db)
	return err < 1e-24 && nr_db < -4
}

test_stream_boundaries :: proc() -> bool {
	hw := sdr_hardware_create()
	defer sdr_hardware_destroy(hw)
	i := [2]i16{8192, 4096}
	q := [2]i16{-8192, -4096}
	metadata := sdr.StreamCbParamsT{firstSampleNum = 100}
	sdr_stream_cb(&i[0], &q[0], &metadata, 2, 0, hw)
	metadata.firstSampleNum = 110
	sdr_stream_cb(&i[0], &q[0], &metadata, 2, 0, hw)
	out: [8]complex128
	n, gap := sdr_hardware_read_complex128(hw, out[:])
	ok := n == 2 && !gap && out[0] == complex(0.25, -0.25)
	n, gap = sdr_hardware_read_complex128(hw, out[:])
	ok = ok && n == 2 && gap && hw.usb_gaps == 1

	cfg := default_receiver_config()
	for band, j in AMATEUR_CW_BANDS {
		select_amateur_band(&cfg, j)
		freqs := [3]f64{band.cw_start_hz, band.center_hz, band.cw_end_hz}
		for f in freqs {
			set_tune_freq(&cfg, f)
			lo, hi := get_band_view_range(&cfg)
			ok = ok && f >= lo && f <= hi && math.abs(cfg.center_freq_hz-f) >= 100 &&
			     math.abs(lo-cfg.center_freq_hz) < 120_000 && math.abs(hi-cfg.center_freq_hz) < 120_000
		}
	}
	tune_to_station(&cfg, 28_200_000)
	ok = ok && cfg.band_index == 12 && cfg.tune_freq_hz == 28_200_000
	fmt.printfln("[Test 13] SDR callback gap, signed IQ, band edges, direct frequency and DC avoidance -> %v", ok)
	return ok
}

// Exercise both C callbacks with an in-memory device. A keyed signal
// 30 Hz above the dial should reach the speaker at the AFC-corrected BFO.
test_sdr_to_audio :: proc(band_idx := -1, gfx: ^Gfx_Ctx = nil) -> bool {
	shared := new(App_Shared)
	defer free(shared)
	shared.cfg = default_receiver_config()
	cfg := &shared.cfg
	cfg.online_callsign_lookup = false
	ui: UI_State
	if band_idx >= 0 {
		// Select via the same two rows of band buttons as a mouse click.
		cfg.source = .Simulator_HF
		cfg.cw_survey = true
		ui.clicked = true
		ui.click_x = 999 + 165*f32(band_idx%9)
		ui.click_y = 37 + 44*f32(band_idx/9)
		if !ui_render_frame(gfx, &ui, shared, cfg, &shared.snap, 0.016, 0) ||
		   cfg.band_index != band_idx || cfg.tune_freq_hz != AMATEUR_CW_BANDS[band_idx].default_tune_hz {
			fmt.println("Band button did not select the expected dial")
			return false
		}
		ui.clicked = false
	}
	e := dsp_engine_create(shared, false, false)
	defer dsp_engine_destroy(e)
	e.audio = new(Audio_Engine)
	e.audio.device.pUserData = e.audio
	e.audio.active = true
	defer e.audio.active = false

	msg := "CQ 73" if band_idx < 0 else "CQ DE CT1ABC IM58 73"
	st := Sim_CW_Station{message = msg}
	sim_compile_message_bits(&st)
	carrier, bfo, uncorrected := Complex_NCO{}, Complex_NCO{}, Complex_NCO{}
	nco_set_freq(&carrier, cfg.tune_freq_hz-cfg.center_freq_hz+30, SDR_SAMPLE_RATE_HZ)
	nco_set_freq(&bfo, cfg.cw_pitch_hz, AUDIO_RATE_HZ)
	nco_set_freq(&uncorrected, cfg.cw_pitch_hz+30, AUDIO_RATE_HZ)
	metadata := sdr.StreamCbParamsT{}
	const_frames :: 480
	sound: [2*const_frames]f32
	iq_i, iq_q: [60_000]i16
	ref, off: complex128
	env, peak := 0.0, 0.0
	pass := true
	// Six 10 ms blocks per dot at 20 WPM.
	for blk in 0 ..< st.bit_len*6+90 {
		key := blk/6 < st.bit_len && st.bit_stream[blk/6] != 0
		for j in 0 ..< len(iq_i) {
			env += ((300.0 if key else 0.0)-env) / 18_000
			z := complex(env, 0)*nco_next(&carrier)
			bits := sim_next_u64(&e.sim)
			iq_i[j] = i16(real(z)) + i16(bits&255)-128
			iq_q[j] = i16(imag(z)) + i16((bits>>8)&255)-128
		}
		sdr_stream_cb(&iq_i[0], &iq_q[0], &metadata, len(iq_i), 0, e.sdr_hw)
		metadata.firstSampleNum += len(iq_i)
		if !dsp_process_sdr_block(e, cfg) { return false }
		if e.audio.write_idx-e.audio.read_idx != const_frames { return false }
		audio_data_callback(&e.audio.device, &sound[0], nil, const_frames)
		for j in 0 ..< const_frames {
			x := f64(sound[2*j])
			if x != f64(sound[2*j+1]) { pass = false }
			peak = max(peak, math.abs(x))
			if blk < 50 { continue }
			ref += complex(x, 0)*nco_next(&bfo)
			off += complex(x, 0)*nco_next(&uncorrected)
		}
	}
	text := strings.trim_space(string(e.decoder.text_buf[:e.decoder.text_len]))
	ratio := power_to_db(power_of(ref)/max(power_of(off), 1e-20))
	pass = pass && peak > 0.05 && peak <= 0.98 && ratio > 10 && text == msg
	if band_idx >= 0 {
		snap := &shared.snap
		lo, hi := station_search_range(cfg)
		err := 1.0e9
		for st in snap.stations[:snap.station_count] {
			err = min(err, math.abs(st.freq_hz-(cfg.tune_freq_hz+30)))
			if st.freq_hz < lo || st.freq_hz >= hi { pass = false }
		}
		mapped := snap.contact_count > 0 && string(snap.last_callsign[:snap.last_call_len]) == "CT1ABC" &&
		          string(snap.last_grid[:snap.last_grid_len]) == "IM58"
		view_ok := true
		for expanded in ([2]bool{false,true}) {
			ui.map_expanded = expanded
			ui_render_frame(gfx, &ui, shared, cfg, snap, 0.016, 1)
			v := &ui.decoder_view
			if strings.trim_space(string(v.text[:v.count])) != msg { view_ok = false }
		}
		pass = pass && err < BAND_BIN_HZ && mapped && view_ok && snap.waterfall_seq > 0 &&
		       snap.sdr_usb_gaps == 0 && snap.sdr_dropped == 0 && snap.sdr_callbacks > 0
		fmt.printfln("   %.6f MHz | RF error %.2f Hz | audio %.3f | BFO %.1f dB | map %v | views %v | %s | %v",
			cfg.tune_freq_hz/1e6, err, peak, ratio, mapped, view_ok, text, pass)
		return pass
	}
	fmt.printfln("[Test 14] 6 MS/s signed IQ to 48 kHz stereo | peak %.3f, BFO vs +30 Hz %.1f dB | %s | %v", peak, ratio, text, pass)
	return pass
}

// Exercise weak time-varying interference below the old six-times-noise
// comb threshold. Keep keyed signals on the kHz and at an unrelated offset.
test_offset_comb :: proc() -> bool {
	center :: 3_535_000.0
	r := radiometer_init(BAND_FFT_SIZE, WATERFALL_ROW_SEC)
	defer radiometer_destroy(&r)
	p := make([]f64, BAND_FFT_SIZE)
	defer delete(p)
	lines: [16]Detected_Station
	hz := [12]f64{-11008,-10008,-9008,-8008,-7008,-6008,-5008,-4008,-3008,-2008,1000,2337}
	n := 0
	for frame in 0 ..< 100 {
		for &v in p { v = 1 }
		for offset in hz {
			pos := offset/BAND_BIN_HZ + BAND_FFT_SIZE/2
			for i in int(pos)-3 ..= int(pos)+3 {
				x := f64(i)-pos
				if frame%4 < 2 { p[i] += 7*math.exp(-0.74*x*x) }
			}
		}
		n, _ = radiometer_update(&r,p,5,center,center-15000,center+15000,true,0,lines[:])
	}
	pass := n == 2 && r.extra_comb_count == 10 &&
	        math.abs(lines[0].offset_hz-1000) < 1 && math.abs(lines[1].offset_hz-2337) < 1
	n, _ = radiometer_update(&r,p,5,center,center-15000,center+15000,false,0,lines[:])
	pass = pass && n == len(hz)
	fmt.printfln("[Test 15] Repeated offsets, round-kHz protection and SPUR REJ bypass -> %v", pass)
	return pass
}

// Exercise the real event handler, text layout and SDL clipboard without
// touching the desktop clipboard or requiring a running display server.
test_decoder_selection :: proc() -> (pass: bool) {
	defer fmt.printfln("[Test 16] Decoded text selection, live updates and clipboard -> %v", pass)
	if !sdl3.SetHintWithPriority(sdl3.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE) ||
	   !sdl3.SetHintWithPriority(sdl3.HINT_RENDER_DRIVER, "software", .OVERRIDE) { return false }
	g, ok := gfx_init(false)
	if !ok { return false }
	defer gfx_destroy(&g)
	driver := sdl3.GetCurrentVideoDriver()
	if driver == nil || string(driver) != "dummy" { return false }

	clipboard_is :: proc(want: string) -> bool {
		got := sdl3.GetClipboardText()
		if got == nil { return false }
		defer sdl3.free(got)
		return string(cstring(got)) == want
	}
	button :: proc(g: ^Gfx_Ctx, kind: sdl3.EventType, x, y: f32, clicks: u8 = 1) {
		ev: sdl3.Event
		ev.type = kind
		ev.button.windowID = sdl3.GetWindowID(g.window)
		ev.button.button, ev.button.clicks = sdl3.BUTTON_LEFT, clicks
		sdl3.RenderCoordinatesToWindow(g.renderer, x, y, &ev.button.x, &ev.button.y)
		_ = sdl3.PushEvent(&ev)
	}
	ctrl :: proc(key: sdl3.Keycode) {
		ev: sdl3.Event
		ev.type = .KEY_DOWN
		ev.key.key, ev.key.mod = key, sdl3.KMOD_CTRL
		_ = sdl3.PushEvent(&ev)
	}

	shared := new(App_Shared)
	defer free(shared)
	shared.cfg = default_receiver_config()
	ui: UI_State
	v, snap := &ui.decoder_view, &shared.snap
	bounds := sdl3.FRect{1450, 1306, 1046, 352}
	msg := "CQ DE CT1ABC/P IM58KR 599 73 TEST CQ DX DE DL3KWR/P JO61 CQ CQ DE CT1ABC/P IM58KR 599 73 TEST CQ DX DE DL3KWR/P JO61 CQ CQ DE CT1ABC/P IM58KR 599 73 TEST"
	snap.decoded_len = copy(snap.decoded_text[:], msg)
	ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	render_decoder_text(&g, &ui, snap, bounds, 1658)
	if v.rows < 2 { return false }

	// Drag backwards over a wrap while the incoming buffer changes.
	end := v.starts[1]+4
	button(&g, .MOUSE_BUTTON_DOWN, bounds.x+4*v.advance, bounds.y+48)
	ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	snap.decoded_text[6] = 'X'
	render_decoder_text(&g, &ui, snap, bounds, 1658)
	button(&g, .MOUSE_BUTTON_UP, bounds.x+6*v.advance, bounds.y+16)
	ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	render_decoder_text(&g, &ui, snap, bounds, 1658)
	if v.anchor != end || v.caret != 6 { return false }
	ctrl(sdl3.K_C)
	ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	if !clipboard_is(msg[6:end]) || decoder_view_held(v) { return false }
	render_decoder_text(&g, &ui, snap, bounds, 1658)
	if v.text[6] != 'X' { return false }

	// Double click a portable callsign and use the panel button to copy.
	snap.decoded_text[6] = 'C'
	render_decoder_text(&g, &ui, snap, bounds, 1658)
	if decoder_view_hit(v, bounds.x+bounds.w, bounds.y+16, true) != v.count { return false }
	x, y := bounds.x+13.8*v.advance, bounds.y+16
	button(&g, .MOUSE_BUTTON_DOWN, x, y, 2)
	button(&g, .MOUSE_BUTTON_UP, x, y, 2)
	ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	if v.anchor != 6 || v.caret != 14 { return false }
	for want in ([?]string{"CT1ABC/P", msg}) {
		button(&g, .MOUSE_BUTTON_DOWN, 2440, 1670)
		button(&g, .MOUSE_BUTTON_UP, 2440, 1670)
		ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
		render_decoder_text(&g, &ui, snap, bounds, 1658)
		if !clipboard_is(want) || decoder_view_held(v) { return false }
	}
	// Review a long history without retuning. Select all must include
	// both the hidden lines and the last character in the buffer.
	for snap.decoded_len < len(snap.decoded_text) {
		snap.decoded_len += copy(snap.decoded_text[snap.decoded_len:], msg)
	}
	render_decoder_text(&g, &ui, snap, bounds, 1658)
	ui.mouse_x, ui.mouse_y = x, y
	wheel: sdl3.Event
	wheel.type, wheel.wheel.y = .MOUSE_WHEEL, 2
	if !sdl3.PushEvent(&wheel) { return false }
	dirty, _ := ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	if dirty || v.scroll != 2 { return false }
	ctrl(sdl3.K_A)
	ctrl(sdl3.K_INSERT)
	ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	if !clipboard_is(string(snap.decoded_text[:])) || decoder_view_held(v) { return false }
	snap.decoded_len = 0
	render_decoder_text(&g, &ui, snap, bounds, 1658)
	ctrl(sdl3.K_C)
	ui_handle_events(&g, &ui, shared, &shared.cfg, snap)
	return v.count == 0 && clipboard_is(string(snap.decoded_text[:]))
}
