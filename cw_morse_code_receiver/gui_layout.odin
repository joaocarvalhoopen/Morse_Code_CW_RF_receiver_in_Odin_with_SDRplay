package main

import "core:fmt"
import "core:math"
import "core:sync"
import "core:time"

import "vendor:sdl3"

// ============================================================================
// 4K (3840 x 2160) WWII SIGNAL CORPS FULL-SCREEN CONTROL DECK LAYOUT & INPUT
// ============================================================================

Drag_Target :: enum {
	None = 0,
	VFO_Dial,
	Knob_Volume,
	Knob_Pitch,
	Knob_RFGain,
	Knob_Blend,
	Spectrum_Pan,
	Decoder_Text,
}

UI_State :: struct {
	mouse_x:          f32,
	mouse_y:          f32,
	mouse_down:       bool,
	clicked:          bool,
	click_x:          f32,
	click_y:          f32,
	wheel_y:          f32,
	fullscreen:       bool,

	drag_target:      Drag_Target,
	decoder_view:     Decoder_Text_View,
	drag_last_angle:  f64,
	drag_last_x:      f32,
	drag_last_y:      f32,
	vfo_angle:        f64,
	paddle_anim:      Paddle_Anim_State,

	// Hitboxes captured each frame for specialized interactive zones
	spec_rect:        sdl3.FRect,
	ruler_rect:       sdl3.FRect,
	wf_rect:          sdl3.FRect,
	vfo_cx:           f32,
	vfo_cy:           f32,
	vfo_r:            f32,
	dit_paddle_rect:  sdl3.FRect,
	dah_paddle_rect:  sdl3.FRect,
	knob_vol_pos:     [3]f32, // cx, cy, r
	knob_pitch_pos:   [3]f32,
	knob_gain_pos:    [3]f32,
	knob_blend_pos:      [3]f32,
	map_expanded:        bool,
	contact_scroll:      int,
	contact_rects:       [MAX_MAP_CONTACTS]sdl3.FRect,
	contact_row_indices: [MAX_MAP_CONTACTS]int,
	clear_map_rect:      sdl3.FRect,
	expand_map_rect:     sdl3.FRect,
	online_reg_rect:     sdl3.FRect,
	contact_log_rect:    sdl3.FRect,
	log_prev_rect:       sdl3.FRect,
	log_next_rect:       sdl3.FRect,
}

pt_in_rect :: proc(x, y: f32, r: sdl3.FRect) -> bool {
	return r.w > 0 && r.h > 0 && x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h
}

pt_in_circle :: proc(x, y, cx, cy, r: f32) -> bool {
	dx := x - cx
	dy := y - cy
	return dx * dx + dy * dy <= r * r
}

ui_button :: proc(
	g: ^Gfx_Ctx,
	ui: ^UI_State,
	x, y, w, h: f32,
	label: string,
	active: bool,
	fid: Font_Size_Id = .SM,
	accent: RGBA = COL_PHOSPHOR,
) -> bool {
	r := sdl3.FRect{x, y, w, h}
	hov := pt_in_rect(ui.mouse_x, ui.mouse_y, r)
	draw_wwii_button(g, x, y, w, h, label, active, hov, fid, accent)
	return ui.clicked && pt_in_rect(ui.click_x, ui.click_y, r)
}

// Search Left or Right for next CW station (including deep-integrated sub-noise-floor signals!)
seek_cw_station :: proc(cfg: ^Receiver_Config, snap: ^DSP_Snapshot, dir: int) -> bool {
	if snap.station_count == 0 {
		return false
	}
	cur := cfg.tune_freq_hz
	margin :: 55.0

	if dir > 0 {
		// Seek right: lowest frequency > cur + margin; wrap to first station if at top
		for i in 0 ..< snap.station_count {
			if snap.stations[i].freq_hz > cur + margin {
				set_tune_freq(cfg, snap.stations[i].freq_hz)
				return true
			}
		}
		set_tune_freq(cfg, snap.stations[0].freq_hz)
		return true
	} else {
		// Seek left: highest frequency < cur - margin; wrap to last station if at bottom
		for i := snap.station_count - 1; i >= 0; i -= 1 {
			if snap.stations[i].freq_hz < cur - margin {
				set_tune_freq(cfg, snap.stations[i].freq_hz)
				return true
			}
		}
		set_tune_freq(cfg, snap.stations[snap.station_count - 1].freq_hz)
		return true
	}
}

// Process SDL3 events and map to UI_State + keyboard shortcuts
ui_handle_events :: proc(
	g: ^Gfx_Ctx,
	ui: ^UI_State,
	shared: ^App_Shared,
	cfg: ^Receiver_Config,
	snap: ^DSP_Snapshot,
) -> (cfg_dirty: bool, keep_running: bool) {
	ui.clicked = false
	ui.wheel_y = 0.0
	keep_running = true

	view := &ui.decoder_view
	ev: sdl3.Event
	for sdl3.PollEvent(&ev) {
		sdl3.ConvertEventToRenderCoordinates(g.renderer, &ev)

		#partial switch ev.type {
		case .QUIT, .WINDOW_CLOSE_REQUESTED:
			keep_running = false

		case .WINDOW_FOCUS_LOST:
			ui.mouse_down = false
			ui.drag_target = .None

		case .KEY_DOWN:
			k := ev.key.key
			mods := ev.key.mod
			has_shift := (.LSHIFT in mods) || (.RSHIFT in mods)
			has_ctrl  := (.LCTRL  in mods) || (.RCTRL  in mods)

			switch k {
			case sdl3.K_A:
				if has_ctrl && view.count > 0 {
					if ui.drag_target == .Decoder_Text { ui.drag_target = .None }
					view.anchor, view.caret = 0, view.count
					view.notice_until = 0
				}
			case sdl3.K_C, sdl3.K_INSERT:
				if has_ctrl && view.anchor != view.caret {
					if ui.drag_target == .Decoder_Text { ui.drag_target = .None }
					decoder_copy(view)
				}
			case sdl3.K_ESCAPE:
				if decoder_view_held(view) || ui.drag_target == .Decoder_Text {
					ui.drag_target = .None
					decoder_view_resume(view)
				} else if ui.map_expanded {
					ui.map_expanded = false
					ui.contact_scroll = 0
				}
			case sdl3.K_W:
				ui.map_expanded = !ui.map_expanded
				ui.contact_scroll = 0
			case sdl3.K_F11:
				ui.fullscreen = !ui.fullscreen
				sdl3.SetWindowFullscreen(g.window, ui.fullscreen)
			case sdl3.K_LEFT:
				step := 1.0 if has_ctrl else (TUNING_STEP_PRESETS[cfg.step_index] * (10.0 if has_shift else 1.0))
				set_tune_freq(cfg, cfg.tune_freq_hz - step)
				ui.vfo_angle -= 0.14
				cfg_dirty = true
			case sdl3.K_RIGHT:
				step := 1.0 if has_ctrl else (TUNING_STEP_PRESETS[cfg.step_index] * (10.0 if has_shift else 1.0))
				set_tune_freq(cfg, cfg.tune_freq_hz + step)
				ui.vfo_angle += 0.14
				cfg_dirty = true
			case sdl3.K_LEFTBRACKET, sdl3.K_PAGEUP:
				if seek_cw_station(cfg, snap, -1) {
					cfg_dirty = true
				}
			case sdl3.K_RIGHTBRACKET, sdl3.K_PAGEDOWN:
				if seek_cw_station(cfg, snap, +1) {
					cfg_dirty = true
				}
			case sdl3.K_Z:
				// Zero-beat snap using multi-core coherent lock-in offset!
				if snap.carrier_locked && snap.tune_freq_hz == cfg.tune_freq_hz {
					set_tune_freq(cfg, cfg.tune_freq_hz + snap.zero_beat_err_hz)
					cfg_dirty = true
				}
			case sdl3.K_E:
				cfg.enhance_mode = Enhance_Mode((int(cfg.enhance_mode) + 1) % 3)
				cfg_dirty = true
			case sdl3.K_M:
				cfg.mute = !cfg.mute
				cfg_dirty = true
			case sdl3.K_PLUS, sdl3.K_EQUALS:
				cfg.volume = clamp(cfg.volume + 0.1, 0.0, 2.0)
				cfg_dirty = true
			case sdl3.K_MINUS:
				cfg.volume = clamp(cfg.volume - 0.1, 0.0, 2.0)
				cfg_dirty = true
			case sdl3.K_SPACE:
				sync.atomic_store_explicit(&shared.manual_dit_down, true, .Relaxed)
			}

		case .KEY_UP:
			if ev.key.key == sdl3.K_SPACE {
				sync.atomic_store_explicit(&shared.manual_dit_down, false, .Relaxed)
			}

		case .MOUSE_MOTION:
			ui.mouse_x = ev.motion.x
			ui.mouse_y = ev.motion.y

			if ui.mouse_down && ui.drag_target != .None {
				dy := f64(ui.drag_last_y - ui.mouse_y)
				switch ui.drag_target {
				case .None:
				case .Decoder_Text:
					view.caret = decoder_view_hit(view, ui.mouse_x, ui.mouse_y)
				case .VFO_Dial:
					ang := math.atan2(f64(ui.mouse_y - ui.vfo_cy), f64(ui.mouse_x - ui.vfo_cx))
					da := ang - ui.drag_last_angle
					for da >  math.PI { da -= 2.0 * math.PI }
					for da < -math.PI { da += 2.0 * math.PI }
					ui.drag_last_angle = ang
					ui.vfo_angle += da
					// One full turn of the WWII vernier dial = 40 * current step!
					step := TUNING_STEP_PRESETS[cfg.step_index]
					delta_hz := (da / (2.0 * math.PI)) * (step * 40.0)
					set_tune_freq(cfg, cfg.tune_freq_hz + delta_hz)
					cfg_dirty = true
				case .Knob_Volume:
					cfg.volume = clamp(cfg.volume + dy * 0.008, 0.0, 2.0)
					cfg_dirty = true
				case .Knob_Pitch:
					cfg.cw_pitch_hz = clamp(cfg.cw_pitch_hz + dy * 3.0, 350.0, 1100.0)
					cfg_dirty = true
				case .Knob_RFGain:
					cfg.sdr_rf_gr_db = clamp(cfg.sdr_rf_gr_db - i32(math.round(dy * 0.25)), 0, 59)
					cfg_dirty = true
				case .Knob_Blend:
					cfg.regen_blend = clamp(cfg.regen_blend + dy * 0.005, 0.0, 1.0)
					cfg_dirty = true
				case .Spectrum_Pan:
					// Smooth click-drag tuning directly along the spectrum/waterfall!
					v0, v1 := snap.view_start_hz, snap.view_end_hz
					if v1 > v0 + 100.0 && ui.spec_rect.w > 10.0 {
						u := clamp(f64(ui.mouse_x - ui.spec_rect.x) / f64(ui.spec_rect.w), 0.0, 1.0)
						set_tune_freq(cfg, v0 + u * (v1 - v0))
						cfg_dirty = true
					}
				}
				ui.drag_last_x = ui.mouse_x
				ui.drag_last_y = ui.mouse_y
			}

		case .MOUSE_BUTTON_DOWN:
			if ev.button.button == sdl3.BUTTON_LEFT {
				ui.mouse_down = true
				ui.clicked    = true
				ui.click_x    = ev.button.x
				ui.click_y    = ev.button.y
				ui.mouse_x    = ev.button.x
				ui.mouse_y    = ev.button.y
				ui.drag_last_x = ev.button.x
				ui.drag_last_y = ev.button.y

				if decoder_view_contains(view, ui.click_x, ui.click_y) {
					ui.clicked = false
					view.notice_until = 0
					if ev.button.clicks == 2 {
						decoder_select_word(view, decoder_view_hit(view, ui.click_x, ui.click_y, true))
					} else {
						view.anchor = decoder_view_hit(view, ui.click_x, ui.click_y)
						view.caret = view.anchor
						ui.drag_target = .Decoder_Text
					}
				} else if !ui.map_expanded {
					if pt_in_circle(ui.click_x, ui.click_y, ui.vfo_cx, ui.vfo_cy, ui.vfo_r + 12) {
						ui.drag_target = .VFO_Dial
						ui.drag_last_angle = math.atan2(f64(ui.click_y - ui.vfo_cy), f64(ui.click_x - ui.vfo_cx))
					} else if pt_in_circle(ui.click_x, ui.click_y, ui.knob_vol_pos[0], ui.knob_vol_pos[1], ui.knob_vol_pos[2] + 12) {
						ui.drag_target = .Knob_Volume
					} else if pt_in_circle(ui.click_x, ui.click_y, ui.knob_pitch_pos[0], ui.knob_pitch_pos[1], ui.knob_pitch_pos[2] + 12) {
						ui.drag_target = .Knob_Pitch
					} else if pt_in_circle(ui.click_x, ui.click_y, ui.knob_gain_pos[0], ui.knob_gain_pos[1], ui.knob_gain_pos[2] + 12) {
						ui.drag_target = .Knob_RFGain
					} else if pt_in_circle(ui.click_x, ui.click_y, ui.knob_blend_pos[0], ui.knob_blend_pos[1], ui.knob_blend_pos[2] + 12) {
						ui.drag_target = .Knob_Blend
					} else if pt_in_rect(ui.click_x, ui.click_y, ui.dit_paddle_rect) {
						sync.atomic_store_explicit(&shared.manual_dit_down, true, .Relaxed)
					} else if pt_in_rect(ui.click_x, ui.click_y, ui.dah_paddle_rect) {
						sync.atomic_store_explicit(&shared.manual_dah_down, true, .Relaxed)
					} else if pt_in_rect(ui.click_x, ui.click_y, ui.spec_rect) || pt_in_rect(ui.click_x, ui.click_y, ui.wf_rect) {
						ui.drag_target = .Spectrum_Pan
						v0, v1 := snap.view_start_hz, snap.view_end_hz
						if v1 <= v0 + 100.0 {
							v0, v1 = get_band_view_range(cfg)
						}
						u := clamp(f64(ui.click_x - ui.spec_rect.x) / f64(max(ui.spec_rect.w, 1.0)), 0.0, 1.0)
						target_f := v0 + u * (v1 - v0)

						// Smart Snap to nearest detected CW carrier (or sub-noise integrated station!) within +/-240 Hz
						if cfg.snap_to_peak {
							best_d := 240.0
							best_f := target_f
							for i in 0 ..< snap.station_count {
								d := math.abs(snap.stations[i].freq_hz - target_f)
								if d < best_d {
									best_d = d
									best_f = snap.stations[i].freq_hz
								}
							}
							target_f = best_f
						}
						set_tune_freq(cfg, target_f)
						cfg_dirty = true
					}
				}
			}

		case .MOUSE_BUTTON_UP:
			if ev.button.button == sdl3.BUTTON_LEFT {
				if ui.drag_target == .Decoder_Text {
					view.caret = decoder_view_hit(view, ev.button.x, ev.button.y)
				}
				ui.mouse_down = false
				ui.drag_target = .None
				sync.atomic_store_explicit(&shared.manual_dit_down, false, .Relaxed)
				sync.atomic_store_explicit(&shared.manual_dah_down, false, .Relaxed)
			}

		case .MOUSE_WHEEL:
			wy := f64(ev.wheel.y)
			if math.abs(wy) > 0.01 {
				if decoder_view_contains(view, ui.mouse_x, ui.mouse_y) {
					view.scroll = clamp(view.scroll + int(math.round(wy)), 0, max(0,view.rows-view.visible))
					if ui.drag_target == .Decoder_Text {
						view.caret = decoder_view_hit(view, ui.mouse_x, ui.mouse_y)
					}
				} else if pt_in_rect(ui.mouse_x, ui.mouse_y, ui.contact_log_rect) {
					// Scroll the Contacts Log (up = newer, down = older)
					step_s := -int(math.round(wy)) * (2 if ui.map_expanded else 1)
					ui.contact_scroll = clamp(ui.contact_scroll + step_s, 0, max(snap.contact_count - 1, 0))
				} else if !ui.map_expanded {
					if pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_vol_pos[0], ui.knob_vol_pos[1], ui.knob_vol_pos[2] + 16) {
						cfg.volume = clamp(cfg.volume + wy * 0.06, 0.0, 2.0)
						cfg_dirty = true
					} else if pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_pitch_pos[0], ui.knob_pitch_pos[1], ui.knob_pitch_pos[2] + 16) {
						cfg.cw_pitch_hz = clamp(cfg.cw_pitch_hz + wy * 15.0, 350.0, 1100.0)
						cfg_dirty = true
					} else if pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_gain_pos[0], ui.knob_gain_pos[1], ui.knob_gain_pos[2] + 16) {
						cfg.sdr_rf_gr_db = clamp(cfg.sdr_rf_gr_db - i32(math.round(wy * 2.0)), 0, 59)
						cfg_dirty = true
					} else if pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_blend_pos[0], ui.knob_blend_pos[1], ui.knob_blend_pos[2] + 16) {
						cfg.regen_blend = clamp(cfg.regen_blend + wy * 0.05, 0.0, 1.0)
						cfg_dirty = true
					} else {
						// Scroll wheel over spectrum, waterfall, or VFO finely tunes right/left!
						step := TUNING_STEP_PRESETS[cfg.step_index]
						set_tune_freq(cfg, cfg.tune_freq_hz + wy * step)
						ui.vfo_angle += wy * 0.16
						cfg_dirty = true
					}
				}
			}
		}
	}

	return cfg_dirty, keep_running
}

// ============================================================================
// MASTER 3840 x 2160 WWII SIGNAL CORPS FRAME RENDERER
// ============================================================================

ui_render_frame :: proc(
	g: ^Gfx_Ctx,
	ui: ^UI_State,
	shared: ^App_Shared,
	cfg: ^Receiver_Config,
	snap: ^DSP_Snapshot,
	dt: f64,
	anim_t: f64,
) -> (cfg_dirty: bool) {
	// Update waterfall GPU texture & double-paddle spring physics
	gfx_push_waterfall_row(g, snap, cfg)
	paddle_anim_update(&ui.paddle_anim, snap, shared.manual_dit_down, shared.manual_dah_down, dt)

	// Clear steel chassis background
	sdl3.SetRenderDrawColor(g.renderer, COL_CHASSIS_DARK.r, COL_CHASSIS_DARK.g, COL_CHASSIS_DARK.b, 255)
	sdl3.RenderClear(g.renderer)

	// =========================================================================
	// 1. TOP NAMEPLATE, ALL WORLD/PORTUGAL CW BAND SELECTOR & SDRPLAY BAR
	//    y = 8..112, w = 3840
	// =========================================================================
	draw_wwii_panel(g, 16, 8, 3808, 104)

	// Engraved WWII US Signal Corps Brass Nameplate (left)
	draw_fill_rect(g, 42, 18, 860, 84, RGBA{11, 20, 13, 245})
	draw_rect(g, 42, 18, 860, 84, COL_BRASS_OLIVE, 2.0)
	draw_text(g, .LG, 58, 22, "U.S. SIGNAL CORPS  //  CW-285K", COL_PHOSPHOR_HI, true)
	draw_text(g, .XS, 58, 64, "WWII EPOCH CW RECEIVER  |  F64/C128 DSP  |  QTH LISBON, PT (IM58KR)", COL_BRASS_BRIGHT)

	// World & Portuguese Amateur Radio CW Band Matrix (17 bands in 2 neat rows!)
	bx0 :: f32(920)
	bw  :: f32(158)
	bh  :: f32(38)
	for i in 0 ..< NUM_AMATEUR_BANDS {
		row := 0 if i < 9 else 1
		col := i if i < 9 else (i - 9)
		bx := bx0 + f32(col) * (bw + 7)
		by := f32(18 + row * 44)
		b := AMATEUR_CW_BANDS[i]
		acc := COL_GOLD_SIGNAL if b.is_pt_special else COL_PHOSPHOR
		if ui_button(g, ui, bx, by, bw, bh, b.name, cfg.band_index == i, .SM, acc) {
			select_amateur_band(cfg, i)
			cfg_dirty = true
		}
	}

	// Right Top Strip: Live SDRplay 6 MSPS 14-Bit Hardware Controls & Source Toggle
	sx0 :: f32(2420)
	is_live := cfg.source == .SDRplay_Live && snap.sdr_connected
	src_lbl := "LIVE SDRPLAY 6MSPS 14b" if is_live else "HF CW BAND SIMULATOR"
	if ui_button(g, ui, sx0, 18, 304, 38, src_lbl, is_live, .SM, COL_PHOSPHOR if is_live else COL_AMBER_GREEN) {
		cfg.source = .Simulator_HF if cfg.source == .SDRplay_Live else .SDRplay_Live
		cfg_dirty = true
	}

	// Antenna A/B/C, Hardware IF Filter BW (blocks QRM!), HDR, RF Notch, HW AGC, LNA, Fullscreen F11
	ant_names := [SDR_Antenna]string{.Ant_A = "ANT A", .Ant_B = "ANT B", .Ant_C = "ANT C"}
	ant_lbl := ant_names[cfg.sdr_antenna]
	if ui_button(g, ui, sx0 + 312, 18, 92, 38, ant_lbl, is_live, .XS) {
		cfg.sdr_antenna = SDR_Antenna((int(cfg.sdr_antenna) + 1) % 3)
		cfg_dirty = true
	}
	if_bw_names := [5]string{"IF 200k", "IF 300k", "IF 600k", "IF 1.5M", "IF 5.0M"}
	if_lbl := if_bw_names[clamp(cfg.sdr_if_bw_idx, 0, 4)]
	if ui_button(g, ui, sx0 + 412, 18, 114, 38, if_lbl, is_live && cfg.sdr_if_bw_idx <= 2, .XS, COL_PHOSPHOR) {
		cfg.sdr_if_bw_idx = (cfg.sdr_if_bw_idx + 1) % 5
		set_tune_freq(cfg, cfg.tune_freq_hz)
		cfg_dirty = true
	}
	if ui_button(g, ui, sx0 + 534, 18, 76, 38, "HDR", cfg.sdr_hdr_enable, .XS, COL_AMBER_GREEN) {
		cfg.sdr_hdr_enable = !cfg.sdr_hdr_enable
		cfg_dirty = true
	}
	if ui_button(g, ui, sx0 + 618, 18, 108, 38, "RF NTCH", cfg.sdr_rf_notch, .XS) {
		cfg.sdr_rf_notch = !cfg.sdr_rf_notch
		cfg_dirty = true
	}
	if ui_button(g, ui, sx0 + 734, 18, 108, 38, "HW AGC", cfg.sdr_agc_enable, .XS) {
		cfg.sdr_agc_enable = !cfg.sdr_agc_enable
		cfg_dirty = true
	}
	if ui_button(g, ui, sx0 + 850, 18, 102, 38, fmt.tprintf("LNA %d", cfg.sdr_lna_state), cfg.sdr_lna_state == 0, .XS, COL_PHOSPHOR) {
		cfg.sdr_lna_state = (cfg.sdr_lna_state + 1) % 10
		cfg_dirty = true
	}
	if ui_button(g, ui, sx0 + 960, 18, 146, 38, "F11 FULLSCR", ui.fullscreen, .XS) {
		ui.fullscreen = !ui.fullscreen
		sdl3.SetWindowFullscreen(g.window, ui.fullscreen)
	}

	// Hardware Status Telemetry & Pilot Lamps (row 2 right)
	draw_pilot_lamp(g, sx0 + 18, 80, 9.0, is_live, COL_PHOSPHOR)
	draw_pilot_lamp(g, sx0 + 52, 80, 9.0, snap.sdr_overload, COL_ALERT_RED)

	hw_info: string
	hw_col := COL_TEXT_STENCIL
	if is_live {
		dname := string(snap.sdr_device_name[:snap.sdr_device_len])
		if snap.sdr_dropped > 0 || snap.sdr_usb_gaps > 0 {
			hw_info = fmt.tprintf("SDR: %s | %.3f MSPS 14b | GAIN:%.0fdB FLR:%.0fdBm | DROP:%d GAP:%d",
				dname, snap.sdr_samples_sec * 1e-6, snap.sdr_curr_gain_db, snap.band_noise_dbm,
				snap.sdr_dropped, snap.sdr_usb_gaps)
			hw_col = COL_ALERT_RED
		} else {
			hw_info = fmt.tprintf("SDR: %s | %.3f MSPS 14b | GAIN:%.0fdB FLR:%.0fdBm | %d-CORE",
				dname, snap.sdr_samples_sec * 1e-6, snap.sdr_curr_gain_db, snap.band_noise_dbm, snap.cpu_worker_count)
		}
	} else {
		hw_info = fmt.tprintf("SOURCE: HF CW SIM (10 DX STNS INCL -17dB) | FLR:%.0fdBm | %d-CORE | LOAD %.1f%%",
			snap.band_noise_dbm, snap.cpu_worker_count, snap.dsp_load_pct)
	}
	draw_text(g, .XS, sx0 + 78, 70, hw_info, hw_col)

	// Live UTC Clock for Greyline DXing
	now_utc := time.now()
	h_u, m_u, s_u := time.clock_from_time(now_utc)
	draw_text_right(g, .SM, 3792, 66, fmt.tprintf("%02d:%02d:%02d UTC", h_u, m_u, s_u), COL_PHOSPHOR_HI, true)

	// =========================================================================
	// EXPANDED BIG WORLD MAP & COMPLETE ALL-CONTACTS LOG VIEW (W key / Button)
	// =========================================================================
	if ui.map_expanded {
		overlay_r := sdl3.FRect{16, 120, 3808, 2024}
		render_expanded_world_map_overlay(
			g, snap, cfg, overlay_r, anim_t, ui,
			ui.contact_scroll,
			ui.contact_rects[:], ui.contact_row_indices[:],
			&ui.clear_map_rect, &ui.expand_map_rect, &ui.online_reg_rect,
			&ui.contact_log_rect, &ui.log_prev_rect, &ui.log_next_rect,
			ui.mouse_x, ui.mouse_y,
		)
	} else {
	// =========================================================================
	// 2. UPPER LEFT/CENTER BAY: FULL CW BAND SPECTRUM + ALIGNED WATERFALL
	//    x = 16..2536, y = 120..1186
	// =========================================================================
	draw_wwii_panel(g, 16, 120, 2520, 1066)
	band := AMATEUR_CW_BANDS[clamp(cfg.band_index, 0, NUM_AMATEUR_BANDS - 1)]

	// Top CRT Control Ribbon (y = 132..176)
	draw_text(g, .MD, 42, 136, band.full_name, COL_PHOSPHOR_HI, true)
	draw_text(g, .XS, 42, 164, band.pt_notes, COL_BRASS_BRIGHT)

	// Span selector buttons
	span_labels := [Span_Mode]string {
		.Full_CW_Band = "ALL CW",
		.Span_40kHz   = "40k",
		.Span_20kHz   = "20k",
		.Span_5kHz    = "5k",
		.Span_2kHz    = "2k",
	}
	rx := f32(795)
	draw_text(g, .XS, rx, 144, "SPAN:", COL_TEXT_MUTED)
	rx += 58
	for sm in Span_Mode {
		w_b: f32 = 82 if sm == .Full_CW_Band else 52
		if ui_button(g, ui, rx, 134, w_b, 36, span_labels[sm], cfg.span_mode == sm, .XS) {
			cfg.span_mode = sm
			cfg_dirty = true
		}
		rx += w_b + 4
	}

	// Sub-Noise Deep Integration Window selector (0.5s .. 60s!)
	rx += 12
	draw_text(g, .XS, rx, 144, "DEEP INT:", COL_AMBER_GREEN)
	rx += 92
	for iw in Integration_Window {
		w_i: f32 = 54
		if ui_button(g, ui, rx, 134, w_i, 36, INTEGRATION_LABELS[iw], cfg.int_window == iw, .XS, COL_AMBER_GREEN) {
			cfg.int_window = iw
			cfg_dirty = true
		}
		rx += w_i + 4
	}
	if ui_button(g, ui, rx + 4, 134, 54, 36, "RST", false, .XS) {
		cfg.clear_integration = true
		cfg_dirty = true
	}

	// Palette, Snap, Spur Reject, RFI Comb Cleaner & Auto Y-Scale buttons on right of CRT ribbon
	rx += 66
	pal_names := [Waterfall_Palette]string{
		.P1_Green      = "P1 PWR",
		.P7_AmberGreen = "P7 AMB",
		.Tactical_Gold = "GOLD",
		.SNR_HeatGreen = "Z-HEAT",
	}
	pal_lbl := pal_names[cfg.waterfall_palette]
	if ui_button(g, ui, rx, 134, 86, 36, pal_lbl, true, .XS) {
		cfg.waterfall_palette = Waterfall_Palette((int(cfg.waterfall_palette) + 1) % 4)
		cfg_dirty = true
	}
	if ui_button(g, ui, rx + 92, 134, 92, 36, "SNAP PK", cfg.snap_to_peak, .XS) {
		cfg.snap_to_peak = !cfg.snap_to_peak
		cfg_dirty = true
	}
	if ui_button(g, ui, rx + 190, 134, 102, 36, "SPUR REJ", cfg.spur_reject, .XS, COL_AMBER_GREEN) {
		cfg.spur_reject = !cfg.spur_reject
		cfg_dirty = true
	}
	if ui_button(g, ui, rx + 298, 134, 94, 36, "RFI CLN", cfg.rfi_comb_clean, .XS, COL_GOLD_SIGNAL) {
		cfg.rfi_comb_clean = !cfg.rfi_comb_clean
		cfg_dirty = true
	}
	if ui_button(g, ui, rx + 398, 134, 88, 36, "AUTO Y", cfg.spec_auto_scale, .XS, COL_PHOSPHOR) {
		cfg.spec_auto_scale = !cfg.spec_auto_scale
		cfg_dirty = true
	}
	draw_text_right(g, .XS, 2514, 144,
		fmt.tprintf("INT +%.1fdB", snap.int_gain_db), COL_AMBER_GREEN)

	// Spectrum, Frequency Ruler, and Waterfall CRT rectangles
	ui.spec_rect  = sdl3.FRect{36, 186, 2480, 464}
	ui.ruler_rect = sdl3.FRect{36, 652, 2480, 40}
	ui.wf_rect    = sdl3.FRect{36, 694, 2480, 476}

	render_spectrum_and_waterfall(g, snap, cfg, ui.spec_rect, ui.ruler_rect, ui.wf_rect, ui.mouse_x, ui.mouse_y)

	// =========================================================================
	// 3. UPPER RIGHT BAY: MAIN FREQUENCY DRUM, SEEK/TUNE, VFO, S-METER & PADDLE
	//    x = 2550..3824, y = 120..1186
	// =========================================================================
	// 3A: Frequency Drum + Seek Left/Right + Tune Left/Right + Step Bar (y = 120..428)
	draw_wwii_panel(g, 2550, 120, 1274, 308, "MASTER TUNING & STATION SEEK CONSOLE")

	// Glowing WWII Frequency Drum CRT
	freq_r := sdl3.FRect{2572, 162, 1230, 118}
	draw_crt_screen(g, freq_r.x, freq_r.y, freq_r.w, freq_r.h)

	// Format exact 1 Hz resolution frequency nicely: e.g. "07.018.000 MHz"
	f_hz_int := i64(math.round(cfg.tune_freq_hz))
	mhz := f_hz_int / 1_000_000
	khz := (f_hz_int / 1_000) % 1_000
	hz  := f_hz_int % 1_000
	freq_str := fmt.tprintf("%02d.%03d.%03d", mhz, khz, hz)
	draw_text(g, .FREQ, freq_r.x + 28, freq_r.y + 12, freq_str, COL_PHOSPHOR_HI, true)
	draw_text(g, .LG, freq_r.x + 565, freq_r.y + 54, "MHz", COL_PHOSPHOR)

	// Right side of frequency drum: CW-U/CW-L, Pitch, Narrowband Status
	sb_lbl := "CW-U (USB)" if cfg.sideband == .CW_U else "CW-L (LSB)"
	if ui_button(g, ui, freq_r.x + 680, freq_r.y + 16, 166, 40, sb_lbl, true, .SM) {
		cfg.sideband = .CW_L if cfg.sideband == .CW_U else .CW_U
		cfg_dirty = true
	}
	draw_text(g, .SM, freq_r.x + 682, freq_r.y + 72,
		fmt.tprintf("BFO PITCH: %.0f Hz   |   BW: %.0f Hz", cfg.cw_pitch_hz, cfg.filter_bw_hz), COL_BRASS_BRIGHT)

	// Big Key-Down & Lock Status Pilot Lamps inside Frequency Drum
	draw_pilot_lamp(g, freq_r.x + 1090, freq_r.y + 36, 12.0, snap.carrier_locked, COL_PHOSPHOR)
	draw_text(g, .XS, freq_r.x + 1114, freq_r.y + 27, "LOCK", COL_PHOSPHOR_HI if snap.carrier_locked else COL_TEXT_MUTED)
	draw_pilot_lamp(g, freq_r.x + 1090, freq_r.y + 82, 12.0, snap.key_down, COL_AMBER_GREEN)
	draw_text(g, .XS, freq_r.x + 1114, freq_r.y + 73, "CW KEY", COL_AMBER_GREEN if snap.key_down else COL_TEXT_MUTED)

	// Dedicated TUNE LEFT / RIGHT & SEARCH STATION LEFT / RIGHT Buttons! (y = 294..352)
	tb_y :: f32(294)
	tb_h :: f32(58)
	if ui_button(g, ui, 2572, tb_y, 260, tb_h, "<< SEEK STN LEFT", false, .MD, COL_AMBER_GREEN) {
		if seek_cw_station(cfg, snap, -1) { cfg_dirty = true }
	}
	if ui_button(g, ui, 2844, tb_y, 224, tb_h, "< TUNE LEFT", false, .MD) {
		set_tune_freq(cfg, cfg.tune_freq_hz - TUNING_STEP_PRESETS[cfg.step_index])
		ui.vfo_angle -= 0.18
		cfg_dirty = true
	}
	if ui_button(g, ui, 3080, tb_y, 214, tb_h, "ZERO-BEAT", snap.carrier_locked, .MD, COL_GOLD_SIGNAL) {
		if snap.carrier_locked && snap.tune_freq_hz == cfg.tune_freq_hz {
			set_tune_freq(cfg, cfg.tune_freq_hz + snap.zero_beat_err_hz)
			cfg_dirty = true
		}
	}
	if ui_button(g, ui, 3306, tb_y, 224, tb_h, "TUNE RIGHT >", false, .MD) {
		set_tune_freq(cfg, cfg.tune_freq_hz + TUNING_STEP_PRESETS[cfg.step_index])
		ui.vfo_angle += 0.18
		cfg_dirty = true
	}
	if ui_button(g, ui, 3542, tb_y, 260, tb_h, "SEEK STN RIGHT >>", false, .MD, COL_AMBER_GREEN) {
		if seek_cw_station(cfg, snap, +1) { cfg_dirty = true }
	}

	// Narrowband Tuning Step Selector Strip (1 Hz .. 5 kHz) (y = 364..408)
	draw_text(g, .SM, 2576, 374, "STEP:", COL_TEXT_MUTED)
	step_labels := [8]string{"1 Hz", "10 Hz", "25 Hz", "50 Hz", "100 Hz", "500 Hz", "1 kHz", "5 kHz"}
	sx_step := f32(2656)
	for i in 0 ..< 8 {
		sw: f32 = 134
		if ui_button(g, ui, sx_step, 366, sw, 42, step_labels[i], cfg.step_index == i, .SM) {
			cfg.step_index = i
			cfg_dirty = true
		}
		sx_step += sw + 10
	}

	// 3B: Rotary VFO Vernier Dial + Analog S-Meter + 4 WWII Knobs (y = 438..786)
	draw_wwii_panel(g, 2550, 438, 1274, 348, "VERNIER VFO DIAL, S-METER & AUDIO/RF CONTROLS")

	ui.vfo_cx = 2735.0
	ui.vfo_cy = 626.0
	ui.vfo_r  = 130.0
	vfo_hov := pt_in_circle(ui.mouse_x, ui.mouse_y, ui.vfo_cx, ui.vfo_cy, ui.vfo_r + 12) || ui.drag_target == .VFO_Dial
	meter_r := sdl3.FRect{2905, 484, 470, 284}
	render_vfo_and_meters(g, snap, cfg, ui.vfo_cx, ui.vfo_cy, ui.vfo_r, meter_r, ui.vfo_angle, vfo_hov)

	// 4 Classic WWII Fluted Rotary Knobs (Volume, CW Pitch, RF Gain, Regen Blend)
	kr :: f32(44.0)
	ui.knob_vol_pos   = {3480, 548, kr}
	ui.knob_pitch_pos = {3690, 548, kr}
	ui.knob_gain_pos  = {3480, 704, kr}
	ui.knob_blend_pos = {3690, 704, kr}

	draw_wwii_knob(g, ui.knob_vol_pos[0], ui.knob_vol_pos[1], kr, cfg.volume / 2.0,
		"AF VOLUME", fmt.tprintf("%d%%", int(cfg.volume * 100.0)),
		pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_vol_pos[0], ui.knob_vol_pos[1], kr + 12) || ui.drag_target == .Knob_Volume)
	draw_wwii_knob(g, ui.knob_pitch_pos[0], ui.knob_pitch_pos[1], kr, (cfg.cw_pitch_hz - 350.0) / 750.0,
		"BFO PITCH", fmt.tprintf("%.0f Hz", cfg.cw_pitch_hz),
		pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_pitch_pos[0], ui.knob_pitch_pos[1], kr + 12) || ui.drag_target == .Knob_Pitch)
	draw_wwii_knob(g, ui.knob_gain_pos[0], ui.knob_gain_pos[1], kr, f64(59 - cfg.sdr_rf_gr_db) / 59.0,
		"RF GAIN", fmt.tprintf("-%d dB GR", cfg.sdr_rf_gr_db),
		pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_gain_pos[0], ui.knob_gain_pos[1], kr + 12) || ui.drag_target == .Knob_RFGain)
	draw_wwii_knob(g, ui.knob_blend_pos[0], ui.knob_blend_pos[1], kr, cfg.regen_blend,
		"REGEN MIX", fmt.tprintf("%d%%", int(cfg.regen_blend * 100.0)),
		pt_in_circle(ui.mouse_x, ui.mouse_y, ui.knob_blend_pos[0], ui.knob_blend_pos[1], kr + 12) || ui.drag_target == .Knob_Blend)

	// Mute quick button tucked neatly between knobs
	if ui_button(g, ui, 3542, 604, 86, 36, "MUTE", cfg.mute, .XS, COL_ALERT_RED) {
		cfg.mute = !cfg.mute
		cfg_dirty = true
	}

	// 3C: Animated WWII Double-Paddle Iambic Morse Key + Audio/Prob Scope CRT (y = 796..1186)
	paddle_bay_r := sdl3.FRect{2550, 796, 1274, 390}
	render_double_paddle_bay(g, snap, &ui.paddle_anim, paddle_bay_r, &ui.dit_paddle_rect, &ui.dah_paddle_rect)

	// =========================================================================
	// 4. LOWER LEFT BAY: COMPLETE FILTER BANK + ULTRA-9 SUB-NOISE ENHANCER
	//    x = 16..1396, y = 1200..2144
	// =========================================================================
	// 4A: Complete CW Filter Bank (y = 1200..1670)
	draw_wwii_panel(g, 16, 1200, 1380, 470, "NARROWBAND CW FILTER BANK (ALL F64 / COMPLEX128 TOPOLOGIES)")

	// Bandwidth presets (25 Hz .. 2400 Hz)
	draw_text(g, .SM, 38, 1254, "FILTER BW:", COL_TEXT_MUTED)
	fx := f32(174)
	for i in 0 ..< len(BANDWIDTH_PRESETS) {
		bw_v := BANDWIDTH_PRESETS[i]
		lbl := fmt.tprintf("%.0fHz", bw_v) if bw_v < 1000.0 else fmt.tprintf("%.1fk", bw_v * 1e-3)
		w_b: f32 = 112
		if ui_button(g, ui, fx, 1246, w_b, 40, lbl, cfg.bw_index == i, .SM) {
			cfg.bw_index = i
			cfg.filter_bw_hz = bw_v
			cfg_dirty = true
		}
		fx += w_b + 8
	}

	// All 7 Filter Topologies
	draw_text(g, .SM, 38, 1308, "TOPOLOGY:", COL_TEXT_MUTED)
	fx = 174
	for ft in Filter_Type {
		w_t: f32 = 164
		if ui_button(g, ui, fx, 1300, w_t, 42, FILTER_TYPE_NAMES[ft], cfg.filter_type == ft, .XS, COL_PHOSPHOR) {
			cfg.filter_type = ft
			cfg_dirty = true
		}
		fx += w_t + 8
	}

	// Auxiliary Processors Row (APF, ANF, Manual Notch, Noise Blanker, Wiener NR, CW AGC, PBT Shift)
	aux_y :: f32(1358)
	if ui_button(g, ui, 38, aux_y, 178, 44, fmt.tprintf("APF PEAK Q%.0f", cfg.apf_q), cfg.apf_enable, .XS, COL_AMBER_GREEN) {
		cfg.apf_enable = !cfg.apf_enable
		cfg_dirty = true
	}
	if ui_button(g, ui, 226, aux_y, 148, 44, "LMS ANF", cfg.anf_enable, .XS) {
		cfg.anf_enable = !cfg.anf_enable
		cfg_dirty = true
	}
	if ui_button(g, ui, 384, aux_y, 172, 44, fmt.tprintf("NTCH %+.0f Hz", cfg.manual_notch_hz), cfg.manual_notch, .XS) {
		cfg.manual_notch = !cfg.manual_notch
		cfg_dirty = true
	}
	if ui_button(g, ui, 566, aux_y, 162, 44, fmt.tprintf("NB x%.1f", cfg.nb_threshold), cfg.nb_enable, .XS) {
		cfg.nb_enable = !cfg.nb_enable
		cfg_dirty = true
	}
	if ui_button(g, ui, 738, aux_y, 174, 44, fmt.tprintf("MMSE NR %.0f%%", cfg.nr_strength*100), cfg.nr_enable, .XS, COL_PHOSPHOR) {
		cfg.nr_enable = !cfg.nr_enable
		cfg_dirty = true
	}
	agc_names := [AGC_Mode]string{.Off = "AGC: OFF", .Fast = "AGC: FAST", .Medium = "AGC: MED", .Slow = "AGC: SLOW"}
	agc_lbl := agc_names[cfg.agc_mode]
	if ui_button(g, ui, 922, aux_y, 154, 44, agc_lbl, cfg.agc_mode != .Off, .XS) {
		cfg.agc_mode = AGC_Mode((int(cfg.agc_mode) + 1) % 4)
		cfg_dirty = true
	}
	// PBT Passband Shift - / 0 / + buttons
	if ui_button(g, ui, 1088, aux_y, 82, 44, "PBT -", false, .XS) {
		cfg.pbt_shift_hz = clamp(cfg.pbt_shift_hz - 25.0, -400.0, 400.0)
		cfg_dirty = true
	}
	if ui_button(g, ui, 1178, aux_y, 102, 44, fmt.tprintf("%+.0fHz", cfg.pbt_shift_hz), math.abs(cfg.pbt_shift_hz) > 1.0, .XS) {
		cfg.pbt_shift_hz = 0.0
		cfg_dirty = true
	}
	if ui_button(g, ui, 1288, aux_y, 82, 44, "PBT +", false, .XS) {
		cfg.pbt_shift_hz = clamp(cfg.pbt_shift_hz + 25.0, -400.0, 400.0)
		cfg_dirty = true
	}

	// Second fine-adjust strip (APF Q, NR Strength, Notch Freq, NB Threshold)
	sub_y :: f32(1412)
	if ui_button(g, ui, 38, sub_y, 84, 34, "APF Q-", false, .XS) {
		cfg.apf_q = clamp(cfg.apf_q - 2.0, 4.0, 24.0)
		cfg_dirty = true
	}
	if ui_button(g, ui, 130, sub_y, 84, 34, "APF Q+", false, .XS) {
		cfg.apf_q = clamp(cfg.apf_q + 2.0, 4.0, 24.0)
		cfg_dirty = true
	}
	// The narrower step lets the operator place a single-sided notch
	// between two stations without moving the tuned frequency.
	for step, i in ([4]f64{-25, -5, 5, 25}) {
		if ui_button(g, ui, 226+f32(i)*84, sub_y, 78, 34, fmt.tprintf("%+.0f Hz", step), false, .XS) {
			cfg.manual_notch_hz = clamp(cfg.manual_notch_hz+step, -500, 500)
			cfg_dirty = true
		}
	}
	for sign, i in ([2]f64{-1, 1}) {
		if ui_button(g, ui, 566+f32(i)*85, sub_y, 77, 34, "NB -" if i == 0 else "NB +", false, .XS) {
			cfg.nb_threshold = clamp(cfg.nb_threshold + 0.5*sign, 2, 12)
			cfg_dirty = true
		}
		if ui_button(g, ui, 738+f32(i)*90, sub_y, 84, 34, "NR -" if i == 0 else "NR +", false, .XS) {
			cfg.nr_strength = clamp(cfg.nr_strength + 0.05*sign, 0, 1)
			cfg_dirty = true
		}
	}

	// Live Filter Frequency Response Mini-CRT (y = 1456..1652)
	render_filter_response_crt(g, snap, cfg, sdl3.FRect{38, 1456, 1334, 196})

	// 4B: Intel Core Ultra 9 285K Multi-Core Sub-Noise-Floor Enhancement Deck (y = 1682..2144)
	draw_wwii_panel(g, 16, 1682, 1380, 462,
		"INTEL CORE ULTRA 9 285K // DEEP SUB-NOISE-FLOOR CW ENHANCEMENT ENGINE")

	// 3 Large Illuminated Mode Switches
	em_y :: f32(1728)
	if ui_button(g, ui, 38, em_y, 300, 56, "1. RAW FILTERED (OFF)", cfg.enhance_mode == .Off, .SM) {
		cfg.enhance_mode = .Off
		cfg_dirty = true
	}
	if ui_button(g, ui, 352, em_y, 440, 56, "2. DEEP COHERENT + MMSE-LSA", cfg.enhance_mode == .Coherent_MMSE, .SM, COL_PHOSPHOR) {
		cfg.enhance_mode = .Coherent_MMSE
		cfg_dirty = true
	}
	if ui_button(g, ui, 806, em_y, 566, 56, "3. BY-EAR ULTRA REGEN (SUB-NOISE)", cfg.enhance_mode == .ByEar_Regen, .SM, COL_AMBER_GREEN) {
		cfg.enhance_mode = .ByEar_Regen
		cfg_dirty = true
	}

	// Feature Toggles & Multi-Core Telemetry Readout
	if ui_button(g, ui, 38, 1796, 260, 42, "COHERENT AFC TRACK", cfg.coherent_track, .XS, COL_PHOSPHOR) {
		cfg.coherent_track = !cfg.coherent_track
		cfg_dirty = true
	}
	if ui_button(g, ui, 310, 1796, 224, 42, "BINAURAL CW STEREO", cfg.binaural_audio, .XS) {
		cfg.binaural_audio = !cfg.binaural_audio
		cfg_dirty = true
	}

	snr_text := "SEARCHING FOR CW CARRIER"
	if snap.carrier_locked {
		snr_text = fmt.tprintf("EST SNR %+.1f dB  |  BW GAIN %+.1f dB  |  EST OUT %+.1f dB",
			snap.raw_snr_db, snap.snr_gain_db, snap.enhanced_snr_db)
	}
	draw_text(g, .SM, 558, 1804, snr_text, COL_AMBER_GREEN, true)

	// 151-Channel Parallel Lock-In Bank Visualizer CRT (y = 1852..2126)
	render_lockin_bank_crt(g, snap, sdl3.FRect{38, 1852, 1334, 272})

	// =========================================================================
	// 5. LOWER CENTER BAY: AUTOMATIC CW DECODER & DETECTED STATION LIST
	//    x = 1410..2536, y = 1200..2144
	// =========================================================================
	// 5A: Automatic CW Morse Decoder Teleprinter CRT (y = 1200..1716)
	draw_wwii_panel(g, 1410, 1200, 1126, 516, "AUTOMATIC ADAPTIVE MORSE CODE DECODER (5-60 WPM + MAIDENHEAD PARSER)")

	// Decoder Top Control Strip
	if ui_button(g, ui, 1432, 1246, 152, 38, "DECODE ON", cfg.decoder_enable, .XS) {
		cfg.decoder_enable = !cfg.decoder_enable
		cfg_dirty = true
	}
	if ui_button(g, ui, 1594, 1246, 156, 38, "AUTO WPM", cfg.decoder_auto_wpm, .XS, COL_AMBER_GREEN) {
		if cfg.decoder_auto_wpm { cfg.decoder_fixed_wpm = clamp(math.round(snap.decoded_wpm), 5, 60) }
		cfg.decoder_auto_wpm = !cfg.decoder_auto_wpm
		cfg_dirty = true
	}
	if ui_button(g, ui, 1760, 1246, 54, 38, "-", false, .SM) {
		if cfg.decoder_auto_wpm { cfg.decoder_fixed_wpm = clamp(math.round(snap.decoded_wpm), 5, 60) }
		cfg.decoder_auto_wpm = false
		cfg.decoder_fixed_wpm = clamp(cfg.decoder_fixed_wpm - 2.0, 5.0, 60.0)
		cfg_dirty = true
	}
	if ui_button(g, ui, 1820, 1246, 54, 38, "+", false, .SM) {
		if cfg.decoder_auto_wpm { cfg.decoder_fixed_wpm = clamp(math.round(snap.decoded_wpm), 5, 60) }
		cfg.decoder_auto_wpm = false
		cfg.decoder_fixed_wpm = clamp(cfg.decoder_fixed_wpm + 2.0, 5.0, 60.0)
		cfg_dirty = true
	}
	if ui_button(g, ui, 2394, 1246, 120, 38, "CLR TEXT", false, .XS) {
		ui.decoder_view = {}
		cfg.clear_decoder = true
		cfg_dirty = true
	}

	draw_text(g, .XS, 1890, 1255,
		fmt.tprintf("%.1f WPM | TIMING %.0f%% | %s %s",
			snap.decoded_wpm, snap.decoder_conf * 100.0,
			string(snap.last_callsign[:snap.last_call_len]) if snap.last_call_len > 0 else "---",
			string(snap.last_grid[:snap.last_grid_len]) if snap.last_grid_len > 0 else "----"),
		COL_PHOSPHOR_HI)

	// Scrolling WWII Signal Corps Teleprinter CRT Screen
	dec_r := sdl3.FRect{1432, 1296, 1082, 400}
	draw_crt_screen(g, dec_r.x, dec_r.y, dec_r.w, dec_r.h)

	// Live blinking phosphor cursor + current dot/dash stream at bottom of Teleprinter CRT
	sym_now := string(snap.current_symbols[:snap.current_sym_len])
	draw_fill_rect(g, dec_r.x + 8, dec_r.y + dec_r.h - 38, dec_r.w - 16, 32, RGBA{8, 26, 12, 230})
	draw_text(g, .SM, dec_r.x + 18, dec_r.y + dec_r.h - 34,
		fmt.tprintf("LIVE MORSE STREAM:  %s", sym_now if len(sym_now) > 0 else "(listening...)"),
		COL_AMBER_GREEN, true)

	render_decoder_text(g, ui, snap, {dec_r.x+18, dec_r.y+10, dec_r.w-36, 352}, dec_r.y+dec_r.h-38)

	// 5B: Clickable Detected CW Stations & Sub-Noise Integrated Signals List (y = 1728..2144)
	draw_wwii_panel(g, 1410, 1728, 1126, 416,
		fmt.tprintf("DETECTED CW STATIONS & SUB-NOISE SIGNALS (%d ACTIVE // CLICK TO TUNE)", snap.station_count))

	list_r := sdl3.FRect{1432, 1770, 1082, 356}
	draw_crt_screen(g, list_r.x, list_r.y, list_r.w, list_r.h)

	// 2-column compact clickable station tray (shows up to 18 stations at once, zero clutter!)
	cols :: 2
	rows_per_col :: 9
	col_w := (list_r.w - 24.0) / f32(cols)
	row_h :: f32(36.0)

	for i in 0 ..< min(snap.station_count, cols * rows_per_col) {
		st := snap.stations[i]
		c_i := i / rows_per_col
		r_i := i % rows_per_col
		rx_s := list_r.x + 8.0 + f32(c_i) * (col_w + 8.0)
		ry_s := list_r.y + 10.0 + f32(r_i) * (row_h + 2.0)
		sr := sdl3.FRect{rx_s, ry_s, col_w - 4.0, row_h}

		is_tuned := math.abs(st.freq_hz - cfg.tune_freq_hz) < 36.0
		hov := pt_in_rect(ui.mouse_x, ui.mouse_y, sr)
		if is_tuned {
			draw_fill_rect(g, sr.x, sr.y, sr.w, sr.h, RGBA{24, 78, 36, 230})
			draw_rect(g, sr.x, sr.y, sr.w, sr.h, COL_GOLD_SIGNAL, 1.8)
		} else if hov {
			draw_fill_rect(g, sr.x, sr.y, sr.w, sr.h, RGBA{20, 52, 28, 220})
			draw_rect(g, sr.x, sr.y, sr.w, sr.h, COL_PHOSPHOR, 1.2)
		} else {
			draw_fill_rect(g, sr.x, sr.y, sr.w, sr.h, RGBA{8, 20, 11, 200})
		}

		tag := "SUB-NOISE" if st.is_sub_noise else ("STRONG" if st.snr_db > 8.0 else "ACTIVE")
		tag_col := COL_AMBER_GREEN if st.is_sub_noise else COL_PHOSPHOR_HI
		z_lbl := "Z999+" if st.z_score > 999.0 else fmt.tprintf("Z%.0f", st.z_score)
		draw_text(g, .SM, sr.x + 8, sr.y + 7, fmt.tprintf("%.4f MHz", st.freq_hz * 1e-6),
			COL_GOLD_SIGNAL if is_tuned else COL_TEXT_STENCIL)
		draw_text(g, .XS, sr.x + 178, sr.y + 9, fmt.tprintf("%.0f dBm", st.dbm),
			COL_PHOSPHOR_HI if st.dbm > -110.0 else COL_TEXT_STENCIL)
		draw_text(g, .XS, sr.x + 282, sr.y + 9, fmt.tprintf("%+.1fdB", st.snr_db),
			COL_AMBER_GREEN if st.snr_db < 0.0 else COL_PHOSPHOR)
		draw_text(g, .XS, sr.x + 368, sr.y + 9, z_lbl, COL_TEXT_MUTED)
		draw_text_right(g, .XS, sr.x + sr.w - 8, sr.y + 9, tag, tag_col)

		if ui.clicked && pt_in_rect(ui.click_x, ui.click_y, sr) {
			set_tune_freq(cfg, st.freq_hz)
			cfg_dirty = true
		}
	}

	if snap.station_count == 0 {
		draw_text_centered(g, .MD, list_r.x + list_r.w * 0.5, list_r.y + list_r.h * 0.45,
			"INTEGRATING CW BAND SPECTRUM... SUB-NOISE SIGNALS WILL APPEAR HERE", COL_TEXT_MUTED)
	}

	// =========================================================================
	// 6. LOWER RIGHT BAY: WORLD MAP & LISBON GREAT-CIRCLE CURVE PLOTTER
	//    x = 2550..3824, y = 1200..2144
	// =========================================================================
	map_panel_r := sdl3.FRect{2550, 1200, 1274, 944}
	render_world_map_panel(
		g, snap, cfg, map_panel_r, anim_t,
		ui.contact_scroll,
		ui.contact_rects[:], ui.contact_row_indices[:],
		&ui.clear_map_rect, &ui.expand_map_rect, &ui.online_reg_rect,
		&ui.contact_log_rect, &ui.log_prev_rect, &ui.log_next_rect,
		ui.mouse_x, ui.mouse_y,
	)
	} // end normal receiver deck else-branch

	// Handle clicking Online Reg toggle, Expand/Shrink Big Map, Contacts Log scroll, Contact rows, or Clear Map
	if ui.clicked {
		if pt_in_rect(ui.click_x, ui.click_y, ui.online_reg_rect) {
			cfg.online_callsign_lookup = !cfg.online_callsign_lookup
			cfg_dirty = true
		} else if pt_in_rect(ui.click_x, ui.click_y, ui.expand_map_rect) {
			ui.map_expanded = !ui.map_expanded
			ui.contact_scroll = 0
		} else if pt_in_rect(ui.click_x, ui.click_y, ui.log_prev_rect) {
			page := 10 if ui.map_expanded else 3
			ui.contact_scroll = max(ui.contact_scroll - page, 0)
		} else if pt_in_rect(ui.click_x, ui.click_y, ui.log_next_rect) {
			page := 10 if ui.map_expanded else 3
			ui.contact_scroll = clamp(ui.contact_scroll + page, 0, max(snap.contact_count - 1, 0))
		} else if pt_in_rect(ui.click_x, ui.click_y, ui.clear_map_rect) {
			sync.mutex_lock(&shared.snap_mutex)
			shared.snap.contact_count = 0
			shared.snap.selected_contact = -1
			sync.mutex_unlock(&shared.snap_mutex)
			ui.contact_scroll = 0
			cfg.clear_map = true
			cfg_dirty = true
		} else {
			for slot in 0 ..< MAX_MAP_CONTACTS {
				c_idx := ui.contact_row_indices[slot]
				if c_idx >= 0 && c_idx < snap.contact_count && pt_in_rect(ui.click_x, ui.click_y, ui.contact_rects[slot]) {
					sync.mutex_lock(&shared.snap_mutex)
					shared.snap.selected_contact = c_idx
					sync.mutex_unlock(&shared.snap_mutex)
					snap.selected_contact = c_idx
					tune_to_station(cfg, snap.contacts[c_idx].freq_hz)
					cfg_dirty = true
					break
				}
			}
		}
	}

	sdl3.RenderPresent(g.renderer)
	return cfg_dirty
}
