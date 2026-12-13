package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Export only the CW window. The ADC runs wide, so remove bins outside
// the requested interval before writing any IQ. Periodic Hann analysis
// and synthesis with 50% overlap, including both ends of the recording.
cw_window_iq :: proc(samples: []complex128, center, lo, hi: f64) -> []complex64 {
	n :: BAND_FFT_SIZE
	hop :: n/2
	plan := fft_plan_init(n, .Periodic_Hann)
	defer fft_plan_destroy(&plan)
	buf := make([]complex128, n)
	defer delete(buf)
	out := make([]complex64, len(samples))
	for pos := -hop; pos < len(samples); pos += hop {
		for &x, j in buf {
			i := pos+j
			x = samples[i]*complex(plan.window[j],0) if i >= 0 && i < len(samples) else 0
		}
		fft_execute(&plan, buf)
		for &x, j in buf {
			hz := center + f64(j if j < hop else j-n)*BAND_BIN_HZ
			if hz < lo || hz >= hi { x = 0 }
		}
		fft_execute(&plan, buf, true)
		for j in max(0,-pos) ..< min(n,len(samples)-pos) {
			w := plan.window[j]
			gain := w/(w*w+(1-w)*(1-w))
			out[pos+j] += complex64(buf[j]*complex(gain,0))
		}
	}
	return out
}

save_cw_capture :: proc(dir, name, summary: string, samples: []complex128, center, lo, hi: f64, peaks: []Survey_Peak) -> bool {
	prefix := fmt.tprintf("%s/%s", dir,name)
	packed := cw_window_iq(samples,center,lo,hi)
	defer delete(packed)
	path := fmt.tprintf("%s.cf32",prefix)
	if err := os.write_entire_file(path, mem.slice_to_bytes(packed), {.Read_User,.Write_User}); err != nil {
		fmt.eprintfln("Cannot save %s (%v)", path, err)
		return false
	}
	meta := fmt.tprintf("%s CW | antenna A | bias-T off | %.0f to %.0f Hz | LO %.0f Hz | %.0f samples/s | complex float32 IQ\n%s\n",
		name,lo,hi,center,BAND_IQ_RATE_HZ,summary)
	lines := make([dynamic]u8, context.temp_allocator)
	append(&lines, ..transmute([]u8)meta)
	header := "RF Hz | bin dBFS | hits | noise power/Hz\n"
	append(&lines, ..transmute([]u8)header)
	for &p in peaks {
		line := fmt.tprintf("%.3f | %.2f | %d | %.12e\n",p.station.freq_hz,p.station.int_db,p.seen,p.noise_psd)
		append(&lines, ..transmute([]u8)line)
	}
	if err := os.write_entire_file(fmt.tprintf("%s.txt",prefix),lines[:],{.Read_User,.Write_User}); err != nil {
		fmt.eprintfln("Cannot write capture details for %s (%v)", name,err)
		return false
	}
	fmt.printfln("Saved %s | %d candidates | %.1f MB",path,len(peaks),f64(len(packed)*size_of(complex64))/1e6)
	return true
}

// Use the candidates measured before the band mask was applied. Estimating
// the floor again from zeros just outside the edges would bias it low.
read_cw_capture :: proc(dir, name: string, r: ^CW_Survey_Record) -> bool {
	prefix := fmt.tprintf("%s/%s",dir,name)
	meta, err := os.read_entire_file(fmt.tprintf("%s.txt",prefix),context.temp_allocator)
	if err != nil { return false }
	lines := strings.split_lines(string(meta),context.temp_allocator)
	if len(lines) < 3 { return false }
	cfg: Receiver_Config
	survey_configure(&cfg,find_band_by_name(name))
	lo, hi := station_search_range(&cfg)
	expected := fmt.tprintf("%s CW | antenna A | bias-T off | %.0f to %.0f Hz | LO %.0f Hz | %.0f samples/s | complex float32 IQ",
		name,lo,hi,cfg.center_freq_hz,BAND_IQ_RATE_HZ)
	if lines[0] != expected || lines[2] != "RF Hz | bin dBFS | hits | noise power/Hz" { return false }
	r.band = name
	r.peaks = make([dynamic]Survey_Peak)
	for line in lines[3:] {
		if len(line) == 0 { continue }
		fields := strings.split(line," | ",context.temp_allocator)
		if len(fields) != 4 { return false }
		f, a := strconv.parse_f64(fields[0])
		db, b := strconv.parse_f64(fields[1])
		hits, c := strconv.parse_int(fields[2],10)
		psd, d := strconv.parse_f64(fields[3])
		if !(a && b && c && d && f >= lo && f < hi && psd > 0 && psd < 1 &&
		     db >= -300 && db < 100 && hits > 0) { return false }
		st := Detected_Station{freq_hz=f,offset_hz=f-cfg.center_freq_hz,int_db=db}
		append(&r.peaks, Survey_Peak{station=st,noise_psd=psd,seen=hits})
	}
	data, data_err := os.read_entire_file(fmt.tprintf("%s.cf32",prefix),context.allocator)
	if data_err != nil { return false }
	defer delete(data)
	if len(data) != SURVEY_N*size_of(complex64) { return false }
	samples := ([^]complex64)(raw_data(data))
	r.samples = make([]complex128,SURVEY_N)
	for &v,i in r.samples { v = complex128(samples[i]) }
	fmt.println(lines[0])
	fmt.println(lines[1])
	return true
}

replay_cw_directory :: proc(dir, which: string) -> bool {
	count := 0
	for name in CW_SURVEY_BANDS {
		if which != "" && which != name { continue }
		if !os.exists(fmt.tprintf("%s/%s.txt",dir,name)) && !os.exists(fmt.tprintf("%s/%s.cf32",dir,name)) { continue }
		r: CW_Survey_Record
		defer survey_record_destroy(&r)
		if !read_cw_capture(dir,name,&r) {
			fmt.eprintfln("Incomplete or invalid %s recording in %s",name,dir)
			return false
		}
		cfg: Receiver_Config
		survey_configure(&cfg,find_band_by_name(name))
		lo, hi := station_search_range(&cfg)
		start := cw_startup_samples(r.samples,cfg.center_freq_hz,lo,hi)
		if start > 0 { fmt.printfln("Broadband startup surge | ignoring first %.2f s in replay",f64(start)/BAND_IQ_RATE_HZ) }
		report_cw_replay(&r,start)
		count += 1
	}
	if count == 0 { fmt.eprintfln("No matching CW recordings in %s",dir) }
	return count > 0
}

// Older files may include the tuner settling. Compare in-band median FFT
// power so that a strong CW signal at the start is not enough to trim it.
cw_startup_samples :: proc(samples: []complex128, center, lo, hi: f64) -> int {
	n :: 8192
	fs :: int(BAND_IQ_RATE_HZ)
	if len(samples) < 2*fs { return 0 }
	plan := fft_plan_init(n)
	defer fft_plan_destroy(&plan)
	work := make([]complex128,n)
	p := make([]f64,n)
	defer delete(work)
	defer delete(p)
	left := clamp(n/2+int((lo-center)*n/BAND_IQ_RATE_HZ),0,n-1)
	right := clamp(n/2+int((hi-center)*n/BAND_IQ_RATE_HZ),left+1,n)
	floors: [7]f64
	for &floor,i in floors {
		start := i*n if i < 3 else (i-1)*fs/4
		fft_power_spectrum_shifted(&plan,samples[start:start+n],work,p)
		slice.sort(p[left:right])
		floor = p[(left+right)/2]
	}
	slice.sort(floors[:3])
	slice.sort(floors[3:])
	// Require an 8 dB rise in at least two of the three opening windows.
	if floors[1] > 6.31*max(floors[5],1e-22) { return fs*2/5 }
	return 0
}
