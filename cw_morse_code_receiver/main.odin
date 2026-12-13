package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "vendor:sdl3"

// ============================================================================
// CW-285K WWII SIGNAL CORPS DIGITAL MORSE CODE RECEIVER — MAIN ENTRY POINT
//
// Usage:
//   ./cw_morse_code_receiver.exe                Launch 4K Fullscreen Live SDRplay (6 MSPS 14-bit)
//   ./cw_morse_code_receiver.exe -sim           Launch 4K Fullscreen HF CW Multi-Station Simulator
//   ./cw_morse_code_receiver.exe -windowed      Launch in resizable 1920x1080 window (F11 toggles)
//   ./cw_morse_code_receiver.exe -band 20m      Start directly on specified amateur band
//   ./cw_morse_code_receiver.exe -freq 7.018    Start tuned to specific frequency in MHz
//   ./cw_morse_code_receiver.exe -selftest      Run full f64/c128 DSP, sub-noise & geodesic test suite
// ============================================================================

print_usage :: proc() {
	fmt.println("SIGNAL CORPS CW-285K — WWII Epoch 4K CW Morse Code Receiver (Odin f64/complex128)")
	fmt.println("Usage:")
	fmt.println("  ./cw_morse_code_receiver.exe [options]")
	fmt.println("Options:")
	fmt.println("  -sim              Start in multi-station HF CW simulator mode (includes -16.5 dB sub-noise DX)")
	fmt.println("  -windowed         Start windowed (1920x1080) instead of 4K fullscreen (F11 toggles anytime)")
	fmt.println("  -band <name>      Start on band (2200m,630m,160m,80m,60m PT,40m,30m,20m,17m,15m,12m,10m,10m BCN,6m,4m PT,2m,70cm,23cm)")
	fmt.println("  -freq <MHz>       Tune directly to frequency in MHz (e.g. -freq 7.018)")
	fmt.println("  -survey-80m-cw    Verify all final station-list entries using the normal 80 m preset")
	fmt.println("  -survey-cw <set>  Live CW only, antenna A. Use priority (80m,40m,10m,6m), all, or a band name")
	fmt.println("  -capture-cw <set> Save 30 seconds per CW window in a new reports directory, without replay")
	fmt.println("  -replay-cw <dir>  Decode saved CW recordings offline. Optionally add one band name")
	fmt.println("  -survey-80m       Live-only 30 s survey of 3.500-3.800 MHz on antenna A, no audio or lookups")
	fmt.println("  -selftest         Run headless DSP, FFT, filter, sub-noise decoder & Lisbon geodesic self-test")
	fmt.println("  -h, --help        Show this help")
}

main :: proc() {
	fullscreen     := true
	force_sim      := false
	run_self       := false
	survey_80m     := false
	survey_cw      := false
	start_bigmap   := false
	screenshot_out := ""
	init_band      := -1
	init_freq      := -1.0

	args := os.args
	for i := 1; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "-h", "--help":
			print_usage()
			return
		case "-sim":
			force_sim = true
		case "-windowed":
			fullscreen = false
		case "-bigmap":
			start_bigmap = true
		case "-replay-cw":
			if i != 1 || (len(args) != 3 && len(args) != 4) {
				fmt.eprintln("Use -replay-cw <dir> [band]")
				os.exit(2)
			}
			if !replay_cw_directory(args[2], args[3] if len(args) == 4 else "") { os.exit(1) }
			return
		case "-survey-cw", "-capture-cw":
			if len(args) != 3 || i != 1 {
				fmt.eprintfln("Use %s priority, %s all, or %s <band> alone", a,a,a)
				os.exit(2)
			}
			if !run_cw_survey(args[2], a == "-capture-cw") { os.exit(1) }
			return
		case "-survey-80m-cw":
			survey_cw = true
		case "-survey-80m":
			survey_80m = true
		case "-selftest":
			run_self = true
		case "-screenshot":
			if i + 1 < len(args) {
				i += 1
				screenshot_out = args[i]
				fullscreen = false
				force_sim = true
			}
		case "-band":
			if i + 1 < len(args) {
				i += 1
				init_band = find_band_by_name(args[i])
			}
		case "-freq":
			if i + 1 < len(args) {
				i += 1
				if f, ok := strconv.parse_f64(args[i]); ok {
					init_freq = f * 1_000_000.0
				}
			}
		}
	}

	if survey_80m || survey_cw {
		if len(args) != 2 {
			fmt.eprintln("Use a single survey option. This mode requires live hardware.")
			os.exit(2)
		}
		ok := survey_cw_preset() if survey_cw else run_survey_80m()
		if !ok { os.exit(1) }
		return
	}

	if run_self {
		ok := run_dsp_selftest()
		if !ok {
			os.exit(1)
		}
		return
	}

	fmt.println("===========================================================================")
	fmt.println("  U.S. SIGNAL CORPS CW-285K — WWII 4K MORSE CODE RECEIVER")
	fmt.println("  SDRplay 6.000 MSPS 14-Bit IQ  |  f64 / complex128  |  Lisbon QTH IM58kr")
	fmt.println("===========================================================================")

	// Initialize shared state
	shared := new(App_Shared)
	defer free(shared)
	shared.cfg = default_receiver_config()
	shared.running = true
	shared.start_time = time.now()

	if force_sim {
		shared.cfg.source = .Simulator_HF
	}
	if init_band >= 0 {
		select_amateur_band(&shared.cfg, init_band)
	}
	if init_freq > 10_000.0 {
		tune_to_station(&shared.cfg, init_freq)
	}

	// Initialize SDL3 4K GPU Graphics & Baked TrueType WWII Font Engine
	gfx, gfx_ok := gfx_init(fullscreen)
	if !gfx_ok {
		fmt.eprintln("[Main] Could not initialize SDL3 display — exiting.")
		os.exit(1)
	}
	defer gfx_destroy(&gfx)

	// Fast offscreen 4K screenshot verification mode
	if len(screenshot_out) > 0 {
		eng := dsp_engine_create(shared, false, false)
		defer dsp_engine_destroy(eng)
		b := AMATEUR_CW_BANDS[shared.cfg.band_index]
		// Pre-populate realistic worldwide contacts (including official online registry enrichment on W1AW!)
		register_map_contact(&eng.decoder, "FM19", "W1AW",   b.cw_start_hz + 0.21 * (b.cw_end_hz - b.cw_start_hz), +6.5, false, "UNITED STATES")
		{
			w1aw_json := `{"hamdb":{"version":"1","callsign":{"call":"W1AW","grid":"FN31pr","lat":"41.71466","lon":"-72.72846","addr2":"NEWINGTON","state":"CT","country":"United States"},"messages":{"status":"OK"}}}`
			if r, ok := parse_hamdb_json(transmute([]u8)w1aw_json, "W1AW"); ok {
				morse_apply_online_lookup(&eng.decoder, r)
			}
		}
		register_map_contact(&eng.decoder, "GG87", "PY1AA",  b.cw_start_hz + 0.45 * (b.cw_end_hz - b.cw_start_hz), +7.5, true)
		register_map_contact(&eng.decoder, "KP20", "OH2B",   28_200_000.0, -4.4, false, "ESPOO FINLAND (IBP BCN)")
		register_map_contact(&eng.decoder, "IM12", "CS3B",   28_200_000.0, +11.2, false, "MADEIRA PT (IBP BCN)")
		register_map_contact(&eng.decoder, "KG43", "ZS6DN",  28_200_000.0, -7.8, false, "JOHANNESBURG ZA (IBP BCN)")
		register_map_contact(&eng.decoder, "JO62", "DL3KWR", b.cw_start_hz + 0.32 * (b.cw_end_hz - b.cw_start_hz), +8.1, true)
		// Tune straight to -9 dB sub-noise Tokyo JA1XYZ PM95 so live decoder decodes Tokyo too!
		shared.cfg.tune_freq_hz = b.cw_start_hz + 0.74 * (b.cw_end_hz - b.cw_start_hz)
		shared.cfg.enhance_mode = .ByEar_Regen
		ui_s := UI_State{fullscreen = false, map_expanded = start_bigmap}
		local_snap := new(DSP_Snapshot)
		defer free(local_snap)
		for blk in 0 ..< 2500 {
			cw_simulator_generate(&eng.sim, b, shared.cfg.center_freq_hz, eng.buf_240k[:2400])
			dsp_process_240k_block(eng, eng.buf_240k[:2400], &shared.cfg)
			// Push every single 34ms waterfall row so Morse dots/dashes & power gradients render full-resolution!
			sync.mutex_lock(&shared.snap_mutex)
			local_snap^ = shared.snap
			sync.mutex_unlock(&shared.snap_mutex)
			gfx_push_waterfall_row(&gfx, local_snap, &shared.cfg)
			// Stop right after 2200 blocks once a CW pulse is actively on screen for scope clarity
			if blk > 2200 && eng.decoder.key_down && eng.decoder.last_grid_len > 0 {
				break
			}
		}
		sync.mutex_lock(&shared.snap_mutex)
		local_snap^ = shared.snap
		sync.mutex_unlock(&shared.snap_mutex)
		// Animate paddle mid-DIT so we see the moving brass lever & phosphor contact spark!
		ui_s.paddle_anim.left_pos   = 0.92
		ui_s.paddle_anim.left_spark = 0.95
		ui_render_frame(&gfx, &ui_s, shared, &shared.cfg, local_snap, 0.016, 4.2)
		surf := sdl3.RenderReadPixels(gfx.renderer, nil)
		if surf != nil {
			cpath := strings.clone_to_cstring(screenshot_out)
			defer delete(cpath)
			ok_s := sdl3.SaveBMP(surf, cpath)
			sdl3.DestroySurface(surf)
			fmt.printfln("[Screenshot] Saved %s (ok=%v)", screenshot_out, ok_s)
		}
		return
	}

	// Start real-time f64/complex128 DSP, SDRplay 6 MSPS 14-bit driver & miniaudio 48 kHz engine
	engine := dsp_engine_create(shared, true)
	defer {
		sync.atomic_store_explicit(&shared.running, false, .Release)
		dsp_engine_destroy(engine)
	}
	local_cfg := shared.cfg
	dsp_engine_start(engine)

	// Local copies for lock-free 60 FPS GUI rendering
	ui := UI_State {
		fullscreen   = fullscreen,
		map_expanded = start_bigmap,
	}
	local_snap := new(DSP_Snapshot)
	defer free(local_snap)

	last_frame := time.now()

	for shared.running {
		free_all(context.temp_allocator)
		now := time.now()
		dt := clamp(time.duration_seconds(time.since(last_frame)), 0.001, 0.05)
		last_frame = now
		anim_t := elapsed_seconds(shared)

		// Pull latest config in case DSP thread updated source (e.g. SDR fallback to Simulator)
		sync.mutex_lock(&shared.cfg_mutex)
		local_cfg.source = shared.cfg.source
		sync.mutex_unlock(&shared.cfg_mutex)

		// Snapshot latest DSP telemetry (fast memcpy under brief lock)
		sync.mutex_lock(&shared.snap_mutex)
		local_snap^ = shared.snap
		sync.mutex_unlock(&shared.snap_mutex)

		// Handle mouse, wheel, keyboard shortcuts
		ev_dirty, keep_going := ui_handle_events(&gfx, &ui, shared, &local_cfg, local_snap)
		if !keep_going {
			sync.atomic_store_explicit(&shared.running, false, .Release)
			break
		}

		// Render full 3840 x 2160 WWII Signal Corps frame & handle GUI clicks
		gui_dirty := ui_render_frame(&gfx, &ui, shared, &local_cfg, local_snap, dt, anim_t)

		if ev_dirty || gui_dirty {
			sync.mutex_lock(&shared.cfg_mutex)
			shared.cfg = local_cfg
			shared.cfg_version += 1
			sync.mutex_unlock(&shared.cfg_mutex)
			// Clear local one-shots after publishing
			local_cfg.clear_integration = false
			local_cfg.clear_decoder = false
			local_cfg.clear_map = false
		}
	}

	fmt.println("[Main] Shutting down SDRplay, Ultra-9 DSP workers, and miniaudio cleanly...")
}
