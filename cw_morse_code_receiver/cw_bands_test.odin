package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"
import "vendor:sdl3"

// Known inputs only. Never open a radio, audio device or desktop clipboard.
@(test)
cw_bands :: proc(t: ^testing.T) {
	if !sdl3.SetHintWithPriority(sdl3.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE) ||
	   !sdl3.SetHintWithPriority(sdl3.HINT_RENDER_DRIVER, "software", .OVERRIDE) {
		testing.expect(t, false, "Cannot isolate SDL test window")
		return
	}
	g, ok := gfx_init(false)
	testing.expect(t, ok)
	if !ok { return }
	defer gfx_destroy(&g)
	defer {
		delete(g_world_geo.all_pts)
		delete(g_world_geo.coast_rings)
		delete(g_world_geo.border_lines)
		g_world_geo = {}
	}

	fmt.println("INJECTED CW ONLY | signed IQ 6 MS/s, +30 Hz, 20 WPM | 48 kHz stereo | no hardware")
	for name, i in CW_SURVEY_BANDS {
		idx := find_band_by_name(name)
		testing.expect(t, idx >= 0)
		if idx < 0 { continue }
		b := AMATEUR_CW_BANDS[idx]
		lo, hi := cw_survey_range(b)
		fmt.printfln("%s | %.6f to %.6f MHz", name, lo/1e6, hi/1e6)
		testing.expect(t, lo >= b.cw_start_hz && hi <= b.cw_end_hz &&
		               b.default_tune_hz > lo && b.default_tune_hz+30 < hi)
		testing.expect(t, test_sdr_to_audio(idx, &g))
		if i < 4 {
			// Exercise both sides of the CW window with drift, QSB,
			// impulses and a stronger carrier toward the band interior.
			testing.expect(t, test_radio_message(20, -3, 20, 0.65, 150, .CW_L, "CQ DE CT1ABC 73", 250, 0, lo+300))
			testing.expect(t, test_radio_message(35, 2, -13, -0.40, 100, .CW_U, "CQ CQ DE G3ABC K", -250, 0, hi-300))
		}
		free_all(context.temp_allocator)
	}
	fmt.println("4m PT | injected CW at the preset dial only")
	testing.expect(t, test_sdr_to_audio(find_band_by_name("4m PT"), &g))
}

// A carrier may be inside the window even when the nearest FFT bin is
// outside. Validate the final interpolated RF value on both edges.
@(test)
cw_station_limits :: proc(t: ^testing.T) {
	r := radiometer_init(BAND_FFT_SIZE, WATERFALL_ROW_SEC)
	defer radiometer_destroy(&r)
	p := make([]f64, BAND_FFT_SIZE)
	defer delete(p)
	lines: [8]Detected_Station
	failures := 0
	for name in CW_SURVEY_BANDS {
		b := AMATEUR_CW_BANDS[find_band_by_name(name)]
		lo, hi := cw_survey_range(b)
		for f in ([4]f64{lo-1, lo+1, hi-1, hi+1}) {
			radiometer_reset(&r)
			for &v in p { v = 1 }
			pos := (f-b.center_hz)/BAND_BIN_HZ + BAND_FFT_SIZE/2
			for i in int(pos)-4 ..= int(pos)+4 {
				x := f64(i)-pos
				p[i] += 1000*math.exp(-0.74*x*x)
			}
			n, _ := radiometer_update(&r,p,5,b.center_hz,lo,hi,true,0,lines[:])
			want := 1 if f >= lo && f < hi else 0
			if n != want || (n == 1 && math.abs(lines[0].freq_hz-f) > 0.1) {
				fmt.printfln("Boundary failure %s | %.1f Hz | expected %d, received %d", name,f,want,n)
				failures += 1
			}
		}
	}
	fmt.printfln("Station search boundaries | %d checks | %d failures", 4*len(CW_SURVEY_BANDS), failures)
	testing.expect(t, failures == 0)
}

// Keep phase and amplitude intact across the overlap boundaries. A
// stronger out-of-window signal must be removed before any disk write.
@(test)
cw_capture_filter :: proc(t: ^testing.T) {
	n :: BAND_FFT_SIZE
	x := make([]complex128, 5*n+157)
	defer delete(x)
	carrier, outside := Complex_NCO{}, Complex_NCO{}
	nco_set_freq(&carrier, -10_217.4, BAND_IQ_RATE_HZ)
	nco_set_freq(&outside, 37_936.2, BAND_IQ_RATE_HZ)
	for &sample in x {
		sample = nco_next(&carrier) + 10*nco_next(&outside)
	}
	out := cw_window_iq(x,3_535_000,3_500_000,3_570_000)
	defer delete(out)
	ref := Complex_NCO{}
	nco_set_freq(&ref, -10_217.4, BAND_IQ_RATE_HZ)
	worst := 0.0
	for sample, i in out {
		ideal := nco_next(&ref)
		if i >= n && i < len(out)-n {
			worst = max(worst,power_of(complex128(sample)-ideal))
		}
	}
	fmt.printfln("CW window export | worst residual %.1f dB",power_to_db(worst))
	testing.expect(t, len(out) == len(x) && worst < 1e-10)
}

@(test)
cw_capture_disk :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "cw-verify-", context.temp_allocator)
	testing.expect(t,err == nil)
	if err != nil { return }
	defer os.remove_all(dir)
	x := make([]complex128, SURVEY_N)
	defer delete(x)
	carrier := Complex_NCO{}
	nco_set_freq(&carrier, 1703, BAND_IQ_RATE_HZ)
	st := Sim_CW_Station{message="CQ DE CT1ABC IM58 73"}
	sim_compile_message_bits(&st)
	env := 0.0
	for &sample, i in x {
		bit := i/14_400 // 20 WPM at 240 kS/s
		key := bit < st.bit_len && st.bit_stream[bit] > 0
		env += ((0.001 if key else 0.0)-env)/720
		sample = nco_next(&carrier)*complex(env,0)
	}
	peaks := [1]Survey_Peak{{station=Detected_Station{freq_hz=3_536_703,int_db=-65},seen=6,noise_psd=1e-11}}
	testing.expect(t, save_cw_capture(dir,"80m","test fixture",x,3_535_000,3_500_000,3_570_000,peaks[:]))
	r: CW_Survey_Record
	defer survey_record_destroy(&r)
	ok := read_cw_capture(dir,"80m",&r)
	testing.expect(t,ok && len(r.peaks)==1 && len(r.samples)==len(x))
	if !ok || len(r.peaks)!=1 { return }
	report_cw_replay(&r)
	p := &r.peaks[0]
	testing.expect(t, string(p.text[:p.text_len]) == st.message && p.seen == 6)
}

// On a crowded band a rejected continuous carrier can fall exactly on
// one of the shoulder bins used to measure a keyed peak's prominence.
@(test)
cw_beside_steady_tone :: proc(t: ^testing.T) {
	r := radiometer_init(BAND_FFT_SIZE, WATERFALL_ROW_SEC)
	defer radiometer_destroy(&r)
	p := make([]f64,BAND_FFT_SIZE)
	defer delete(p)
	lines: [16]Detected_Station
	center :: 3_535_000.0
	for dir in ([2]int{-1,1}) {
		radiometer_reset(&r)
		bin := BAND_FFT_SIZE/2-950
		key := bin+6*dir
		n := 0
		for frame in 0 ..< 90 {
			for &v in p { v = 1 }
			for j in -3 ..= 3 {
				shape := math.exp(-0.74*f64(j*j))
				p[bin+j] += 100*shape
				if frame%6 < 3 { p[key+j] += 24*shape }
			}
			n,_ = radiometer_update(&r,p,5,center,center-35000,center+35000,true,0,lines[:])
		}
		want := center+f64(key-BAND_FFT_SIZE/2)*BAND_BIN_HZ
		testing.expect(t,n == 1 && math.abs(lines[0].freq_hz-want) < 1)
	}
}

@(test)
cw_startup_check :: proc(t: ^testing.T) {
	fs :: int(BAND_IQ_RATE_HZ)
	x := make([]complex128,2*fs)
	defer delete(x)
	sim := cw_simulator_init()
	tone := Complex_NCO{}
	nco_set_freq(&tone,4543,BAND_IQ_RATE_HZ)
	for &v,i in x {
		gi,gq := sim_gaussian_pair(&sim)
		v = complex(gi,gq)*0.001
		if i<fs/8 { v += nco_next(&tone) }
	}
	testing.expect(t,cw_startup_samples(x,3_535_000,3_500_000,3_570_000)==0)
	for &v in x[:fs/8] { v *= 10 }
	testing.expect(t,cw_startup_samples(x,3_535_000,3_500_000,3_570_000)==fs*2/5)
}
