package main

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:testing"
import "core:strings"
import "vendor:sdl3"

// Local field recording verification. Files are read without starting SDR,
// live registry or speaker devices. Capture stereo samples at the callback.
when #config(CW_FIELD_DIR, "") != "" {
	@(test)
	cw_field_replay :: proc(t: ^testing.T) {
		check_field_recordings(t, #config(CW_FIELD_DIR, ""))
	}
}

check_field_recordings :: proc(t: ^testing.T, dir: string) {
	out :: #config(CW_AUDIO_DIR,"")

	if !sdl3.SetHintWithPriority(sdl3.HINT_VIDEO_DRIVER,"dummy",.OVERRIDE) ||
	   !sdl3.SetHintWithPriority(sdl3.HINT_RENDER_DRIVER,"software",.OVERRIDE) {
		testing.expect(t,false)
		return
	}
	g,ok := gfx_init(false)
	testing.expect(t,ok)
	if !ok { return }
	defer gfx_destroy(&g)
	defer {
		delete(g_world_geo.all_pts)
		delete(g_world_geo.coast_rings)
		delete(g_world_geo.border_lines)
		g_world_geo = {}
	}
	if string(sdl3.GetCurrentVideoDriver()) != "dummy" { testing.expect(t,false); return }
	cases := [?]struct {name:string, freq, bw:f64}{
		{"80m",3_534_048,100},{"80m",3_534_048,250},{"80m",3_528_050,50},
		{"80m",3_541_500,100},{"80m",3_556_000,100},
		{"40m",7_015_510,100},{"10m",28_000_676,100},{"6m",50_060_607,100},
		{"80m",3_525_000,250},{"40m",7_018_000,250},{"10m",28_025_000,250},{"6m",50_090_000,250},
	}
	for tc in cases {
		r: CW_Survey_Record
		defer survey_record_destroy(&r)
		good := read_cw_capture(dir,tc.name,&r)
		testing.expect(t, good, fmt.tprintf("Cannot read %s/%s recording", dir, tc.name))
		if !good {return}
		shared := new(App_Shared)
		defer free(shared)
		cfg := &shared.cfg
		survey_configure(cfg,find_band_by_name(tc.name))
		lo,hi := station_search_range(cfg)
		skip := cw_startup_samples(r.samples,cfg.center_freq_hz,lo,hi)
		cfg.tune_freq_hz, cfg.filter_bw_hz = tc.freq,tc.bw
		for width,i in BANDWIDTH_PRESETS { if tc.bw == width { cfg.bw_index = i } }
		e := dsp_engine_create(shared,false,false)
		defer dsp_engine_destroy(e)
		e.audio = new(Audio_Engine)
		e.audio.device.pUserData = e.audio
		e.audio.active = true
		defer e.audio.active = false
		n := len(r.samples)-skip
		audio := make([]f32,2*(n/5))
		defer delete(audio)
		peak,lock := 0.0,0.0
		for pos := 0; pos < n; pos += 2400 {
			dsp_process_240k_block(e,r.samples[skip+pos:skip+pos+2400],cfg)
			if e.enhancer.carrier_locked {lock+=0.01}
			if e.audio.write_idx-e.audio.read_idx != 480 {testing.expect(t,false);return}
			audio_data_callback(&e.audio.device,&audio[2*(pos/5)],nil,480)
		}
		for i := 0; i < len(audio); i += 2 {
			if audio[i] != audio[i+1] {
				testing.expect(t, false, "Stereo channels differ or contain NaN")
				return
			}
			peak = max(peak, math.abs(f64(audio[i])))
		}
		testing.expect(t, peak > 0 && peak <= 1)
		snap := &shared.snap
		testing.expect(t,snap.waterfall_seq > 0 && snap.tune_freq_hz == tc.freq)
		ui: UI_State
		for expanded in ([2]bool{false,true}) {
			ui.map_expanded = expanded
			ui_render_frame(&g, &ui, shared, cfg, snap, 0.016, 1)
			v := &ui.decoder_view
			testing.expect(t,string(v.text[:v.count])==string(snap.decoded_text[:snap.decoded_len]))
			if v.count > 0 {
				decoder_copy(v,true)
				got := sdl3.GetClipboardText()
				testing.expect(t,got != nil && string(cstring(got))==string(v.text[:v.count]))
				sdl3.free(got)
			}
		}
		fmt.printfln("Field | %s | %.0f Hz | %.0f Hz | lock %.1f s | stereo frames %d | peak %.3f | map entries %d | %s",tc.name,tc.freq,tc.bw,lock,len(audio)/2,peak,snap.contact_count,strings.trim_space(string(snap.decoded_text[:snap.decoded_len])))
		if out!="" {
			path := fmt.tprintf("%s/%.0f-%.0f.f32",out,tc.freq,tc.bw)
			testing.expect(t,os.write_entire_file(path,mem.slice_to_bytes(audio)) == nil)
		}
		free_all(context.temp_allocator)
	}
}
