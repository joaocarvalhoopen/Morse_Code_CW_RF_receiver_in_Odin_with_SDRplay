package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// One RF capture covers the complete 80 m preset. The hardware LO is
// outside the band. Two simultaneous digital channels keep both edges
// 45 kHz inside the 240 kS/s Nyquist interval, with no DC hole at their
// centers. Samples stay in memory and the device is released before replay.
SURVEY_LO :: 3_480_000.0
SURVEY_SECONDS :: 30
SURVEY_WIDTH :: 150_000.0
SURVEY_N :: SURVEY_SECONDS * int(BAND_IQ_RATE_HZ)

survey_capture :: proc(channels: [2][]complex128) -> bool {
	cfg := default_receiver_config()
	select_amateur_band(&cfg, find_band_by_name("80m"))
	cfg.center_freq_hz = SURVEY_LO
	cfg.sdr_if_bw_idx = 3 // 1.536 MHz, for offsets +20 through +320 kHz
	cfg.sdr_antenna, cfg.sdr_bias_t = .Ant_A, false
	cfg.online_callsign_lookup = false
	hw := sdr_hardware_create()
	defer sdr_hardware_destroy(hw)
	d1, left := front_end_decimators()
	right := complex_decimator_init(STAGE2_DECIM, len(left.taps), 0.1, 10.5)
	defer complex_decimator_destroy(&d1)
	defer complex_decimator_destroy(&left)
	defer complex_decimator_destroy(&right)
	filters := [2]^Complex_Decimator{&left, &right}
	mix: [2]Complex_NCO
	for &osc, j in mix {
		nco_set_freq(&osc, SURVEY_LO - survey_center(j), STAGE1_RATE_HZ)
	}
	buf := make([]complex128, 60_000)
	defer delete(buf)
	fmt.println("80 m live survey | antenna A | bias-T off | 3.500000 to 3.800000 MHz | 30 s")
	if !sdr_hardware_start(hw, &cfg, true) {
		fmt.eprintln("No live survey data. Check access to the SDRplay API service and port A.")
		return false
	}
	if hw.params.devParams.rspDxParams.antennaSel != .RspDx_ANTENNA_A {
		fmt.eprintln("Antenna A selection failed")
		return false
	}
	start := time.now()
	stamp := start
	n, settling, resets := 0, int(SDR_SAMPLE_RATE_HZ), 0
	overload := false
	for n < SURVEY_N {
		if sync.atomic_load_explicit(&hw.device_lost, .Relaxed) != 0 ||
		   time.duration_seconds(time.since(start)) > SURVEY_SECONDS+15 {
			fmt.eprintfln("Live capture interrupted after %.2f contiguous seconds", f64(n)/BAND_IQ_RATE_HZ)
			return false
		}
		count, gap := sdr_hardware_read_complex128(hw, buf)
		if count == 0 { time.sleep(time.Millisecond); continue }
		if gap {
			if n > 0 { resets += 1 }
			n, settling = 0, int(SDR_SAMPLE_RATE_HZ)
			complex_decimator_reset(&d1)
			for filter in filters { complex_decimator_reset(filter) }
		}
		if sync.atomic_load_explicit(&hw.overload_flag, .Relaxed) != 0 { overload = true }
		for x in buf[:count] {
			y, ready := complex_decimator_push(&d1, x)
			if !ready { continue }
			done := false
			for filter, j in filters {
				z, valid := complex_decimator_push(filter, y*nco_next(&mix[j]))
				if valid {
					channels[j][n] = z
					done = true
				}
			}
			if !done { continue }
			if settling > 0 {
				settling -= STAGE1_DECIM*STAGE2_DECIM
				if settling <= 0 { stamp = time.now() }
				continue
			}
			n += 1
			if n == SURVEY_N { break }
		}
	}
	sdr_hardware_stop(hw)
	h, m, s := time.clock_from_time(stamp)
	fmt.printfln("Live IQ from %02d:%02d:%02d UTC | contiguous %.1f s | resets %d | USB gaps %d | dropped %d | overload observed %v",
		h, m, s, f64(n)/BAND_IQ_RATE_HZ, resets, hw.usb_gaps, hw.dropped, overload)
	return true
}

survey_center :: proc(index: int) -> f64 {
	return 3_500_000.0 + (f64(index)+0.5)*SURVEY_WIDTH
}

Survey_Peak :: struct {
	station: Detected_Station,
	flagged: bool,
	noise_psd: f64,
	seen: int,
	locked_seconds, wpm, timing: f64,
	text: [256]u8,
	text_len: int,
}

// Keep the strongest observation of each peak across the capture.
survey_add_peak :: proc(peaks: ^[dynamic]Survey_Peak, entry: Survey_Peak) {
	for &prev in peaks^ {
		if math.abs(prev.station.freq_hz-entry.station.freq_hz) >= 30 { continue }
		hits := prev.seen+1
		if entry.station.z_score > prev.station.z_score { prev = entry }
		prev.seen = hits
		return
	}
	append(peaks, entry)
}

// Accumulate all candidates seen at successive two-second checkpoints,
// including signals that stopped before the end of the observation.
survey_find :: proc(samples: []complex128, center: f64, report: bool) -> [dynamic]Survey_Peak {
	result := make([dynamic]Survey_Peak)
	plan := fft_plan_init(BAND_FFT_SIZE, .Blackman_Harris)
	defer fft_plan_destroy(&plan)
	r := radiometer_init(BAND_FFT_SIZE, WATERFALL_ROW_SEC)
	defer radiometer_destroy(&r)
	work := make([]complex128, BAND_FFT_SIZE)
	p := make([]f64, BAND_FFT_SIZE)
	// At least ten bins separate candidates. This exceeds the maximum
	// number in 150 kHz and avoids the shorter GUI station list limit.
	stations := make([]Detected_Station, BAND_FFT_SIZE/10+1)
	defer delete(work)
	defer delete(p)
	defer delete(stations)
	lo := center-SURVEY_WIDTH/2
	hi := center+SURVEY_WIDTH/2
	next := 2*int(BAND_IQ_RATE_HZ)
	count := 0
	band_power: [150]f64
	for end := BAND_FFT_SIZE; end <= len(samples); end += BAND_FFT_HOP {
		fft_power_spectrum_shifted(&plan, samples[end-BAND_FFT_SIZE:end], work, p)
		n, _ := radiometer_update(&r, p, 5, center, lo, hi, false, 0, stations, false)
		count += 1
		for val, k in p {
			hz := f64(k-BAND_FFT_SIZE/2)*BAND_BIN_HZ + SURVEY_WIDTH/2
			if hz >= 0 && hz < SURVEY_WIDTH { band_power[int(hz/1000)] += val }
		}
		if end < next && end+BAND_FFT_HOP <= len(samples) { continue }
		next += 2*int(BAND_IQ_RATE_HZ)
		for st in stations[:n] {
			if st.freq_hz < lo || st.freq_hz >= hi { continue }
			bin := BAND_FFT_SIZE/2+int(math.round(st.offset_hz/BAND_BIN_HZ))
			entry := Survey_Peak{station=st, flagged=r.is_steady_spur[bin], seen=1,
				noise_psd=r.noise_mu[bin]/(plan.win_enbw*BAND_BIN_HZ)}
			survey_add_peak(&result, entry)
		}
	}
	if report && count > 0 {
		fmt.println("Mean power in consecutive 1 kHz intervals, dBFS. Each row starts at the indicated kHz.")
		for val, i in band_power {
			if i%10 == 0 { fmt.printf("%4.0f kHz |", lo/1000+f64(i)) }
			fmt.printf(" %5.1f", power_to_db(val/(f64(count)*plan.win_enbw)))
			if i%10 == 9 { fmt.println() }
		}
	}
	slice.sort_by(result[:], proc(a,b: Survey_Peak) -> bool {return a.station.freq_hz < b.station.freq_hz})
	return result
}

// Replay the same samples through each narrow channel. Bypass the audio
// branch and the coarse frequency bank because the survey already found
// the peak. Keep the receiver's blanker, channel filter, carrier decisions
// and timing decoder. The observed local PSD is in linear power per Hz.
survey_decode :: proc(samples: []complex128, peak: ^Survey_Peak) {
	osc := Complex_NCO{}
	nco_set_freq(&osc, -peak.station.offset_hz, BAND_IQ_RATE_HZ)
	nb := nb_init()
	d3 := complex_decimator_init(STAGE3_DECIM, 75, 0.095, 9.5)
	d4 := complex_decimator_init(STAGE4_DECIM, 65, 0.118, 9.5)
	defer complex_decimator_destroy(&d3)
	defer complex_decimator_destroy(&d4)
	filter := cw_filter_init()
	bw :: 100.0
	cw_filter_configure(&filter, .Kaiser_FIR, bw, 0, 20)
	tracker := coherent_enhancer_init()
	t := &tracker.tracker
	defer fft_plan_destroy(&t.fft)
	defer complex_decimator_destroy(&t.decim)
	d := morse_decoder_init()
	// Flush centered decisions at the end without counting padding as RF.
	total := len(samples) + int(1.6*BAND_IQ_RATE_HZ)
	for i in 0 ..< total {
		x := samples[i] if i < len(samples) else complex128(0)
		y, ready := complex_decimator_push(&d3, nb_process(&nb, x*nco_next(&osc), true, 5))
		if !ready { continue }
		z, ok := complex_decimator_push(&d4, y)
		if !ok { continue }
		prob, _, _ := carrier_push(t, cw_filter_process(&filter,z), peak.noise_psd,
			d.wpm, bw, 0, d.on_hist_count < 4, true, nil)
		if t.locked && i < len(samples) { peak.locked_seconds += 1/CW_PROC_RATE_HZ }
		morse_decoder_step(&d, prob, true, true, 20, peak.station.freq_hz, peak.station.snr_db)
		if d.confidence > peak.timing { peak.timing, peak.wpm = d.confidence, d.wpm }
	}
	text := strings.trim_space(string(d.text_buf[:d.text_len]))
	peak.text_len = copy(peak.text[:], transmute([]u8)text)
}

Survey_Work :: struct {
	samples: []complex128,
	peaks: []Survey_Peak,
	start, stride: int,
}

survey_worker :: proc(t: ^thread.Thread) {
	task := (^Survey_Work)(t.data)
	for i := task.start; i < len(task.peaks); i += task.stride {
		survey_decode(task.samples, &task.peaks[i])
		free_all(context.temp_allocator)
	}
}

survey_replay :: proc(samples: []complex128, peaks: []Survey_Peak) {
	workers: [8]^thread.Thread
	jobs: [8]Survey_Work
	n := min(len(peaks), len(workers), max(1,os.get_processor_core_count()-2))
	for i in 0 ..< n {
		jobs[i] = Survey_Work{samples=samples, peaks=peaks, start=i, stride=n}
		workers[i] = thread.create(survey_worker)
		workers[i].data = &jobs[i]
		thread.start(workers[i])
	}
	for worker in workers[:n] {
		thread.join(worker)
		thread.destroy(worker)
	}
}

run_survey_80m :: proc() -> bool {
	channels := [2][]complex128{make([]complex128, SURVEY_N), make([]complex128, SURVEY_N)}
	defer delete(channels[0])
	defer delete(channels[1])
	if !survey_capture(channels) { return false }
	for samples, j in channels {
		c := survey_center(j)
		peaks := survey_find(samples, c, true)
		defer delete(peaks)
		fmt.printfln("%.0f to %.0f kHz | %d narrow peaks including possible interference. Replaying all.", (c-SURVEY_WIDTH/2)/1000, (c+SURVEY_WIDTH/2)/1000, len(peaks))
		survey_replay(samples, peaks[:])
		fmt.println("RF kHz | bin dBFS | hits | lock s | WPM | best timing | type | unverified Morse")
		for &entry in peaks {
			fmt.printfln("%.3f | %.1f | %d | %.1f | %.1f | %.0f%% | %s | %s",
				entry.station.freq_hz/1000, entry.station.int_db, entry.seen, entry.locked_seconds,
				entry.wpm, 100*entry.timing, "steady/comb" if entry.flagged else "candidate",
				string(entry.text[:entry.text_len]))
		}
	}
	return true
}

CW_Survey_Record :: struct {
	band: string,
	samples: []complex128,
	peaks: [dynamic]Survey_Peak,
}

survey_record_destroy :: proc(r: ^CW_Survey_Record) {
	delete(r.samples)
	delete(r.peaks)
	r^ = {}
}

report_cw_replay :: proc(r: ^CW_Survey_Record, start := 0) {
	fmt.printfln("%s | replaying all %d candidates in parallel at 100 Hz",r.band,len(r.peaks))
	survey_replay(r.samples[start:],r.peaks[:])
	fmt.println("RF kHz | bin dBFS | hits | lock s | WPM | best timing | unverified Morse")
	for &p in r.peaks {
		fmt.printfln("%.3f | %.1f | %d | %.1f | %.1f | %.0f%% | %s",p.station.freq_hz/1000,
			p.station.int_db,p.seen,p.locked_seconds,p.wpm,p.timing*100,string(p.text[:p.text_len]))
	}
}

run_cw_survey :: proc(which: string, save := false) -> bool {
	matched := false
	dir := ""
	records: [len(CW_SURVEY_BANDS)]CW_Survey_Record
	defer {
		for &r in records { survey_record_destroy(&r) }
	}
	for name, i in CW_SURVEY_BANDS {
		if which != "all" && which != name && !(which == "priority" && i < 4) { continue }
		if !matched && save {
			dir = fmt.tprintf("reports/cw-%d",time.to_unix_seconds(time.now()))
			if (!os.is_directory("reports") && os.make_directory("reports") != nil) || os.make_directory(dir) != nil {
				fmt.eprintfln("Could not create %s",dir)
				return false
			}
			fmt.printfln("Recording CW windows to %s",dir)
		}
		matched = true
		idx := find_band_by_name(name)
		if idx < 0 || !survey_cw_preset(idx, &records[i],dir) {
			fmt.eprintfln("Live test stopped on %s. No simulated data substituted.", name)
			return false
		}
	}
	if !matched { fmt.eprintfln("Unknown or excluded CW survey band: %s", which) }
	// Candidate count can vary by orders of magnitude. Finish collecting
	// every band before any CPU-intensive per-carrier analysis.
	for &r in records {
		if len(r.samples) > 0 { report_cw_replay(&r) }
	}
	if matched { fmt.println("CW acquisition complete.") }
	return matched
}

survey_configure :: proc(cfg: ^Receiver_Config, band_idx: int) {
	cfg^ = default_receiver_config()
	cfg.cw_survey = band_idx >= 0
	select_amateur_band(cfg, band_idx if cfg.cw_survey else find_band_by_name("80m"))
	lo, hi := station_search_range(cfg)
	if cfg.cw_survey && (cfg.center_freq_hz < lo || cfg.center_freq_hz >= hi) {
		cfg.center_freq_hz = (lo+hi)/2
		set_tune_freq(cfg, AMATEUR_CW_BANDS[cfg.band_index].default_tune_hz)
	}
	cfg.online_callsign_lookup = false
	cfg.sdr_antenna, cfg.sdr_bias_t = .Ant_A, false
}

// Both modes run the full receiver at the preset dial. The original
// 80 m comparison also replays each entry in its final GUI list through
// the full DSP. Multiband runs save or queue candidates for narrow replay.
survey_cw_preset :: proc(band_idx := -1, record: ^CW_Survey_Record = nil, dir := "") -> bool {
	shared := new(App_Shared)
	defer free(shared)
	cfg := &shared.cfg
	survey_configure(cfg,band_idx)
	band := AMATEUR_CW_BANDS[cfg.band_index]
	lo, hi := station_search_range(cfg)
	if cfg.tune_freq_hz < lo || cfg.tune_freq_hz >= hi { return false }
	e := dsp_engine_create(shared, false, false)
	defer dsp_engine_destroy(e)
	hw := e.sdr_hw
	samples := make([]complex128, SURVEY_N)
	retained := false
	defer { if !retained { delete(samples) } }
	fmt.printfln("Requesting %s CW | antenna A | bias-T off | %.6f to %.6f MHz | 250 Hz | SPUR REJ on",
		band.name, lo/1e6, hi/1e6)
	if !sdr_hardware_start(hw, cfg, true) { return false }
	if hw.params.devParams.rspDxParams.antennaSel != .RspDx_ANTENNA_A ||
	   hw.params.devParams.rspDxParams.biasTEnable != 0 {
		fmt.eprintln("Could not verify antenna A with bias-T off")
		return false
	}

	start := time.now()
	stamp := start
	// Reuse the same FFT frames. In comparison mode only, disable the
	// repeated-offset test and keep the original 48-slot limit.
	ref := radiometer_init(BAND_FFT_SIZE, WATERFALL_ROW_SEC)
	defer radiometer_destroy(&ref)
	prior := make([]Detected_Station, BAND_FFT_SIZE/10+1 if cfg.cw_survey else MAX_DETECTED_STATIONS)
	defer delete(prior)
	prior_n := 0
	peaks := make([dynamic]Survey_Peak)
	defer { if !retained { delete(peaks) } }
	checkpoint :: 2*int(BAND_IQ_RATE_HZ)
	next := checkpoint
	// Exclude tuner startup from both the detector and the message clock.
	// Keep the full 30 seconds after settling, including on a stream reset.
	settling := int(BAND_IQ_RATE_HZ)
	n, resets := 0, 0
	overload := false
	for n < len(samples) {
		if sync.atomic_load_explicit(&hw.device_lost, .Relaxed) != 0 ||
		   time.duration_seconds(time.since(start)) > SURVEY_SECONDS+15 {
			fmt.eprintln("No complete live capture")
			return false
		}
		count, gap := sdr_hardware_read_complex128(hw, e.buf_6m)
		if count == 0 { time.sleep(time.Millisecond); continue }
		if gap {
			if n > 0 { resets += 1 }
			dsp_reset_path(e, true)
			radiometer_reset(&ref)
			e.decoder = morse_decoder_init()
			clear(&peaks)
			prior_n, next = 0, checkpoint
			settling = int(BAND_IQ_RATE_HZ)
			n = 0
		}
		if sync.atomic_load_explicit(&hw.overload_flag, .Relaxed) != 0 { overload = true }
		n12 := complex_decimator_process_block(&e.decim1, e.buf_6m[:count], e.buf_1_2m)
		n240 := complex_decimator_process_block(&e.decim2, e.buf_1_2m[:n12], e.buf_240k)
		skip := min(settling,n240)
		settling -= skip
		if skip == n240 { continue }
		if n == 0 { stamp = time.now() }
		got := copy(samples[n:], e.buf_240k[skip:n240])
		prev := e.waterfall_seq
		dsp_process_240k_block(e, samples[n:n+got], cfg)
		if prev != e.waterfall_seq {
			prior_n, _ = radiometer_update(&ref, e.fft_power, INTEGRATION_SECONDS[cfg.int_window],
				cfg.center_freq_hz, lo, hi, true, 0, prior, true, cfg.cw_survey)
		}
		n += got
		if cfg.cw_survey && n >= next {
			next += checkpoint
			for st in prior[:prior_n] {
				if st.freq_hz >= lo && st.freq_hz < hi {
					bin := BAND_FFT_SIZE/2 + int(math.round(st.offset_hz/BAND_BIN_HZ))
					psd := ref.noise_mu[bin]/(e.band_fft.win_enbw*BAND_BIN_HZ)
					survey_add_peak(&peaks, Survey_Peak{station=st, seen=1, noise_psd=psd})
				}
			}
		}
	}
	sdr_hardware_stop(hw)
	h, m, s := time.clock_from_time(stamp)
	summary := fmt.tprintf("Live IQ from %02d:%02d:%02d UTC | contiguous %.1f s | resets %d | USB gaps %d | dropped %d | overload observed %v",
		h, m, s, f64(n)/BAND_IQ_RATE_HZ, resets, hw.usb_gaps, hw.dropped, overload)
	fmt.println(summary)
	fmt.printfln("At the preset dial %.3f kHz | %s", cfg.tune_freq_hz/1000, string(e.decoder.text_buf[:e.decoder.text_len]))
	if cfg.cw_survey {
		slice.sort_by(peaks[:], proc(a,b: Survey_Peak) -> bool {return a.station.freq_hz < b.station.freq_hz})
		fmt.printfln("%d distinct candidates from two-second checkpoints. Peaks alone do not confirm CW.", len(peaks))
		if dir != "" {
			return save_cw_capture(dir,band.name,summary,samples,cfg.center_freq_hz,lo,hi,peaks[:])
		}
		record^ = CW_Survey_Record{band.name,samples,peaks}
		retained = true
		return true
	} else {
		fmt.printf("Reference list before repeated-offset test (kHz) |")
		for st in prior[:prior_n] { fmt.printf(" %.3f",st.freq_hz/1000) }
		fmt.println()
		fmt.printfln("Additional periodic peaks flagged in analysis span including guards | %d", e.radiometer.extra_comb_count)
		fmt.printfln("Replaying all %d entries in the final receiver list (limit %d)", e.station_count, MAX_DETECTED_STATIONS)
		for st in e.active_stations[:e.station_count] { append(&peaks, Survey_Peak{station=st}) }
	}
	fmt.println("RF kHz | bin dBFS | lock s | WPM | best timing | peak audio | unverified Morse")
	for &peak in peaks {
		st := peak.station
		dsp_reset_path(e, true)
		e.decoder = morse_decoder_init()
		cfg.tune_freq_hz = st.freq_hz
		locked, timing, wpm, audio_peak := 0.0, 0.0, 0.0, 0.0
		for pos := 0; pos < len(samples); pos += 2400 {
			dsp_process_240k_block(e, samples[pos:pos+2400], cfg)
			if e.enhancer.carrier_locked { locked += 0.01 }
			if e.decoder.confidence > timing { timing, wpm = e.decoder.confidence, e.decoder.wpm }
			for val in e.scope_audio { audio_peak = max(audio_peak,math.abs(val)) }
		}
		text := strings.trim_space(string(e.decoder.text_buf[:e.decoder.text_len]))
		fmt.printfln("%.3f | %.1f | %.1f | %.1f | %.0f%% | %.3f | %s",
			st.freq_hz/1000, st.int_db, locked, wpm, timing*100, audio_peak, text)
		free_all(context.temp_allocator)
	}
	return true
}
