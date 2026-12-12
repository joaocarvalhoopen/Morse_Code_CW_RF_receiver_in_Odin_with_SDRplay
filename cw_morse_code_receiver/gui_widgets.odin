package main

import "core:c"
import "core:fmt"
import "core:math"

import "vendor:sdl3"

// ============================================================================
// SPECIALIZED WWII 4K VISUAL WIDGETS:
//   1. Full CW Band Amplitude Spectrum CRT + Aligned Scrolling Waterfall CRT
//   2. WWII Analog Illuminated S-Meter Galvanometer & Zero-Beat Tuning Eye
//   3. Knurled WWII Rotary Vernier VFO Main Tuning Dial
//   4. Animated Brass & Olive Double-Paddle Iambic Morse Key + Audio Scope CRT
//   5. Tactical WWII Green World Map with Lisbon IM58kr Curved Great-Circle Arc
//   6. Live Filter Response Mini-CRT & Ultra-9 151-Channel Parallel Lock-In Bank
// ============================================================================

Paddle_Anim_State :: struct {
	left_pos:        f64, // 0.0 (rest) .. 1.0 (pressed inward) for DIT
	left_vel:        f64,
	right_pos:       f64, // 0.0 (rest) .. 1.0 (pressed inward) for DAH
	right_vel:       f64,
	left_spark:      f64,
	right_spark:     f64,
	last_read_idx:   u64,
	hold_elem:       Paddle_Element,
	hold_timer:      f64,
}

paddle_anim_update :: proc(
	pa: ^Paddle_Anim_State,
	snap: ^DSP_Snapshot,
	manual_dit: bool,
	manual_dah: bool,
	dt: f64,
) {
	// Consume any newly decoded paddle events from the DSP thread
	if snap.paddle_write_idx > pa.last_read_idx {
		if snap.paddle_write_idx - pa.last_read_idx > 16 {
			pa.last_read_idx = snap.paddle_write_idx - 1
		}
		ev := snap.paddle_events[(snap.paddle_write_idx - 1) % MAX_PADDLE_EVENTS]
		pa.hold_elem  = ev.elem
		pa.hold_timer = clamp(ev.duration_s, 0.055, 0.28)
		pa.last_read_idx = snap.paddle_write_idx
	}

	if pa.hold_timer > 0.0 {
		pa.hold_timer -= dt
		if pa.hold_timer <= 0.0 {
			pa.hold_elem = .None
		}
	}

	// Determine instantaneous target deflections for left (DIT) and right (DAH) paddles
	dit_active := manual_dit || (snap.active_element == .Dit) || (pa.hold_elem == .Dit)
	dah_active := manual_dah || (snap.active_element == .Dah) || (pa.hold_elem == .Dah)

	target_l := 1.0 if dit_active else 0.0
	target_r := 1.0 if dah_active else 0.0

	// Crisp mechanical spring-damper physics (wn = 55 rad/s, zeta = 0.62 -> authentic snappy brass bounce!)
	wn   :: 58.0
	zeta :: 0.60
	step := min(dt, 0.025)

	acc_l := wn * wn * (target_l - pa.left_pos) - 2.0 * zeta * wn * pa.left_vel
	pa.left_vel += acc_l * step
	pa.left_pos = clamp(pa.left_pos + pa.left_vel * step, -0.15, 1.15)

	acc_r := wn * wn * (target_r - pa.right_pos) - 2.0 * zeta * wn * pa.right_vel
	pa.right_vel += acc_r * step
	pa.right_pos = clamp(pa.right_pos + pa.right_vel * step, -0.15, 1.15)

	// Electrical contact arc spark glow
	if dit_active { pa.left_spark = 1.0 }  else { pa.left_spark  = max(pa.left_spark  - dt * 9.0, 0.0) }
	if dah_active { pa.right_spark = 1.0 } else { pa.right_spark = max(pa.right_spark - dt * 9.0, 0.0) }
}

// ---------------------------------------------------------------------------
// 1. Full CW Band Amplitude Spectrum CRT + Ruler + Aligned Waterfall CRT
// ---------------------------------------------------------------------------

render_spectrum_and_waterfall :: proc(
	g: ^Gfx_Ctx,
	snap: ^DSP_Snapshot,
	cfg: ^Receiver_Config,
	spec_r, ruler_r, wf_r: sdl3.FRect,
	mouse_x, mouse_y: f32,
) {
	view_start := snap.view_start_hz
	view_end   := snap.view_end_hz
	if view_end <= view_start + 100.0 {
		view_start, view_end = get_band_view_range(cfg)
	}
	span_hz := max(view_end - view_start, 500.0)

	freq_to_x :: proc(f_hz, v_start, span: f64, rect: sdl3.FRect) -> f32 {
		return rect.x + f32((f_hz - v_start) / span) * rect.w
	}

	// ---- AMPLITUDE SPECTRUM CRT ----
	draw_crt_screen(g, spec_r.x, spec_r.y, spec_r.w, spec_r.h)

	// Dynamic Auto-Scaling (or Manual Reference) Y-Axis calibrated to both dBFS (left) and -dBm (right)!
	dbm_off := snap.dbm_offset_db
	if dbm_off > -1.0 && dbm_off < 1.0 {
		dbm_off = -42.0 // Safe default before first DSP snapshot arrives
	}
	db_span := clamp(cfg.spec_span_db, 40.0, 110.0)
	db_min, db_max: f64
	if cfg.spec_auto_scale && snap.band_noise_dbfs > -175.0 && snap.band_noise_dbfs < -2.0 {
		// Anchor bottom 14 dB below live median noise floor (quantized to 5 dB steps to prevent scale jitter!)
		db_min = clamp(math.floor((snap.band_noise_dbfs - 14.0) / 5.0) * 5.0, -155.0, -35.0)
		db_max = db_min + db_span
	} else {
		db_max = cfg.spec_ref_dbm - dbm_off
		db_min = db_max - db_span
	}
	dbm_min := db_min + dbm_off
	dbm_max := db_max + dbm_off

	db_to_y :: proc(db, d_min, d_span: f64, rect: sdl3.FRect) -> f32 {
		u := clamp((db - d_min) / d_span, 0.0, 1.0)
		return rect.y + rect.h - f32(u) * rect.h
	}

	// Etched calibrated -dBm horizontal graticule lines (exact 10 dBm intervals!)
	first_dbm := math.ceil(dbm_min / 10.0) * 10.0
	for dbm_tick := first_dbm; dbm_tick <= dbm_max; dbm_tick += 10.0 {
		dbfs_tick := dbm_tick - dbm_off
		gy := db_to_y(dbfs_tick, db_min, db_span, spec_r)
		is_major := (int(math.round(dbm_tick)) % 20 == 0)
		draw_thick_line(g, spec_r.x, gy, spec_r.x + spec_r.w, gy, 1.2 if is_major else 0.8,
			COL_CRT_GRID if is_major else COL_CRT_GRID_SUB)
	}

	// Subtle muted right-side ADC dBFS reference ticks (every 20 dBFS)
	first_dbfs := math.ceil(db_min / 20.0) * 20.0
	for fs_tick := first_dbfs; fs_tick <= db_max; fs_tick += 20.0 {
		gy := db_to_y(fs_tick, db_min, db_span, spec_r)
		if gy >= spec_r.y + 30 && gy <= spec_r.y + spec_r.h - 14 {
			draw_text_right(g, .XS, spec_r.x + spec_r.w - 8, gy - 10, fmt.tprintf("%.0f dBFS", fs_tick), RGBA{54, 118, 66, 165})
		}
	}

	// Highlight CW sub-band edges & Portugal / World sub-band markers
	band := AMATEUR_CW_BANDS[clamp(cfg.band_index, 0, NUM_AMATEUR_BANDS - 1)]
	cw_x0 := clamp(freq_to_x(band.cw_start_hz, view_start, span_hz, spec_r), spec_r.x, spec_r.x + spec_r.w)
	cw_x1 := clamp(freq_to_x(band.cw_end_hz,   view_start, span_hz, spec_r), spec_r.x, spec_r.x + spec_r.w)
	// Subtle darkening outside official CW sub-band
	if cw_x0 > spec_r.x {
		draw_fill_rect(g, spec_r.x, spec_r.y, cw_x0 - spec_r.x, spec_r.h, RGBA{0, 0, 0, 85})
	}
	if cw_x1 < spec_r.x + spec_r.w {
		draw_fill_rect(g, cw_x1, spec_r.y, (spec_r.x + spec_r.w) - cw_x1, spec_r.h, RGBA{0, 0, 0, 85})
	}

	// Vertical frequency grid lines (nice human step in kHz / Hz)
	tick_step := 5000.0
	if span_hz <= 3000.0      { tick_step = 200.0 }
	else if span_hz <= 8000.0 { tick_step = 500.0 }
	else if span_hz <= 25000.0 { tick_step = 2000.0 }
	else if span_hz <= 60000.0 { tick_step = 5000.0 }
	else if span_hz <= 140000.0 { tick_step = 10000.0 }
	else                       { tick_step = 20000.0 }

	first_tick := math.ceil(view_start / tick_step) * tick_step
	for ft := first_tick; ft <= view_end; ft += tick_step {
		gx := freq_to_x(ft, view_start, span_hz, spec_r)
		if gx >= spec_r.x && gx <= spec_r.x + spec_r.w {
			draw_thick_line(g, gx, spec_r.y, gx, spec_r.y + spec_r.h, 1.0, COL_CRT_GRID)
		}
	}

	// Sub-band markers (DX, QRP, PT CW, IBP BCN, EME)
	for m in 0 ..< band.marker_count {
		mk := band.markers[m]
		if mk.freq_hz >= view_start && mk.freq_hz <= view_end {
			mx := freq_to_x(mk.freq_hz, view_start, span_hz, spec_r)
			draw_thick_line(g, mx, spec_r.y + 24, mx, spec_r.y + spec_r.h, 1.0, RGBA{90, 145, 76, 120})
			draw_fill_rect(g, mx - 30, spec_r.y + 6, 60, 20, RGBA{14, 34, 18, 220})
			draw_rect(g, mx - 30, spec_r.y + 6, 60, 20, RGBA{82, 138, 76, 180}, 1.0)
			draw_text_centered(g, .XS, mx, spec_r.y + 7, mk.label, COL_BRASS_BRIGHT)
		}
	}

	// Shaded Narrowband CW Filter Passband Cursor on Spectrum
	tune_x := freq_to_x(cfg.tune_freq_hz, view_start, span_hz, spec_r)
	pb_lo_x := freq_to_x(cfg.tune_freq_hz + cfg.pbt_shift_hz - cfg.filter_bw_hz * 0.5, view_start, span_hz, spec_r)
	pb_hi_x := freq_to_x(cfg.tune_freq_hz + cfg.pbt_shift_hz + cfg.filter_bw_hz * 0.5, view_start, span_hz, spec_r)
	pb_w := max(pb_hi_x - pb_lo_x, 4.0)
	pb_x := (pb_lo_x + pb_hi_x) * 0.5 - pb_w * 0.5
	if pb_x + pb_w >= spec_r.x && pb_x <= spec_r.x + spec_r.w {
		cx0 := clamp(pb_x, spec_r.x, spec_r.x + spec_r.w)
		cx1 := clamp(pb_x + pb_w, spec_r.x, spec_r.x + spec_r.w)
		draw_fill_rect(g, cx0, spec_r.y, cx1 - cx0, spec_r.h, RGBA{48, 240, 96, 42})
		draw_thick_line(g, cx0, spec_r.y, cx0, spec_r.y + spec_r.h, 1.4, RGBA{96, 255, 130, 140})
		draw_thick_line(g, cx1, spec_r.y, cx1, spec_r.y + spec_r.h, 1.4, RGBA{96, 255, 130, 140})
	}

	// Draw Shaded Under-Fill & Phosphor Spectrum Traces using batched GPU geometry
	n_pts :: SPECTRUM_DISPLAY_BINS
	bot_y := spec_r.y + spec_r.h - 1.0

	// 1) Shaded emerald fill under instantaneous trace
	{
		fill_top := rgba_to_fcolor(RGBA{28, 175, 68, 72})
		fill_bot := rgba_to_fcolor(RGBA{4, 34, 12, 16})
		// Draw in chunks of 256 segments to stay on stack
		CHUNK :: 256
		verts: [(CHUNK + 1) * 2]sdl3.Vertex
		indices: [CHUNK * 6]c.int
		for start := 0; start < n_pts - 1; start += CHUNK {
			seg_cnt := min(CHUNK, (n_pts - 1) - start)
			for i in 0 ..= seg_cnt {
				idx := start + i
				px := spec_r.x + (f32(idx) / f32(n_pts - 1)) * spec_r.w
				py := db_to_y(snap.spec_inst_db[idx], db_min, db_span, spec_r)
				verts[i * 2 + 0] = sdl3.Vertex{position = {px, py},    color = fill_top}
				verts[i * 2 + 1] = sdl3.Vertex{position = {px, bot_y}, color = fill_bot}
			}
			for i in 0 ..< seg_cnt {
				v := c.int(i * 2)
				indices[i * 6 + 0] = v
				indices[i * 6 + 1] = v + 2
				indices[i * 6 + 2] = v + 1
				indices[i * 6 + 3] = v + 1
				indices[i * 6 + 4] = v + 2
				indices[i * 6 + 5] = v + 3
			}
			sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
			sdl3.RenderGeometry(g.renderer, nil, &verts[0], c.int((seg_cnt + 1) * 2), &indices[0], c.int(seg_cnt * 6))
		}
	}

	// 2) Peak-hold ghost trace (faint sage-emerald)
	peak_pts: [n_pts]sdl3.FPoint
	for i in 0 ..< n_pts {
		peak_pts[i] = {
			spec_r.x + (f32(i) / f32(n_pts - 1)) * spec_r.w,
			db_to_y(snap.spec_peak_db[i], db_min, db_span, spec_r),
		}
	}
	draw_polyline(g, peak_pts[:], 1.5, RGBA{58, 165, 82, 115}, false)

	// 3) Deep-Integration Radiometer Mean Trace (bright amber-lime when integration active!)
	if cfg.int_window != .Int_Off {
		int_pts: [n_pts]sdl3.FPoint
		for i in 0 ..< n_pts {
			int_pts[i] = {
				spec_r.x + (f32(i) / f32(n_pts - 1)) * spec_r.w,
				db_to_y(snap.spec_int_db[i], db_min, db_span, spec_r),
			}
		}
		draw_polyline(g, int_pts[:], 2.0, RGBA{218, 244, 76, 195}, false)
	}

	// 4) Primary P1 Phosphor Instantaneous Spectrum Trace (full-width 4K glow + bright core!)
	inst_pts: [n_pts]sdl3.FPoint
	for i in 0 ..< n_pts {
		px := spec_r.x + (f32(i) / f32(n_pts - 1)) * spec_r.w
		py := db_to_y(snap.spec_inst_db[i], db_min, db_span, spec_r)
		inst_pts[i] = {px, py}
	}
	draw_polyline(g, inst_pts[:], 4.2, RGBA{42, 235, 92, 95}, true)
	draw_polyline(g, inst_pts[:], 2.0, RGBA{138, 255, 168, 255}, false)

	// 5) Detected CW Station Markers & Sub-Noise Deep Integration Target Diamonds!
	for i in 0 ..< snap.station_count {
		st := snap.stations[i]
		if !st.active || st.freq_hz < view_start || st.freq_hz > view_end {
			continue
		}
		sx := freq_to_x(st.freq_hz, view_start, span_hz, spec_r)
		sy := db_to_y(max(st.int_db, st.inst_db), db_min, db_span, spec_r)
		sy = clamp(sy, spec_r.y + 42, spec_r.y + spec_r.h - 28)

		is_tuned := math.abs(st.freq_hz - cfg.tune_freq_hz) < 95.0
		col := COL_GOLD_SIGNAL if is_tuned else (COL_AMBER_GREEN if st.is_sub_noise else COL_PHOSPHOR_HI)

		// Diamond marker over detected CW signal
		dr: f32 = 8.0 if st.is_sub_noise else 6.0
		draw_thick_line(g, sx, sy - dr, sx + dr, sy, 2.0, col)
		draw_thick_line(g, sx + dr, sy, sx, sy + dr, 2.0, col)
		draw_thick_line(g, sx, sy + dr, sx - dr, sy, 2.0, col)
		draw_thick_line(g, sx - dr, sy, sx, sy - dr, 2.0, col)
		if st.is_sub_noise {
			// Glowing vertical radar tick for sub-noise integrated detections!
			draw_radial_glow(g, sx, sy, 22.0, RGBA{222, 245, 74, 95})
			draw_thick_line(g, sx, sy + dr, sx, spec_r.y + spec_r.h, 1.2, RGBA{222, 245, 74, 120})
			z_lbl := fmt.tprintf("SUB Z%.0f", st.z_score)
			draw_text_centered(g, .XS, sx, sy - 27, z_lbl, COL_AMBER_GREEN)
		} else if is_tuned {
			draw_text_centered(g, .XS, sx, sy - 27, "LOCK", COL_GOLD_SIGNAL)
		}
	}

	// Center Tune Carrier Hairline
	if tune_x >= spec_r.x && tune_x <= spec_r.x + spec_r.w {
		draw_glow_line(g, tune_x, spec_r.y, tune_x, spec_r.y + spec_r.h, 2.0, COL_GOLD_SIGNAL)
	}

	// ---- LEFT-SIDE CALIBRATED -dBm SCALE RAIL (DRAWN CRISP OVER TRACES) ----
	rail_w :: f32(114.0)
	rail_x := spec_r.x + 1.0
	rail_edge_x := spec_r.x + rail_w
	draw_fill_rect(g, rail_x, spec_r.y + 1, rail_w - 1, spec_r.h - 2, RGBA{4, 14, 7, 198})
	draw_thick_line(g, rail_edge_x, spec_r.y, rail_edge_x, spec_r.y + spec_r.h, 1.4, RGBA{54, 134, 68, 210})

	// Top-left engraved -dBm header badge & subtle top-right dBFS micro-badge
	draw_fill_rect(g, rail_x + 2, spec_r.y + 2, rail_w - 4, 24, RGBA{12, 34, 16, 240})
	draw_text_centered(g, .XS, rail_x + rail_w * 0.5, spec_r.y + 4, "LEVEL (-dBm)", COL_GOLD_SIGNAL)
	draw_text_right(g, .XS, spec_r.x + spec_r.w - 8, spec_r.y + 4, "ADC (dBFS)", RGBA{54, 118, 66, 165})

	// Compute noise-floor Y first so we never draw a -dBm tick label underneath the FLR badge!
	has_flr := snap.band_noise_dbfs > -175.0 && snap.band_noise_dbfs < -2.0
	ny := db_to_y(snap.band_noise_dbfs, db_min, db_span, spec_r) if has_flr else f32(-1000.0)
	show_flr := has_flr && ny >= spec_r.y + 34 && ny <= spec_r.y + spec_r.h - 18

	// Calibrated -dBm ticks & crisp labels every 10 dBm along the LEFT axis!
	for dbm_tick := first_dbm; dbm_tick <= dbm_max; dbm_tick += 10.0 {
		dbfs_tick := dbm_tick - dbm_off
		gy := db_to_y(dbfs_tick, db_min, db_span, spec_r)
		if gy < spec_r.y + 32 || gy > spec_r.y + spec_r.h - 14 {
			continue
		}
		is_major := (int(math.round(dbm_tick)) % 20 == 0)
		draw_thick_line(g, rail_edge_x - (12.0 if is_major else 7.0), gy, rail_edge_x, gy,
			2.0 if is_major else 1.2, COL_PHOSPHOR_HI if is_major else COL_PHOSPHOR_DIM)
		if show_flr && math.abs(gy - ny) < 19.0 {
			continue
		}
		lbl_col := COL_PHOSPHOR_HI if is_major else RGBA{104, 194, 118, 225}
		draw_text(g, .XS, rail_x + 7, gy - 10, fmt.tprintf("%.0f dBm", dbm_tick), lbl_col)
	}

	// Live Median Noise Floor Pointer Marker on Left -dBm Scale
	if show_flr {
		draw_thick_line(g, rail_edge_x, ny, spec_r.x + spec_r.w, ny, 1.0, RGBA{222, 210, 68, 70})
		draw_fill_rect(g, rail_x + 4, ny - 11, rail_w - 8, 22, RGBA{26, 46, 14, 240})
		draw_rect(g, rail_x + 4, ny - 11, rail_w - 8, 22, COL_AMBER_GREEN, 1.2)
		draw_text_centered(g, .XS, rail_x + rail_w * 0.5, ny - 10,
			fmt.tprintf("FLR %.0f", snap.band_noise_dbm), COL_AMBER_GREEN)
	}

	// ---- ILLUMINATED WWII FREQUENCY RULER (BETWEEN SPECTRUM & WATERFALL) ----
	draw_fill_rect(g, ruler_r.x, ruler_r.y, ruler_r.w, ruler_r.h, RGBA{13, 24, 16, 255})
	draw_rect(g, ruler_r.x, ruler_r.y, ruler_r.w, ruler_r.h, COL_BRASS_DARK, 1.5)
	for ft := first_tick; ft <= view_end; ft += tick_step {
		gx := freq_to_x(ft, view_start, span_hz, ruler_r)
		if gx >= ruler_r.x + 25 && gx <= ruler_r.x + ruler_r.w - 25 {
			draw_thick_line(g, gx, ruler_r.y, gx, ruler_r.y + 10, 1.8, COL_PHOSPHOR)
			draw_thick_line(g, gx, ruler_r.y + ruler_r.h - 8, gx, ruler_r.y + ruler_r.h, 1.5, COL_PHOSPHOR_DIM)
			lbl: string
			if ft < 1_000_000.0 {
				lbl = fmt.tprintf("%.1f kHz", ft * 1e-3)
			} else {
				lbl = fmt.tprintf("%.4f MHz", ft * 1e-6)
			}
			draw_text_centered(g, .XS, gx, ruler_r.y + 13, lbl, COL_TEXT_STENCIL)
		}
	}
	if tune_x >= ruler_r.x && tune_x <= ruler_r.x + ruler_r.w {
		// Brass pointer triangle on ruler
		draw_thick_line(g, tune_x - 8, ruler_r.y + 2, tune_x, ruler_r.y + 14, 2.5, COL_GOLD_SIGNAL)
		draw_thick_line(g, tune_x + 8, ruler_r.y + 2, tune_x, ruler_r.y + 14, 2.5, COL_GOLD_SIGNAL)
	}

	// ---- PIXEL-ALIGNED SCROLLING WATERFALL CRT (WITH TIMELINE AXIS & POWER COLORBAR!) ----
	draw_crt_screen(g, wf_r.x, wf_r.y, wf_r.w, wf_r.h)
	if g.wf_tex != nil {
		dst := wf_r
		sdl3.RenderTexture(g.renderer, g.wf_tex, nil, &dst)
	}

	// Passband & Tune guide lines overlaid cleanly over Waterfall
	if pb_x + pb_w >= wf_r.x && pb_x <= wf_r.x + wf_r.w {
		cx0 := clamp(pb_x, wf_r.x, wf_r.x + wf_r.w)
		cx1 := clamp(pb_x + pb_w, wf_r.x, wf_r.x + wf_r.w)
		draw_thick_line(g, cx0, wf_r.y, cx0, wf_r.y + wf_r.h, 1.2, RGBA{110, 255, 145, 115})
		draw_thick_line(g, cx1, wf_r.y, cx1, wf_r.y + wf_r.h, 1.2, RGBA{110, 255, 145, 115})
	}
	if tune_x >= wf_r.x && tune_x <= wf_r.x + wf_r.w {
		draw_thick_line(g, tune_x, wf_r.y, tune_x, wf_r.y + wf_r.h, 1.6, RGBA{242, 206, 72, 165})
	}

	// ---- LEFT-SIDE WATERFALL TIMELINE AXIS (ALIGNED DIRECTLY BELOW SPECTRUM -dBm RAIL) ----
	wf_total_sec := f64(WATERFALL_HEIGHT) * WATERFALL_ROW_SEC
	draw_fill_rect(g, rail_x, wf_r.y + 1, rail_w - 1, wf_r.h - 2, RGBA{4, 14, 7, 198})
	draw_thick_line(g, rail_edge_x, wf_r.y, rail_edge_x, wf_r.y + wf_r.h, 1.4, RGBA{54, 134, 68, 210})
	draw_fill_rect(g, rail_x + 2, wf_r.y + 2, rail_w - 4, 24, RGBA{12, 34, 16, 240})
	draw_text_centered(g, .XS, rail_x + rail_w * 0.5, wf_r.y + 4, "TIME (SEC)", COL_GOLD_SIGNAL)

	// Right-side calibrated Waterfall Power Colorbar rail (maps exact hue/brightness -> -dBm & +dB!)
	cbar_rail_w :: f32(106.0)
	cbar_rail_x := wf_r.x + wf_r.w - cbar_rail_w

	// Horizontal timeline grid lines every 3.0 seconds across waterfall + left-rail ticks!
	for sec_t := 0.0; sec_t <= wf_total_sec; sec_t += 3.0 {
		frac := sec_t / max(wf_total_sec, 1.0)
		ty := wf_r.y + f32(frac) * wf_r.h
		if ty < wf_r.y + 28 || ty > wf_r.y + wf_r.h - 22 {
			continue
		}
		draw_thick_line(g, rail_edge_x, ty, cbar_rail_x, ty, 0.9, RGBA{62, 146, 76, 56})
		draw_thick_line(g, rail_edge_x - 10.0, ty, rail_edge_x, ty, 1.8, COL_PHOSPHOR_HI)
		draw_text(g, .XS, rail_x + 12, ty - 10, fmt.tprintf("-%02.0fs", sec_t), COL_PHOSPHOR_HI)
	}
	draw_text_centered(g, .XS, rail_x + rail_w * 0.5, wf_r.y + wf_r.h - 21,
		fmt.tprintf("%.0fms/ROW", WATERFALL_ROW_SEC * 1000.0), RGBA{94, 168, 106, 200})

	// ---- RIGHT-SIDE CALIBRATED WATERFALL POWER COLORBAR (EXACT -dBm & +dB LEGEND!) ----
	draw_fill_rect(g, cbar_rail_x, wf_r.y + 1, cbar_rail_w - 1, wf_r.h - 2, RGBA{4, 14, 7, 208})
	draw_thick_line(g, cbar_rail_x, wf_r.y, cbar_rail_x, wf_r.y + wf_r.h, 1.4, RGBA{54, 134, 68, 210})
	draw_fill_rect(g, cbar_rail_x + 2, wf_r.y + 2, cbar_rail_w - 4, 24, RGBA{12, 34, 16, 240})
	draw_text_centered(g, .XS, cbar_rail_x + cbar_rail_w * 0.5, wf_r.y + 4, "PWR (-dBm)", COL_GOLD_SIGNAL)

	bar_x := cbar_rail_x + 10.0
	bar_w :: f32(20.0)
	bar_y0 := wf_r.y + 34.0
	bar_y1 := wf_r.y + wf_r.h - 26.0
	bar_h := max(bar_y1 - bar_y0, 20.0)

	// Draw smooth live color gradient matching the active waterfall palette 1:1!
	BAR_STEPS :: 64
	seg_h := bar_h / f32(BAR_STEPS) + 1.0
	for s in 0 ..< BAR_STEPS {
		u := 1.0 - (f64(s) + 0.5) / f64(BAR_STEPS) // top = 1.0 (+44 dB), bottom = 0.0 (floor)
		px_c := waterfall_color(u, 0.0, cfg.waterfall_palette)
		col := RGBA{u8(px_c & 0xFF), u8((px_c >> 8) & 0xFF), u8((px_c >> 16) & 0xFF), 255}
		sy := bar_y0 + (f32(s) / f32(BAR_STEPS)) * bar_h
		draw_fill_rect(g, bar_x, sy, bar_w, seg_h, col)
	}
	draw_rect(g, bar_x, bar_y0, bar_w, bar_h, COL_BRASS_OLIVE, 1.2)

	// Calibrated -dBm & +dB SNR scale ticks beside the colorbar!
	wf_flr_dbm := (snap.band_noise_dbfs + WATERFALL_FLOOR_OFFSET_DB + dbm_off) if (snap.band_noise_dbfs > -175.0 && snap.band_noise_dbfs < -2.0) else (cfg.wf_min_db + dbm_off)
	for step_i := 0; step_i <= 4; step_i += 1 {
		db_above := f64(step_i) * (WATERFALL_POWER_SPAN_DB * 0.25) // +0, +11, +22, +33, +44 dB
		u := f64(step_i) * 0.25
		ty := bar_y1 - f32(u) * bar_h
		val_dbm := wf_flr_dbm + db_above
		draw_thick_line(g, bar_x + bar_w, ty, bar_x + bar_w + 6.0, ty, 1.5, COL_PHOSPHOR_HI)
		lbl_c := COL_GOLD_SIGNAL if step_i >= 3 else (COL_PHOSPHOR_HI if step_i >= 1 else COL_TEXT_MUTED)
		draw_text(g, .XS, bar_x + bar_w + 8, ty - 10, fmt.tprintf("%.0f", val_dbm), lbl_c)
	}
	draw_text_centered(g, .XS, cbar_rail_x + cbar_rail_w * 0.5, wf_r.y + wf_r.h - 21,
		fmt.tprintf("+0..+%.0fdB", WATERFALL_POWER_SPAN_DB), RGBA{94, 168, 106, 200})

	// Interactive Hover Crosshair, Frequency, Live Calibrated -dBm & Waterfall Timeline Readout
	in_spec := mouse_x >= spec_r.x && mouse_x <= spec_r.x + spec_r.w && mouse_y >= spec_r.y && mouse_y <= spec_r.y + spec_r.h
	in_wf   := mouse_x >= wf_r.x   && mouse_x <= wf_r.x   + wf_r.w   && mouse_y >= wf_r.y   && mouse_y <= wf_r.y   + wf_r.h
	if in_spec || in_wf {
		u := clamp(f64(mouse_x - spec_r.x) / f64(max(spec_r.w, 1.0)), 0.0, 1.0)
		hover_f := view_start + u * span_hz
		bin_i := clamp(int(math.round(u * f64(SPECTRUM_DISPLAY_BINS - 1))), 0, SPECTRUM_DISPLAY_BINS - 1)
		sig_dbm := max(snap.spec_inst_db[bin_i], snap.spec_int_db[bin_i]) + dbm_off
		draw_thick_line(g, mouse_x, spec_r.y, mouse_x, wf_r.y + wf_r.h, 1.0, RGBA{170, 255, 190, 100})
		tip: string
		if in_spec {
			draw_thick_line(g, spec_r.x, mouse_y, spec_r.x + spec_r.w, mouse_y, 0.9, RGBA{170, 255, 190, 75})
			uy := clamp(f64((spec_r.y + spec_r.h) - mouse_y) / f64(max(spec_r.h, 1.0)), 0.0, 1.0)
			cur_dbm := dbm_min + uy * db_span
			tip = fmt.tprintf("%.6f MHz | SIG %.1f dBm | CUR %.1f dBm (Click to Tune)", hover_f * 1e-6, sig_dbm, cur_dbm)
		} else {
			t_ago := clamp(f64(mouse_y - wf_r.y) / f64(max(wf_r.h, 1.0)), 0.0, 1.0) * wf_total_sec
			tip = fmt.tprintf("%.6f MHz | SIG %.1f dBm | T -%.1fs (Click to Tune)", hover_f * 1e-6, sig_dbm, t_ago)
		}
		tw := measure_text(g, .XS, tip) + 18
		tx := clamp(mouse_x + 14, spec_r.x + 122, spec_r.x + spec_r.w - tw - 114)
		ty := clamp(mouse_y - 28, spec_r.y + 8, wf_r.y + wf_r.h - 32)
		draw_fill_rect(g, tx, ty, tw, 26, RGBA{8, 22, 11, 235})
		draw_rect(g, tx, ty, tw, 26, COL_PHOSPHOR, 1.2)
		draw_text(g, .XS, tx + 9, ty + 4, tip, COL_PHOSPHOR_HI)
	}
}

// ---------------------------------------------------------------------------
// 2. WWII Rotary Vernier VFO Tuning Dial + Illuminated S-Meter & Tuning Eye
// ---------------------------------------------------------------------------

render_vfo_and_meters :: proc(
	g: ^Gfx_Ctx,
	snap: ^DSP_Snapshot,
	cfg: ^Receiver_Config,
	vfo_cx, vfo_cy, vfo_r: f32,
	meter_r: sdl3.FRect,
	vfo_angle: f64,
	vfo_hovered: bool,
) {
	// ---- WWII FLUTED VERNIER VFO TUNING DIAL ----
	// Outer recessed graduated vernier bezel
	draw_filled_circle(g, vfo_cx + 4, vfo_cy + 5, vfo_r + 14, RGBA{4, 7, 5, 220}, 48)
	draw_filled_circle(g, vfo_cx, vfo_cy, vfo_r + 12, RGBA{20, 32, 22, 255}, 48)
	draw_circle_outline(g, vfo_cx, vfo_cy, vfo_r + 12, 2.5, COL_BRASS_OLIVE, 48)

	// Rotating engraved vernier scale (60 ticks around rim)
	for i in 0 ..< 60 {
		ang := f32(vfo_angle) + 2.0 * math.PI * f32(i) / 60.0
		is_maj := (i % 5 == 0)
		r0 := vfo_r - (16.0 if is_maj else 9.0)
		r1 := vfo_r + 4.0
		col := COL_PHOSPHOR if is_maj else COL_BRASS_OLIVE
		draw_thick_line(g,
			vfo_cx + r0 * math.cos(ang), vfo_cy + r0 * math.sin(ang),
			vfo_cx + r1 * math.cos(ang), vfo_cy + r1 * math.sin(ang),
			2.2 if is_maj else 1.2, col)
	}

	// Main bakelite olive dial body
	draw_filled_circle(g, vfo_cx, vfo_cy, vfo_r - 18, RGBA{16, 26, 18, 255}, 44)
	draw_circle_outline(g, vfo_cx, vfo_cy, vfo_r - 18, 3.0, COL_PHOSPHOR if vfo_hovered else COL_BRASS_OLIVE, 44)
	draw_filled_circle(g, vfo_cx, vfo_cy, vfo_r - 40, RGBA{24, 38, 26, 255}, 40)
	draw_circle_outline(g, vfo_cx, vfo_cy, vfo_r - 40, 2.0, RGBA{62, 92, 62, 200}, 40)

	// Classic finger spinner dimple (rotates with VFO!)
	dim_r := vfo_r - 62
	dx := vfo_cx + dim_r * math.cos(f32(vfo_angle))
	dy := vfo_cy + dim_r * math.sin(f32(vfo_angle))
	draw_filled_circle(g, dx + 2, dy + 2, 20, RGBA{6, 10, 7, 230}, 20)
	draw_filled_circle(g, dx, dy, 18, RGBA{12, 20, 14, 255}, 20)
	draw_circle_outline(g, dx, dy, 18, 2.0, COL_BRASS_BRIGHT, 20)

	// Fixed red/gold top index marker at 12 o'clock
	draw_thick_line(g, vfo_cx, vfo_cy - vfo_r - 16, vfo_cx, vfo_cy - vfo_r + 4, 3.5, COL_GOLD_SIGNAL)
	draw_text_centered(g, .XS, vfo_cx, vfo_cy - 18, "MAIN VFO", COL_TEXT_STENCIL)
	draw_text_centered(g, .XS, vfo_cx, vfo_cy + 4, "DRAG / WHEEL", COL_PHOSPHOR_DIM)

	// ---- ILLUMINATED WWII ANALOG S-METER GALVANOMETER ----
	sm_h := meter_r.h * 0.62
	sm_r := sdl3.FRect{meter_r.x, meter_r.y, meter_r.w, sm_h}
	draw_crt_screen(g, sm_r.x, sm_r.y, sm_r.w, sm_r.h)
	// Warm olive-phosphor backlight gradient inside meter window
	draw_gradient_rect_v(g, sm_r.x + 2, sm_r.y + 2, sm_r.w - 4, sm_r.h - 4,
		RGBA{14, 38, 18, 255}, RGBA{4, 16, 8, 255})

	piv_x := sm_r.x + sm_r.w * 0.5
	piv_y := sm_r.y + sm_r.h + 48.0
	arc_r := sm_r.h * 1.05
	a_lo  := f32(-132.0 * math.PI / 180.0)
	a_hi  := f32( -48.0 * math.PI / 180.0)
	a_s9  := a_lo + (a_hi - a_lo) * (9.0 / 19.0)

	// S1..S9 green arc, +10..+60 dB amber-gold arc
	draw_arc_thick(g, piv_x, piv_y, arc_r, a_lo, a_s9, 4.0, COL_PHOSPHOR, 24)
	draw_arc_thick(g, piv_x, piv_y, arc_r, a_s9, a_hi, 4.0, COL_AMBER_GREEN, 20)

	s_labels := [?]struct{ u: f32, txt: string } {
		{0.0 / 19.0,  "S1"}, {3.0 / 19.0,  "S3"}, {5.0 / 19.0,  "S5"},
		{7.0 / 19.0,  "S7"}, {9.0 / 19.0,  "S9"}, {12.3 / 19.0, "+20"},
		{15.6 / 19.0, "+40"}, {19.0 / 19.0, "+60"},
	}
	for sl in s_labels {
		ang := a_lo + (a_hi - a_lo) * sl.u
		t0 := arc_r - 4.0
		t1 := arc_r + 12.0
		col := COL_AMBER_GREEN if sl.u > 0.48 else COL_PHOSPHOR_HI
		draw_thick_line(g, piv_x + t0 * math.cos(ang), piv_y + t0 * math.sin(ang),
			piv_x + t1 * math.cos(ang), piv_y + t1 * math.sin(ang), 2.0, col)
		lx := piv_x + (arc_r + 24.0) * math.cos(ang)
		ly := piv_y + (arc_r + 24.0) * math.sin(ang) - 9.0
		draw_text_centered(g, .XS, lx, ly, sl.txt, col)
	}

	// Sweeping galvanometer needle
	s_norm := clamp(snap.s_units / 19.0, 0.0, 1.0)
	n_ang := a_lo + (a_hi - a_lo) * f32(s_norm)
	nx0 := piv_x + (arc_r * 0.35) * math.cos(n_ang)
	ny0 := piv_y + (arc_r * 0.35) * math.sin(n_ang)
	nx1 := piv_x + (arc_r + 6.0) * math.cos(n_ang)
	ny1 := piv_y + (arc_r + 6.0) * math.sin(n_ang)
	draw_glow_line(g, nx0, ny0, nx1, ny1, 2.8, COL_GOLD_SIGNAL)

	// Digital S-unit & dBm stamp inside bottom of meter
	s_str: string
	if snap.s_units <= 9.0 {
		s_str = fmt.tprintf("S%.0f  |  %.1f dBm", clamp(snap.s_units, 0.0, 9.0), snap.signal_dbm)
	} else {
		over := (snap.s_units - 9.0) * 6.0
		s_str = fmt.tprintf("S9+%.0fdB | %.1f dBm", over, snap.signal_dbm)
	}
	draw_text_centered(g, .SM, sm_r.x + sm_r.w * 0.5, sm_r.y + sm_r.h - 32, s_str, COL_PHOSPHOR_HI, true)

	// ---- ZERO-BEAT / COHERENT LOCK CRT TUNING EYE (BELOW S-METER) ----
	eye_y := sm_r.y + sm_r.h + 14.0
	eye_h := meter_r.h - sm_h - 14.0
	eye_r := sdl3.FRect{meter_r.x, eye_y, meter_r.w, eye_h}
	draw_crt_screen(g, eye_r.x, eye_r.y, eye_r.w, eye_r.h)

	draw_text(g, .XS, eye_r.x + 10, eye_r.y + 6, "ZERO-BEAT LOCK EYE (-150..+150 Hz)", COL_TEXT_MUTED)
	lock_txt := fmt.tprintf("%+.1f Hz  %s", snap.zero_beat_err_hz, "LOCK" if snap.carrier_locked else "SCAN")
	draw_text_right(g, .XS, eye_r.x + eye_r.w - 10, eye_r.y + 6, lock_txt,
		COL_PHOSPHOR_HI if snap.carrier_locked else COL_TEXT_MUTED)

	bar_y := eye_r.y + eye_r.h * 0.62
	bar_x0 := eye_r.x + 22.0
	bar_x1 := eye_r.x + eye_r.w - 22.0
	bar_cx := (bar_x0 + bar_x1) * 0.5
	draw_thick_line(g, bar_x0, bar_y, bar_x1, bar_y, 3.0, COL_CRT_GRID)
	// Center zero-beat target zone
	draw_thick_line(g, bar_cx, bar_y - 16, bar_cx, bar_y + 16, 2.5, COL_GOLD_SIGNAL)

	err_norm := clamp(snap.zero_beat_err_hz / 150.0, -1.0, 1.0)
	ind_x := bar_cx + f32(err_norm) * (bar_x1 - bar_cx)
	on_target := snap.carrier_locked && math.abs(snap.zero_beat_err_hz) < 12.0
	ind_col := COL_PHOSPHOR_HI if on_target else (COL_AMBER_GREEN if snap.carrier_locked else COL_PHOSPHOR_DIM)
	draw_radial_glow(g, ind_x, bar_y, 24.0, RGBA{ind_col.r, ind_col.g, ind_col.b, 120})
	draw_filled_circle(g, ind_x, bar_y, 8.5, ind_col, 20)
}

// ---------------------------------------------------------------------------
// 3. Animated WWII Double-Paddle Iambic Morse Key + Audio/Prob Scope CRT
// ---------------------------------------------------------------------------

render_double_paddle_bay :: proc(
	g: ^Gfx_Ctx,
	snap: ^DSP_Snapshot,
	pa: ^Paddle_Anim_State,
	bay_r: sdl3.FRect,
	dit_hit_out: ^sdl3.FRect,
	dah_hit_out: ^sdl3.FRect,
) {
	draw_wwii_panel(g, bay_r.x, bay_r.y, bay_r.w, bay_r.h, "IAMBIC DOUBLE-PADDLE MORSE KEY & COHERENT ENVELOPE CRT")

	// Left half: Mechanical Top-Down Brass & Olive Double-Paddle Keyer
	key_r := sdl3.FRect{bay_r.x + 18, bay_r.y + 44, bay_r.w * 0.55 - 24, bay_r.h - 60}
	draw_crt_screen(g, key_r.x, key_r.y, key_r.w, key_r.h)

	// Cast-iron crinkle-olive heavy baseplate inside the window (clean margins for DIT/DAH pilot lamps!)
	base_w := key_r.w * 0.46
	base_h := key_r.h * 0.54
	base_x := key_r.x + (key_r.w - base_w) * 0.5
	base_y := key_r.y + 24.0
	draw_gradient_rect_v(g, base_x, base_y, base_w, base_h, RGBA{24, 38, 26, 255}, RGBA{14, 23, 16, 255})
	draw_rect(g, base_x, base_y, base_w, base_h, COL_BRASS_OLIVE, 2.5)
	draw_wwii_screw(g, base_x + 14, base_y + 14, 5.5)
	draw_wwii_screw(g, base_x + base_w - 14, base_y + 14, 5.5)
	draw_wwii_screw(g, base_x + 14, base_y + base_h - 14, 5.5)
	draw_wwii_screw(g, base_x + base_w - 14, base_y + base_h - 14, 5.5)

	cx := base_x + base_w * 0.5
	// Central stationary brass contact block at top center
	contact_y := base_y + 52.0
	draw_fill_rect(g, cx - 22, contact_y - 16, 44, 32, COL_BRASS_DARK)
	draw_rect(g, cx - 22, contact_y - 16, 44, 32, COL_BRASS_BRIGHT, 2.0)
	draw_filled_circle(g, cx - 24, contact_y, 7.0, COL_BRASS_BRIGHT, 16)
	draw_filled_circle(g, cx + 24, contact_y, 7.0, COL_BRASS_BRIGHT, 16)

	// Knurled brass adjustment posts on left & right sides
	draw_filled_circle(g, base_x + 42, contact_y, 13.0, COL_BRASS_OLIVE, 20)
	draw_circle_outline(g, base_x + 42, contact_y, 13.0, 2.0, COL_BRASS_BRIGHT, 20)
	draw_filled_circle(g, base_x + base_w - 42, contact_y, 13.0, COL_BRASS_OLIVE, 20)
	draw_circle_outline(g, base_x + base_w - 42, contact_y, 13.0, 2.0, COL_BRASS_BRIGHT, 20)

	// Pivot axles for Left (DIT) and Right (DAH) lever arms
	piv_y   := base_y + base_h - 46.0
	piv_lx  := cx - 44.0
	piv_rx  := cx + 44.0

	// Compute lever rotation angles from spring-damper animation!
	// Left paddle swings INWARD (clockwise around top contact -> bottom paddle moves right/inward)
	ang_l := f32(pa.left_pos * 0.22)   // radians
	ang_r := f32(-pa.right_pos * 0.22) // radians

	// Helper to rotate point around pivot
	rot_pt :: proc(px, py, ox, oy, a: f32) -> (f32, f32) {
		dx := px - ox
		dy := py - oy
		ca := math.cos(a)
		sa := math.sin(a)
		return ox + dx * ca - dy * sa, oy + dx * sa + dy * ca
	}

	// ---- LEFT LEVER ARM (DIT .) ----
	l_top_x, l_top_y := rot_pt(piv_lx + 8, contact_y, piv_lx, piv_y, ang_l)
	l_bot_x, l_bot_y := rot_pt(piv_lx - 10, key_r.y + key_r.h - 58, piv_lx, piv_y, ang_l)
	// Return coil spring line
	draw_thick_line(g, base_x + 42, contact_y, l_top_x - 6, l_top_y, 2.2, RGBA{135, 165, 125, 200})
	// Machined brass lever bar
	draw_thick_line(g, l_top_x, l_top_y, l_bot_x, l_bot_y, 11.0, COL_BRASS_OLIVE)
	draw_thick_line(g, l_top_x, l_top_y, l_bot_x, l_bot_y, 5.0, COL_BRASS_BRIGHT)
	// Left Finger Paddle Plate (Translucent Olive-Emerald WWII Bakelite)
	lp_col := COL_PHOSPHOR if pa.left_pos > 0.35 else RGBA{44, 108, 56, 255}
	draw_thick_line(g, l_bot_x - 36, l_bot_y - 26, l_bot_x + 4, l_bot_y + 24, 22.0, lp_col)
	draw_thick_line(g, l_bot_x - 36, l_bot_y - 26, l_bot_x + 4, l_bot_y + 24, 16.0,
		COL_PHOSPHOR_HI if pa.left_pos > 0.45 else RGBA{24, 62, 32, 255})
	dit_hit_out^ = sdl3.FRect{l_bot_x - 60, l_bot_y - 45, 90, 80}

	// ---- RIGHT LEVER ARM (DAH -) ----
	r_top_x, r_top_y := rot_pt(piv_rx - 8, contact_y, piv_rx, piv_y, ang_r)
	r_bot_x, r_bot_y := rot_pt(piv_rx + 10, key_r.y + key_r.h - 58, piv_rx, piv_y, ang_r)
	draw_thick_line(g, base_x + base_w - 42, contact_y, r_top_x + 6, r_top_y, 2.2, RGBA{135, 165, 125, 200})
	draw_thick_line(g, r_top_x, r_top_y, r_bot_x, r_bot_y, 11.0, COL_BRASS_OLIVE)
	draw_thick_line(g, r_top_x, r_top_y, r_bot_x, r_bot_y, 5.0, COL_BRASS_BRIGHT)
	rp_col := COL_AMBER_GREEN if pa.right_pos > 0.35 else RGBA{94, 110, 46, 255}
	draw_thick_line(g, r_bot_x + 36, r_bot_y - 26, r_bot_x - 4, r_bot_y + 24, 22.0, rp_col)
	draw_thick_line(g, r_bot_x + 36, r_bot_y - 26, r_bot_x - 4, r_bot_y + 24, 16.0,
		COL_GOLD_SIGNAL if pa.right_pos > 0.45 else RGBA{50, 62, 26, 255})
	dah_hit_out^ = sdl3.FRect{r_bot_x - 30, r_bot_y - 45, 90, 80}

	// Pivot brass caps
	draw_filled_circle(g, piv_lx, piv_y, 11.0, COL_BRASS_BRIGHT, 18)
	draw_filled_circle(g, piv_lx, piv_y, 5.0, COL_BRASS_DARK, 12)
	draw_filled_circle(g, piv_rx, piv_y, 11.0, COL_BRASS_BRIGHT, 18)
	draw_filled_circle(g, piv_rx, piv_y, 5.0, COL_BRASS_DARK, 12)

	// Glowing Electrical Contact Spark when DIT or DAH closes!
	if pa.left_spark > 0.05 {
		a := u8(clamp(pa.left_spark * 230.0, 0.0, 230.0))
		draw_radial_glow(g, cx - 24, contact_y, 34.0 * f32(pa.left_spark), RGBA{80, 255, 120, a})
		draw_filled_circle(g, cx - 24, contact_y, 5.5, RGBA{220, 255, 225, a}, 12, true)
	}
	if pa.right_spark > 0.05 {
		a := u8(clamp(pa.right_spark * 230.0, 0.0, 230.0))
		draw_radial_glow(g, cx + 24, contact_y, 34.0 * f32(pa.right_spark), RGBA{235, 245, 78, a})
		draw_filled_circle(g, cx + 24, contact_y, 5.5, RGBA{255, 255, 200, a}, 12, true)
	}

	// DIT & DAH Pilot Lamps & Stencil Labels
	draw_pilot_lamp(g, key_r.x + 42, key_r.y + 44, 11.0, pa.left_pos > 0.35, COL_PHOSPHOR)
	draw_text(g, .SM, key_r.x + 64, key_r.y + 33, "DIT (.)", COL_PHOSPHOR_HI if pa.left_pos > 0.35 else COL_TEXT_MUTED)

	draw_pilot_lamp(g, key_r.x + key_r.w - 42, key_r.y + 44, 11.0, pa.right_pos > 0.35, COL_AMBER_GREEN)
	draw_text_right(g, .SM, key_r.x + key_r.w - 64, key_r.y + 33, "DAH (-)", COL_AMBER_GREEN if pa.right_pos > 0.35 else COL_TEXT_MUTED)

	// Live Morse Symbol & WPM Footer inside Keyer window
	sym_str := string(snap.current_symbols[:snap.current_sym_len])
	if len(sym_str) == 0 {
		sym_str = "---"
	}
	draw_text(g, .SM, key_r.x + 14, key_r.y + key_r.h - 32,
		fmt.tprintf("%.0f WPM (%.0fms)", snap.decoded_wpm, snap.dit_ms), COL_TEXT_STENCIL)
	draw_text_right(g, .MD, key_r.x + key_r.w - 14, key_r.y + key_r.h - 35, sym_str, COL_PHOSPHOR_HI, true)

	// ---- RIGHT HALF: AUDIO WAVEFORM & BAYESIAN KEY-PROBABILITY MINI-CRT ----
	osc_x := key_r.x + key_r.w + 16
	osc_r := sdl3.FRect{osc_x, key_r.y, bay_r.x + bay_r.w - 18 - osc_x, key_r.h}
	draw_crt_screen(g, osc_r.x, osc_r.y, osc_r.w, osc_r.h)

	// Etched graticule
	mid_y := osc_r.y + osc_r.h * 0.42
	draw_thick_line(g, osc_r.x, mid_y, osc_r.x + osc_r.w, mid_y, 1.0, COL_CRT_GRID)
	p_base_y := osc_r.y + osc_r.h - 24.0
	p_top_y  := osc_r.y + osc_r.h * 0.66
	draw_thick_line(g, osc_r.x, p_base_y, osc_r.x + osc_r.w, p_base_y, 1.0, COL_CRT_GRID)
	draw_thick_line(g, osc_r.x, p_top_y,  osc_r.x + osc_r.w, p_top_y,  1.0, COL_CRT_GRID_SUB)

	draw_text(g, .XS, osc_r.x + 10, osc_r.y + 8, "AUDIO WAVEFORM (48kHz OUT)", COL_TEXT_MUTED)
	draw_text(g, .XS, osc_r.x + 10, p_top_y - 20, "COHERENT P(KEY DOWN) POSTERIOR", COL_AMBER_GREEN)

	aud_pts: [AUDIO_SCOPE_SAMPLES]sdl3.FPoint
	prb_pts: [AUDIO_SCOPE_SAMPLES]sdl3.FPoint
	amp_h := osc_r.h * 0.26
	prb_h := p_base_y - p_top_y

	for i in 0 ..< AUDIO_SCOPE_SAMPLES {
		px := osc_r.x + (f32(i) / f32(AUDIO_SCOPE_SAMPLES - 1)) * osc_r.w
		aud_pts[i] = {px, mid_y - f32(clamp(snap.audio_scope[i], -1.0, 1.0)) * amp_h}
		prb_pts[i] = {px, p_base_y - f32(clamp(snap.prob_scope[i], 0.0, 1.0)) * prb_h}
	}

	draw_polyline(g, aud_pts[:], 3.5, RGBA{48, 240, 96, 85}, true)
	draw_polyline(g, aud_pts[:], 1.8, RGBA{112, 255, 148, 245}, false)
	draw_polyline(g, prb_pts[:], 2.2, RGBA{228, 245, 76, 245}, false)
}

// ---------------------------------------------------------------------------
// 4. Tactical WWII Green World Map (Normal & Giant Expanded View) + Contacts Log
// ---------------------------------------------------------------------------

// Shared World Map Canvas renderer used by both the normal panel and the 4.6x Expanded Big Map!
render_world_map_canvas :: proc(
	g: ^Gfx_Ctx,
	snap: ^DSP_Snapshot,
	map_r: sdl3.FRect,
	anim_t: f64,
	big_mode: bool,
) {
	draw_crt_screen(g, map_r.x, map_r.y, map_r.w, map_r.h)

	lon_to_x :: proc(lon_deg: f64, r: sdl3.FRect) -> f32 {
		return r.x + f32((lon_deg + 180.0) / 360.0) * r.w
	}
	lat_to_y :: proc(lat_deg: f64, r: sdl3.FRect) -> f32 {
		return r.y + f32((90.0 - lat_deg) / 180.0) * r.h
	}

	// 1. Real-Time Solar Greyline Night-Side Shading
	sub_lat, sub_lon := solar_subsolar_point()
	STEPS :: 72
	for i in 0 ..< STEPS {
		lon0 := -180.0 + (f64(i) / f64(STEPS)) * 360.0
		lon1 := -180.0 + (f64(i + 1) / f64(STEPS)) * 360.0
		lon_m := 0.5 * (lon0 + lon1)
		t_lat := greyline_lat_at_lon(lon_m, sub_lat, sub_lon)
		x0 := lon_to_x(lon0, map_r)
		x1 := lon_to_x(lon1, map_r)
		ty := lat_to_y(t_lat, map_r)
		if sub_lat >= 0.0 {
			draw_fill_rect(g, x0, ty, x1 - x0 + 1.0, (map_r.y + map_r.h) - ty, RGBA{0, 4, 2, 108})
		} else {
			draw_fill_rect(g, x0, map_r.y, x1 - x0 + 1.0, ty - map_r.y, RGBA{0, 4, 2, 108})
		}
	}

	// 2. Maidenhead Field Grid (20 deg lon x 10 deg lat, A..R)
	for fi in 0 ..= 18 {
		lon := -180.0 + f64(fi) * 20.0
		gx := lon_to_x(lon, map_r)
		is_pm := (fi == 9) // Prime Meridian
		draw_thick_line(g, gx, map_r.y, gx, map_r.y + map_r.h, 1.6 if is_pm else 0.8,
			RGBA{34, 86, 44, 170} if is_pm else COL_CRT_GRID_SUB)
		if fi < 18 {
			ch := [1]u8{u8('A' + fi)}
			draw_text_centered(g, .SM if big_mode else .XS, lon_to_x(lon + 10.0, map_r), map_r.y + 4, string(ch[:]), RGBA{52, 112, 62, 170})
		}
	}
	for fj in 0 ..= 18 {
		lat := -90.0 + f64(fj) * 10.0
		gy := lat_to_y(lat, map_r)
		is_eq := (fj == 9) // Equator
		draw_thick_line(g, map_r.x, gy, map_r.x + map_r.w, gy, 1.6 if is_eq else 0.8,
			RGBA{34, 86, 44, 170} if is_eq else COL_CRT_GRID_SUB)
		if big_mode && fj < 18 {
			ch := [1]u8{u8('A' + fj)}
			draw_text(g, .XS, map_r.x + 6, lat_to_y(lat + 5.0, map_r) - 8, string(ch[:]), RGBA{52, 112, 62, 165})
		}
	}

	// Helper: batched GPU polyline renderer for Natural Earth 1:50m contours (antimeridian-safe!)
	draw_geo_polyline :: proc(g: ^Gfx_Ctx, poly: []Geo_Point, r: sdl3.FRect, thickness: f32, col: RGBA, additive: bool = false) {
		if len(poly) < 2 {
			return
		}
		buf: [512]sdl3.FPoint
		n := 0
		prev_x := f32(0.0)
		for pt in poly {
			px := r.x + f32((pt.lon_deg + 180.0) / 360.0) * r.w
			py := r.y + f32((90.0 - pt.lat_deg) / 180.0) * r.h
			if n > 0 && math.abs(px - prev_x) > r.w * 0.45 {
				if n >= 2 {
					draw_polyline(g, buf[:n], thickness, col, additive)
				}
				n = 0
			}
			buf[n] = {px, py}
			n += 1
			prev_x = px
			if n >= len(buf) {
				draw_polyline(g, buf[:n], thickness, col, additive)
				buf[0] = buf[n - 1]
				n = 1
			}
		}
		if n >= 2 {
			draw_polyline(g, buf[:n], thickness, col, additive)
		}
	}

	// 3. High-Resolution Natural Earth 1:50m National Borders & World Coastlines (25,400+ vertices!)
	geo := world_geo_ensure_loaded()
	// 3A. Delicate etched national land borders inside continents
	border_w: f32 = 1.15 if big_mode else 0.85
	for line in geo.border_lines {
		draw_geo_polyline(g, line, map_r, border_w, RGBA{28, 102, 48, 155}, false)
	}
	// 3B. Ultra-crisp Natural Earth 1:50m Land Coastlines (with subtle phosphor halo in Big Map mode!)
	if big_mode {
		for ring in geo.coast_rings {
			draw_geo_polyline(g, ring, map_r, 3.0, RGBA{30, 150, 64, 54}, true)
		}
	}
	coast_w: f32 = 1.65 if big_mode else 1.25
	for ring in geo.coast_rings {
		draw_geo_polyline(g, ring, map_r, coast_w, RGBA{58, 212, 98, 240}, false)
	}

	// Subtle Glowing Solar Terminator Line
	for i in 0 ..< STEPS {
		lon0 := -180.0 + (f64(i) / f64(STEPS)) * 360.0
		lon1 := -180.0 + (f64(i + 1) / f64(STEPS)) * 360.0
		y0 := lat_to_y(greyline_lat_at_lon(lon0, sub_lat, sub_lon), map_r)
		y1 := lat_to_y(greyline_lat_at_lon(lon1, sub_lat, sub_lon), map_r)
		draw_thick_line(g, lon_to_x(lon0, map_r), y0, lon_to_x(lon1, map_r), y1, 1.8 if big_mode else 1.4, RGBA{160, 195, 72, 130})
	}

	// 4. Plot All Decoded Contacts & Curved Great-Circle Geodesic Arcs from Lisbon!
	lis_x := lon_to_x(LISBON_LON_DEG, map_r)
	lis_y := lat_to_y(LISBON_LAT_DEG, map_r)

	ARC_PTS :: 96
	arc_buf: [ARC_PTS]Geo_Point

	for c_idx in 0 ..< snap.contact_count {
		mc := snap.contacts[c_idx]
		if !mc.active {
			continue
		}
		is_sel := (c_idx == snap.selected_contact)

		// Highlight the decoded Maidenhead Grid Cell Rectangle on the map!
		gx0 := lon_to_x(mc.cell_lon_min, map_r)
		gx1 := lon_to_x(mc.cell_lon_max, map_r)
		gy0 := lat_to_y(mc.cell_lat_max, map_r)
		gy1 := lat_to_y(mc.cell_lat_min, map_r)
		gw := max(gx1 - gx0, 14.0 if big_mode else 10.0)
		gh := max(gy1 - gy0, 10.0 if big_mode else 8.0)
		rcx := lon_to_x(mc.lon_deg, map_r)
		rcy := lat_to_y(mc.lat_deg, map_r)
		draw_fill_rect(g, rcx - gw * 0.5, rcy - gh * 0.5, gw, gh,
			RGBA{242, 206, 72, 100} if is_sel else RGBA{48, 240, 96, 55})
		draw_rect(g, rcx - gw * 0.5, rcy - gh * 0.5, gw, gh,
			COL_GOLD_SIGNAL if is_sel else COL_PHOSPHOR, 2.4 if is_sel else 1.2)

		// Generate true Spherical Linear Interpolation (SLERP) Curved Great-Circle Arc
		n_arc := generate_great_circle_arc(LISBON_LAT_DEG, LISBON_LON_DEG, mc.lat_deg, mc.lon_deg, arc_buf[:])
		arc_col := COL_AMBER_GREEN if is_sel else RGBA{42, 196, 86, 165}

		for i in 0 ..< n_arc - 1 {
			if math.abs(arc_buf[i + 1].lon_deg - arc_buf[i].lon_deg) > 120.0 {
				continue
			}
			ax0 := lon_to_x(arc_buf[i].lon_deg, map_r)
			ay0 := lat_to_y(arc_buf[i].lat_deg, map_r)
			ax1 := lon_to_x(arc_buf[i + 1].lon_deg, map_r)
			ay1 := lat_to_y(arc_buf[i + 1].lat_deg, map_r)
			if is_sel {
				draw_glow_line(g, ax0, ay0, ax1, ay1, 3.6 if big_mode else 2.8, arc_col)
			} else {
				draw_thick_line(g, ax0, ay0, ax1, ay1, 2.0 if big_mode else 1.5, arc_col)
			}
		}

		// Animated glowing RF pulse traveling along the curved geodesic from Lisbon -> Station!
		if is_sel && n_arc > 2 {
			for p in 0 ..< 3 {
				frac := math.mod(anim_t * 0.35 + f64(p) / 3.0, 1.0)
				pi := clamp(int(frac * f64(n_arc - 1)), 0, n_arc - 1)
				px := lon_to_x(arc_buf[pi].lon_deg, map_r)
				py := lat_to_y(arc_buf[pi].lat_deg, map_r)
				draw_radial_glow(g, px, py, 22.0 if big_mode else 16.0, RGBA{242, 235, 96, 180})
				draw_filled_circle(g, px, py, 5.5 if big_mode else 4.0, COL_PHOSPHOR_HI, 12)
			}
		}

		// Station target marker & City/Country label on map
		draw_radial_glow(g, rcx, rcy, (26.0 if big_mode else 20.0) if is_sel else (16.0 if big_mode else 12.0),
			RGBA{242, 210, 72, 135} if is_sel else RGBA{48, 240, 96, 85})
		draw_filled_circle(g, rcx, rcy, (7.5 if big_mode else 6.0) if is_sel else (5.0 if big_mode else 4.0),
			COL_GOLD_SIGNAL if is_sel else COL_PHOSPHOR_HI, 16)

		g_str := string(mc.grid_buf[:mc.grid_len])
		c_str := string(mc.call_buf[:mc.call_len])
		r_str := string(mc.region_buf[:mc.region_len])
		city_str := string(mc.city_buf[:mc.city_len])

		tag: string
		if is_sel {
			tag = fmt.tprintf("%s [%s] %s (%.0fkm)", c_str, g_str, r_str, mc.distance_km)
		} else if big_mode {
			tag = fmt.tprintf("%s (%s)", c_str, city_str if len(city_str) > 0 else g_str)
		} else {
			tag = fmt.tprintf("%s %s", c_str, g_str)
		}
		fid: Font_Size_Id = .SM if (big_mode && is_sel) else .XS
		tw := measure_text(g, fid, tag) + 16
		th: f32 = 28.0 if (big_mode && is_sel) else 22.0
		// Avoid colliding with Lisbon QTH for nearby SW Atlantic islands (Madeira, Azores, Canary Is)
		place_left := (mc.lon_deg < LISBON_LON_DEG - 1.0) && (mc.lat_deg < LISBON_LAT_DEG + 3.0) && (mc.distance_km < 2200.0)
		raw_tx := (rcx - tw - 10) if place_left else (rcx + 12)
		raw_ty := (rcy + 8) if place_left else (rcy - th - 4)
		tx := clamp(raw_tx, map_r.x + 8, map_r.x + map_r.w - tw - 8)
		ty := clamp(raw_ty, map_r.y + 8, map_r.y + map_r.h - th - 6)
		if is_sel || big_mode {
			draw_fill_rect(g, tx - 4, ty - 2, tw, th, RGBA{8, 22, 11, 238} if is_sel else RGBA{6, 18, 9, 200})
			draw_rect(g, tx - 4, ty - 2, tw, th, COL_GOLD_SIGNAL if is_sel else RGBA{54, 138, 70, 180}, 1.5 if is_sel else 1.0)
		}
		draw_text(g, fid, tx + 3, ty, tag, COL_GOLD_SIGNAL if is_sel else COL_PHOSPHOR_HI)
	}

	// 5. Home QTH Glowing Beacon Star: LISBON, PORTUGAL (IM58kr)
	// Place crisp badge slightly NW over the open North Atlantic so European/Madeira pins never collide!
	pulse := 0.75 + 0.25 * math.sin(anim_t * 3.5)
	glow_r := (f64(36.0) if big_mode else f64(28.0)) * pulse
	draw_radial_glow(g, lis_x, lis_y, f32(glow_r), RGBA{72, 255, 118, 170})
	draw_filled_circle(g, lis_x, lis_y, 8.5 if big_mode else 7.0, COL_PHOSPHOR_HI, 20)
	draw_circle_outline(g, lis_x, lis_y, 15.0 if big_mode else 12.0, 2.0, COL_GOLD_SIGNAL, 20)
	lis_lbl := "LISBON, PORTUGAL (IM58kr)" if big_mode else "LISBON IM58kr"
	lis_fid: Font_Size_Id = .SM if big_mode else .XS
	ltw := measure_text(g, lis_fid, lis_lbl) + 14
	lth: f32 = 26.0 if big_mode else 21.0
	ltx := clamp(lis_x - ltw - 14, map_r.x + 8, map_r.x + map_r.w - ltw - 8)
	lty := clamp(lis_y - lth - 8, map_r.y + 8, map_r.y + map_r.h - lth - 8)
	draw_fill_rect(g, ltx, lty, ltw, lth, RGBA{6, 24, 11, 238})
	draw_rect(g, ltx, lty, ltw, lth, COL_PHOSPHOR, 1.4)
	draw_text(g, lis_fid, ltx + 7, lty + 2, lis_lbl, COL_PHOSPHOR_HI, true)
}

// Compact Normal-Mode World Map Panel (Bottom-Right Bay) with Nearest City, Times, Compact Log & "+ BIG MAP" Button
render_world_map_panel :: proc(
	g: ^Gfx_Ctx,
	snap: ^DSP_Snapshot,
	cfg: ^Receiver_Config,
	panel_r: sdl3.FRect,
	anim_t: f64,
	contact_scroll: int,
	contact_rects: []sdl3.FRect,
	contact_row_indices: []int,
	clear_map_rect: ^sdl3.FRect,
	expand_map_rect: ^sdl3.FRect,
	online_reg_rect: ^sdl3.FRect,
	contact_log_rect: ^sdl3.FRect,
	log_prev_rect: ^sdl3.FRect,
	log_next_rect: ^sdl3.FRect,
	mouse_x, mouse_y: f32,
) {
	draw_wwii_panel(g, panel_r.x, panel_r.y, panel_r.w, panel_r.h,
		"WORLD GEODESIC PLOTTER // LISBON, PT (IM58KR)")

	// Header buttons: "ONLINE REG" (Official Internet Callsign DB toggle) + "+ BIG MAP & LOG (W)"
	reg_r := sdl3.FRect{panel_r.x + panel_r.w - 398, panel_r.y + 6, 138, 30}
	exp_r := sdl3.FRect{panel_r.x + panel_r.w - 252, panel_r.y + 6, 216, 30}
	online_reg_rect^ = reg_r
	expand_map_rect^ = exp_r
	draw_wwii_button(g, reg_r.x, reg_r.y, reg_r.w, reg_r.h, "ONLINE REG", cfg.online_callsign_lookup,
		mouse_x >= reg_r.x && mouse_x <= reg_r.x + reg_r.w && mouse_y >= reg_r.y && mouse_y <= reg_r.y + reg_r.h,
		.XS, RGBA{72, 245, 198, 255})
	hov_exp := mouse_x >= exp_r.x && mouse_x <= exp_r.x + exp_r.w && mouse_y >= exp_r.y && mouse_y <= exp_r.y + exp_r.h
	draw_wwii_button(g, exp_r.x, exp_r.y, exp_r.w, exp_r.h, "+ BIG MAP & LOG (W)", true, hov_exp, .XS, COL_GOLD_SIGNAL)

	// Equirectangular Map CRT
	map_r := sdl3.FRect{panel_r.x + 18, panel_r.y + 44, panel_r.w - 36, 514}
	render_world_map_canvas(g, snap, map_r, anim_t, false)

	// ---- ACTIVE CONTACT GEODESIC TELEMETRY + LIVE CONTACTS LOG BELOW MAP ----
	info_y := map_r.y + map_r.h + 12
	info_h := panel_r.y + panel_r.h - info_y - 16
	info_r := sdl3.FRect{panel_r.x + 18, info_y, panel_r.w - 36, info_h}
	draw_crt_screen(g, info_r.x, info_r.y, info_r.w, info_r.h)

	if snap.contact_count > 0 && snap.selected_contact >= 0 && snap.selected_contact < snap.contact_count {
		mc := snap.contacts[snap.selected_contact]
		g_str := string(mc.grid_buf[:mc.grid_len])
		c_str := string(mc.call_buf[:mc.call_len])
		r_str := string(mc.region_buf[:mc.region_len])
		t_str := string(mc.utc_time_buf[:mc.utc_time_len])
		reg_s := string(mc.reg_source_buf[:mc.reg_source_len])
		src_tag: string
		src_col := COL_PHOSPHOR_HI
		if mc.is_online_reg && mc.is_exact_grid {
			src_tag = fmt.tprintf("[GRID+%s]", reg_s)
			src_col = RGBA{82, 255, 206, 255}
		} else if mc.is_online_reg {
			src_tag = fmt.tprintf("[%s REG]", reg_s)
			src_col = RGBA{82, 255, 206, 255}
		} else if mc.is_exact_grid {
			src_tag = "[EXACT GRID]"
			src_col = COL_GOLD_SIGNAL
		} else {
			src_tag = fmt.tprintf("[%s]", reg_s if len(reg_s) > 0 else "ITU TX")
		}

		draw_text(g, .MD, info_r.x + 14, info_r.y + 8,
			fmt.tprintf("%s  [%s]  %s", c_str, g_str, r_str),
			COL_GOLD_SIGNAL, true)
		draw_text_right(g, .XS, info_r.x + info_r.w - 14, info_r.y + 13,
			fmt.tprintf("%s  %s", src_tag, t_str), src_col)

		draw_text(g, .SM, info_r.x + 14, info_r.y + 42,
			fmt.tprintf("DISTANCE FROM LISBON: %.0f km (%.0f nm / %.0f mi)   |   AZ: %05.1f DEG (%s)",
				mc.distance_km, mc.distance_nm, mc.distance_mi, mc.azimuth_deg, compass_direction(mc.azimuth_deg)),
			COL_PHOSPHOR_HI, true)

		draw_text(g, .XS, info_r.x + 14, info_r.y + 72,
			fmt.tprintf("LONG-PATH: %.0f km (%05.1f DEG)  |  LAT/LON: %.2f, %.2f  |  FREQ: %.4f MHz  |  SNR: %+.1f dB",
				mc.long_path_km, mc.long_path_az, mc.lat_deg, mc.lon_deg, mc.freq_hz * 1e-6, mc.snr_db),
			COL_TEXT_STENCIL)
	} else {
		draw_text(g, .SM, info_r.x + 14, info_r.y + 16,
			"AWAITING DECODED CW CALLSIGN OR MAIDENHEAD CELL (e.g. OH2B, CS3B, DL1ABC, FN31, PM95)...",
			COL_TEXT_MUTED)
		draw_text(g, .XS, info_r.x + 14, info_r.y + 52,
			"HOME QTH: LISBON, PORTUGAL (IM58KR) - AUTO-PLOTS NEAREST CITY, COUNTRY & UTC TIME",
			COL_PHOSPHOR_DIM)
	}

	// ---- COMPACT CONTACTS LOG TABLE (LOCATIONS & UTC TIMES, NEWEST FIRST!) ----
	div_y := info_r.y + 98
	draw_thick_line(g, info_r.x + 8, div_y, info_r.x + info_r.w - 8, div_y, 1.2, COL_CRT_GRID)

	hdr_y := div_y + 6
	draw_text(g, .XS, info_r.x + 14,  hdr_y + 4, fmt.tprintf("LOG (%d):", snap.contact_count), COL_AMBER_GREEN)
	draw_text(g, .XS, info_r.x + 112, hdr_y + 4, "UTC TIME", COL_TEXT_MUTED)
	draw_text(g, .XS, info_r.x + 258, hdr_y + 4, "CALL", COL_TEXT_MUTED)
	draw_text(g, .XS, info_r.x + 382, hdr_y + 4, "CELL", COL_TEXT_MUTED)
	draw_text(g, .XS, info_r.x + 462, hdr_y + 4, "NEAREST CITY, COUNTRY", COL_TEXT_MUTED)
	draw_text(g, .XS, info_r.x + 850, hdr_y + 4, "DIST", COL_TEXT_MUTED)

	// Scroll Prev/Next + Clear Map controls on right of log header
	prev_r := sdl3.FRect{info_r.x + info_r.w - 210, hdr_y, 44, 26}
	next_r := sdl3.FRect{info_r.x + info_r.w - 160, hdr_y, 44, 26}
	clr_r  := sdl3.FRect{info_r.x + info_r.w - 108, hdr_y, 96, 26}
	log_prev_rect^ = prev_r
	log_next_rect^ = next_r
	clear_map_rect^ = clr_r
	draw_wwii_button(g, prev_r.x, prev_r.y, prev_r.w, prev_r.h, "<", false,
		mouse_x >= prev_r.x && mouse_x <= prev_r.x + prev_r.w && mouse_y >= prev_r.y && mouse_y <= prev_r.y + prev_r.h, .XS)
	draw_wwii_button(g, next_r.x, next_r.y, next_r.w, next_r.h, ">", false,
		mouse_x >= next_r.x && mouse_x <= next_r.x + next_r.w && mouse_y >= next_r.y && mouse_y <= next_r.y + next_r.h, .XS)
	draw_wwii_button(g, clr_r.x, clr_r.y, clr_r.w, clr_r.h, "CLR MAP", false,
		mouse_x >= clr_r.x && mouse_x <= clr_r.x + clr_r.w && mouse_y >= clr_r.y && mouse_y <= clr_r.y + clr_r.h, .XS)

	// Clear old hitboxes
	for i in 0 ..< len(contact_rects) {
		contact_rects[i] = {}
		contact_row_indices[i] = -1
	}

	rows_y := hdr_y + 32
	contact_log_rect^ = sdl3.FRect{info_r.x + 8, rows_y, info_r.w - 16, (info_r.y + info_r.h) - rows_y - 6}
	max_rows :: 6
	row_h :: f32(34.0)
	max_scroll := max(snap.contact_count - max_rows, 0)
	scr := clamp(contact_scroll, 0, max_scroll)

	for slot in 0 ..< min(snap.contact_count - scr, max_rows) {
		// Newest contacts shown at top!
		c_idx := (snap.contact_count - 1) - (scr + slot)
		if c_idx < 0 || c_idx >= snap.contact_count {
			continue
		}
		mc := snap.contacts[c_idx]
		ry := rows_y + f32(slot) * (row_h + 3.0)
		rr := sdl3.FRect{info_r.x + 10, ry, info_r.w - 20, row_h}
		contact_rects[slot] = rr
		contact_row_indices[slot] = c_idx

		is_sel := (c_idx == snap.selected_contact)
		hov := mouse_x >= rr.x && mouse_x <= rr.x + rr.w && mouse_y >= rr.y && mouse_y <= rr.y + rr.h
		if is_sel {
			draw_fill_rect(g, rr.x, rr.y, rr.w, rr.h, RGBA{28, 72, 32, 235})
			draw_rect(g, rr.x, rr.y, rr.w, rr.h, COL_GOLD_SIGNAL, 1.6)
		} else if hov {
			draw_fill_rect(g, rr.x, rr.y, rr.w, rr.h, RGBA{18, 48, 24, 225})
			draw_rect(g, rr.x, rr.y, rr.w, rr.h, COL_PHOSPHOR, 1.1)
		} else {
			draw_fill_rect(g, rr.x, rr.y, rr.w, rr.h, RGBA{7, 18, 10, 195})
		}

		t_str := string(mc.utc_time_buf[:mc.utc_time_len])
		c_str := string(mc.call_buf[:mc.call_len])
		g_str := string(mc.grid_buf[:mc.grid_len])
		r_str := string(mc.region_buf[:mc.region_len])
		row_col := COL_GOLD_SIGNAL if is_sel else COL_TEXT_STENCIL

		draw_text(g, .XS, rr.x + 8,   rr.y + 8, fmt.tprintf("#%02d", c_idx + 1), COL_TEXT_MUTED)
		draw_text(g, .XS, rr.x + 100, rr.y + 8, t_str, COL_PHOSPHOR if is_sel else COL_TEXT_STENCIL)
		draw_text(g, .XS, rr.x + 246, rr.y + 8, c_str, row_col, is_sel)
		draw_text(g, .XS, rr.x + 370, rr.y + 8, g_str, COL_GOLD_SIGNAL if mc.is_exact_grid else COL_PHOSPHOR)
		draw_text(g, .XS, rr.x + 450, rr.y + 8, r_str, COL_PHOSPHOR_HI if is_sel else COL_TEXT_STENCIL)
		draw_text(g, .XS, rr.x + 838, rr.y + 8, fmt.tprintf("%.0f km %s", mc.distance_km, compass_direction(mc.azimuth_deg)), COL_AMBER_GREEN)
		draw_text_right(g, .XS, rr.x + rr.w - 10, rr.y + 8, fmt.tprintf("%.4fM", mc.freq_hz * 1e-6), COL_TEXT_MUTED)
	}
}

// Giant 4K Expanded World Map + Complete All-Contacts Locations & Times Log Deck!
render_expanded_world_map_overlay :: proc(
	g: ^Gfx_Ctx,
	snap: ^DSP_Snapshot,
	cfg: ^Receiver_Config,
	overlay_r: sdl3.FRect,
	anim_t: f64,
	contact_scroll: int,
	contact_rects: []sdl3.FRect,
	contact_row_indices: []int,
	clear_map_rect: ^sdl3.FRect,
	expand_map_rect: ^sdl3.FRect,
	online_reg_rect: ^sdl3.FRect,
	contact_log_rect: ^sdl3.FRect,
	log_prev_rect: ^sdl3.FRect,
	log_next_rect: ^sdl3.FRect,
	mouse_x, mouse_y: f32,
) {
	draw_wwii_panel(g, overlay_r.x, overlay_r.y, overlay_r.w, overlay_r.h,
		"TACTICAL WORLD GEODESIC MAP (1:50M HIGH-RES) & CONTACTS LOG // LISBON, PT (IM58KR)")

	// Header buttons: "ONLINE REG", "- NORMAL VIEW (W)" & "CLR MAP"
	reg_r    := sdl3.FRect{overlay_r.x + overlay_r.w - 562, overlay_r.y + 6, 154, 30}
	shrink_r := sdl3.FRect{overlay_r.x + overlay_r.w - 398, overlay_r.y + 6, 244, 30}
	clr_r    := sdl3.FRect{overlay_r.x + overlay_r.w - 144, overlay_r.y + 6, 108, 30}
	online_reg_rect^ = reg_r
	expand_map_rect^ = shrink_r
	clear_map_rect^  = clr_r
	draw_wwii_button(g, reg_r.x, reg_r.y, reg_r.w, reg_r.h, "ONLINE REG", cfg.online_callsign_lookup,
		mouse_x >= reg_r.x && mouse_x <= reg_r.x + reg_r.w && mouse_y >= reg_r.y && mouse_y <= reg_r.y + reg_r.h,
		.XS, RGBA{72, 245, 198, 255})
	draw_wwii_button(g, shrink_r.x, shrink_r.y, shrink_r.w, shrink_r.h, "- NORMAL VIEW (W)", true,
		mouse_x >= shrink_r.x && mouse_x <= shrink_r.x + shrink_r.w && mouse_y >= shrink_r.y && mouse_y <= shrink_r.y + shrink_r.h,
		.XS, COL_GOLD_SIGNAL)
	draw_wwii_button(g, clr_r.x, clr_r.y, clr_r.w, clr_r.h, "CLR MAP", false,
		mouse_x >= clr_r.x && mouse_x <= clr_r.x + clr_r.w && mouse_y >= clr_r.y && mouse_y <= clr_r.y + clr_r.h, .XS)

	// ---- LEFT COLUMN: GIANT 2640 x 1320 (EXACT 2:1) WORLD MAP + ACTIVE CONTACT TELEMETRY ----
	map_r := sdl3.FRect{overlay_r.x + 20, overlay_r.y + 48, 2640, 1320}
	render_world_map_canvas(g, snap, map_r, anim_t, true)

	// Bottom-left telemetry & live CW monitor CRT (2640 x 624)
	bot_r := sdl3.FRect{overlay_r.x + 20, map_r.y + map_r.h + 14, 2640, (overlay_r.y + overlay_r.h) - (map_r.y + map_r.h + 14) - 20}
	draw_crt_screen(g, bot_r.x, bot_r.y, bot_r.w, bot_r.h)

	if snap.contact_count > 0 && snap.selected_contact >= 0 && snap.selected_contact < snap.contact_count {
		mc := snap.contacts[snap.selected_contact]
		g_str := string(mc.grid_buf[:mc.grid_len])
		c_str := string(mc.call_buf[:mc.call_len])
		r_str := string(mc.region_buf[:mc.region_len])
		t_str := string(mc.utc_time_buf[:mc.utc_time_len])
		d_str := string(mc.utc_date_buf[:mc.utc_date_len])
		reg_s := string(mc.reg_source_buf[:mc.reg_source_len])
		src_tag: string
		src_col := COL_PHOSPHOR_HI
		if mc.is_online_reg && mc.is_exact_grid {
			src_tag = fmt.tprintf("[EXACT GRID + OFFICIAL %s]", reg_s)
			src_col = RGBA{82, 255, 206, 255}
		} else if mc.is_online_reg {
			src_tag = fmt.tprintf("[OFFICIAL %s REGISTRY]", reg_s)
			src_col = RGBA{82, 255, 206, 255}
		} else if mc.is_exact_grid {
			src_tag = "[EXACT MAIDENHEAD GRID]"
			src_col = COL_GOLD_SIGNAL
		} else {
			src_tag = fmt.tprintf("[%s TX ORIGIN]", reg_s if len(reg_s) > 0 else "ITU CALLSIGN")
		}

		draw_text(g, .XL, bot_r.x + 22, bot_r.y + 18,
			fmt.tprintf("CALL: %s   |   CELL: %s   |   %s", c_str, g_str, r_str),
			COL_GOLD_SIGNAL, true)
		draw_text_right(g, .SM, bot_r.x + bot_r.w - 22, bot_r.y + 26,
			fmt.tprintf("%s   |   LOGGED: %s %s", src_tag, d_str, t_str), src_col)

		draw_text(g, .LG, bot_r.x + 22, bot_r.y + 84,
			fmt.tprintf("DISTANCE FROM LISBON:  %.0f km   (%.0f nm  /  %.0f mi)     SHORT-PATH AZIMUTH:  %05.1f DEG (%s)",
				mc.distance_km, mc.distance_nm, mc.distance_mi, mc.azimuth_deg, compass_direction(mc.azimuth_deg)),
			COL_PHOSPHOR_HI, true)

		draw_text(g, .MD, bot_r.x + 22, bot_r.y + 138,
			fmt.tprintf("LONG-PATH: %.0f km (%05.1f DEG)   |   COORDS: %.2f deg N, %.2f deg E   |   FREQ: %.4f MHz   |   SNR: %+.1f dB",
				mc.long_path_km, mc.long_path_az, mc.lat_deg, mc.lon_deg, mc.freq_hz * 1e-6, mc.snr_db),
			COL_TEXT_STENCIL)
	} else {
		draw_text(g, .LG, bot_r.x + 22, bot_r.y + 38,
			"AWAITING DECODED CW CALLSIGN OR MAIDENHEAD LOCATION CELL...", COL_TEXT_MUTED)
		draw_text(g, .MD, bot_r.x + 22, bot_r.y + 92,
			"HOME QTH: LISBON, PORTUGAL (IM58KR) — ALL CONTACTS AUTO-LOG WITH NEAREST CITY, COUNTRY & UTC TIME",
			COL_PHOSPHOR_DIM)
	}

	// Live CW Receiver & Teleprinter Monitor Strip inside bottom of Big Map panel
	sep_y := bot_r.y + 194
	draw_thick_line(g, bot_r.x + 14, sep_y, bot_r.x + bot_r.w - 14, sep_y, 1.4, COL_CRT_GRID)
	draw_text(g, .SM, bot_r.x + 22, sep_y + 12,
		fmt.tprintf("LIVE RECEIVER:  %.6f MHz  |  %.1f dBm  |  %.1f WPM  |  BW %.0f Hz  |  LIVE MORSE: %s",
			cfg.tune_freq_hz * 1e-6, snap.signal_dbm, snap.decoded_wpm, cfg.filter_bw_hz,
			string(snap.current_symbols[:snap.current_sym_len]) if snap.current_sym_len > 0 else "(listening...)"),
		COL_AMBER_GREEN, true)

	// Latest 3 lines of decoded CW text so operator sees incoming callsigns & grids live while on Big Map!
	full_txt := string(snap.decoded_text[:snap.decoded_len])
	tail_start := max(len(full_txt) - 240, 0)
	tail := full_txt[tail_start:]
	draw_text(g, .MD, bot_r.x + 22, sep_y + 56,
		tail if len(tail) > 0 else "(decoded CW stream appears here in real time...)",
		COL_PHOSPHOR_HI)

	// ---- RIGHT COLUMN: COMPLETE CONTACTS LOG — ALL LOCATIONS & UTC TIMES (1112 x 1958) ----
	log_x := map_r.x + map_r.w + 18
	log_w := (overlay_r.x + overlay_r.w - 20) - log_x
	log_h := (overlay_r.y + overlay_r.h - 20) - map_r.y
	log_r := sdl3.FRect{log_x, map_r.y, log_w, log_h}
	draw_crt_screen(g, log_r.x, log_r.y, log_r.w, log_r.h)

	// Log Panel Title Banner
	draw_fill_rect(g, log_r.x + 2, log_r.y + 2, log_r.w - 4, 46, RGBA{12, 34, 16, 240})
	draw_text(g, .MD, log_r.x + 16, log_r.y + 10,
		fmt.tprintf("ALL CONTACTS LOG (%d / %d)  //  CLICK TO SELECT & TUNE", snap.contact_count, MAX_MAP_CONTACTS),
		COL_PHOSPHOR_HI, true)

	// Column headers
	ch_y := log_r.y + 58
	draw_text(g, .XS, log_r.x + 14,  ch_y, "#", COL_TEXT_MUTED)
	draw_text(g, .XS, log_r.x + 62,  ch_y, "UTC TIME", COL_AMBER_GREEN)
	draw_text(g, .XS, log_r.x + 194, ch_y, "CALL", COL_TEXT_MUTED)
	draw_text(g, .XS, log_r.x + 318, ch_y, "CELL", COL_TEXT_MUTED)
	draw_text(g, .XS, log_r.x + 398, ch_y, "NEAREST CITY, COUNTRY", COL_PHOSPHOR)
	draw_text(g, .XS, log_r.x + 818, ch_y, "DISTANCE", COL_TEXT_MUTED)
	draw_text_right(g, .XS, log_r.x + log_r.w - 14, ch_y, "FREQ", COL_TEXT_MUTED)
	draw_thick_line(g, log_r.x + 8, ch_y + 26, log_r.x + log_r.w - 8, ch_y + 26, 1.4, COL_CRT_GRID)

	// Clear old hitboxes
	for i in 0 ..< len(contact_rects) {
		contact_rects[i] = {}
		contact_row_indices[i] = -1
	}

	rows_y := ch_y + 34
	foot_h :: f32(58.0)
	list_avail_h := (log_r.y + log_r.h - foot_h) - rows_y
	contact_log_rect^ = sdl3.FRect{log_r.x + 6, rows_y, log_r.w - 12, list_avail_h}

	row_h :: f32(54.0)
	max_rows := min(int(list_avail_h / (row_h + 4.0)), MAX_MAP_CONTACTS)
	max_scroll := max(snap.contact_count - max_rows, 0)
	scr := clamp(contact_scroll, 0, max_scroll)

	if snap.contact_count == 0 {
		draw_text_centered(g, .MD, log_r.x + log_r.w * 0.5, log_r.y + log_r.h * 0.45,
			"NO CONTACTS LOGGED YET — TUNE A CW STATION!", COL_TEXT_MUTED)
	}

	for slot in 0 ..< min(snap.contact_count - scr, max_rows) {
		c_idx := (snap.contact_count - 1) - (scr + slot)
		if c_idx < 0 || c_idx >= snap.contact_count {
			continue
		}
		mc := snap.contacts[c_idx]
		ry := rows_y + f32(slot) * (row_h + 4.0)
		rr := sdl3.FRect{log_r.x + 10, ry, log_r.w - 20, row_h}
		contact_rects[slot] = rr
		contact_row_indices[slot] = c_idx

		is_sel := (c_idx == snap.selected_contact)
		hov := mouse_x >= rr.x && mouse_x <= rr.x + rr.w && mouse_y >= rr.y && mouse_y <= rr.y + rr.h
		if is_sel {
			draw_fill_rect(g, rr.x, rr.y, rr.w, rr.h, RGBA{28, 76, 34, 240})
			draw_rect(g, rr.x, rr.y, rr.w, rr.h, COL_GOLD_SIGNAL, 2.0)
		} else if hov {
			draw_fill_rect(g, rr.x, rr.y, rr.w, rr.h, RGBA{18, 52, 26, 230})
			draw_rect(g, rr.x, rr.y, rr.w, rr.h, COL_PHOSPHOR, 1.3)
		} else {
			draw_fill_rect(g, rr.x, rr.y, rr.w, rr.h, RGBA{7, 20, 10, 210})
		}

		t_str := string(mc.utc_time_buf[:mc.utc_time_len])
		d_str := string(mc.utc_date_buf[:mc.utc_date_len])
		c_str := string(mc.call_buf[:mc.call_len])
		g_str := string(mc.grid_buf[:mc.grid_len])
		r_str := string(mc.region_buf[:mc.region_len])

		draw_text(g, .XS, rr.x + 6,   rr.y + 16, fmt.tprintf("%02d", c_idx + 1), COL_TEXT_MUTED)
		draw_text(g, .XS, rr.x + 52,  rr.y + 7,  t_str, COL_AMBER_GREEN if is_sel else COL_PHOSPHOR)
		draw_text(g, .XS, rr.x + 52,  rr.y + 28, d_str, RGBA{82, 132, 86, 190})
		draw_text(g, .SM, rr.x + 184, rr.y + 14, c_str, COL_GOLD_SIGNAL if is_sel else COL_PHOSPHOR_HI, is_sel)
		draw_text(g, .SM, rr.x + 308, rr.y + 14, g_str, COL_GOLD_SIGNAL if mc.is_exact_grid else COL_PHOSPHOR)
		draw_text(g, .SM, rr.x + 388, rr.y + 7,  r_str, COL_PHOSPHOR_HI if is_sel else COL_TEXT_STENCIL)
		reg_s := string(mc.reg_source_buf[:mc.reg_source_len])
		sub_lbl: string
		sub_col := RGBA{84, 148, 92, 190}
		if mc.is_online_reg && mc.is_exact_grid {
			sub_lbl = fmt.tprintf("EXACT GRID + OFFICIAL %s REGISTRY", reg_s)
			sub_col = RGBA{82, 232, 192, 225}
		} else if mc.is_online_reg {
			sub_lbl = fmt.tprintf("OFFICIAL %s CALLSIGN REGISTRY", reg_s)
			sub_col = RGBA{82, 232, 192, 225}
		} else if mc.is_exact_grid {
			sub_lbl = "EXACT MAIDENHEAD GRID"
			sub_col = RGBA{176, 160, 72, 200}
		} else {
			sub_lbl = fmt.tprintf("%s TX ORIGIN", reg_s if len(reg_s) > 0 else "ITU CALLSIGN")
		}
		draw_text(g, .XS, rr.x + 388, rr.y + 30, sub_lbl, sub_col)
		draw_text(g, .SM, rr.x + 808, rr.y + 7,  fmt.tprintf("%.0f km", mc.distance_km), COL_AMBER_GREEN)
		draw_text(g, .XS, rr.x + 808, rr.y + 30, fmt.tprintf("%05.1f %s", mc.azimuth_deg, compass_direction(mc.azimuth_deg)), COL_TEXT_MUTED)
		draw_text_right(g, .XS, rr.x + rr.w - 10, rr.y + 8,  fmt.tprintf("%.4f MHz", mc.freq_hz * 1e-6), COL_TEXT_STENCIL)
		draw_text_right(g, .XS, rr.x + rr.w - 10, rr.y + 30, fmt.tprintf("SNR %+.1fdB", mc.snr_db), COL_PHOSPHOR_DIM)
	}

	// Pagination footer at bottom of Full Contacts Log
	fy := log_r.y + log_r.h - foot_h + 10
	prev_r := sdl3.FRect{log_r.x + 16, fy, 156, 38}
	next_r := sdl3.FRect{log_r.x + log_r.w - 172, fy, 156, 38}
	log_prev_rect^ = prev_r
	log_next_rect^ = next_r
	draw_wwii_button(g, prev_r.x, prev_r.y, prev_r.w, prev_r.h, "<< NEWER", scr > 0,
		mouse_x >= prev_r.x && mouse_x <= prev_r.x + prev_r.w && mouse_y >= prev_r.y && mouse_y <= prev_r.y + prev_r.h, .XS)
	draw_wwii_button(g, next_r.x, next_r.y, next_r.w, next_r.h, "OLDER >>", scr < max_scroll,
		mouse_x >= next_r.x && mouse_x <= next_r.x + next_r.w && mouse_y >= next_r.y && mouse_y <= next_r.y + next_r.h, .XS)
	draw_text_centered(g, .XS, log_r.x + log_r.w * 0.5, fy + 10,
		fmt.tprintf("SHOWING %d..%d OF %d CONTACTS (SCROLL WHEEL)",
			min(scr + 1, max(snap.contact_count, 0)), min(scr + max_rows, snap.contact_count), snap.contact_count),
		COL_TEXT_MUTED)
}

// ---------------------------------------------------------------------------
// 5. Filter Magnitude Response Mini-CRT & Ultra-9 151-Ch Lock-In Visualizer
// ---------------------------------------------------------------------------

render_filter_response_crt :: proc(g: ^Gfx_Ctx, snap: ^DSP_Snapshot, cfg: ^Receiver_Config, r: sdl3.FRect) {
	draw_crt_screen(g, r.x, r.y, r.w, r.h)
	// Horizontal grid (-80, -60, -40, -20, 0 dB)
	for d := -80.0; d <= 10.0; d += 20.0 {
		u := clamp((d + 85.0) / 100.0, 0.0, 1.0)
		gy := r.y + r.h - f32(u) * r.h
		draw_thick_line(g, r.x, gy, r.x + r.w, gy, 0.9, COL_CRT_GRID if d == 0.0 else COL_CRT_GRID_SUB)
	}
	// Center 0 Hz carrier reference
	cx := r.x + r.w * 0.5
	draw_thick_line(g, cx, r.y, cx, r.y + r.h, 1.2, RGBA{242, 206, 72, 130})

	pts: [FILTER_RESP_POINTS]sdl3.FPoint
	for i in 0 ..< FILTER_RESP_POINTS {
		px := r.x + (f32(i) / f32(FILTER_RESP_POINTS - 1)) * r.w
		u := clamp((snap.filter_resp_db[i] + 85.0) / 100.0, 0.0, 1.0)
		pts[i] = {px, r.y + r.h - f32(u) * r.h}
	}
	draw_polyline(g, pts[:], 4.5, RGBA{48, 240, 96, 95}, true)
	draw_polyline(g, pts[:], 2.2, RGBA{120, 255, 152, 250}, false)

	draw_text(g, .XS, r.x + 8, r.y + 5,
		fmt.tprintf("|H(f)| %s  BW %.0fHz  PBT %+.0fHz", FILTER_TYPE_NAMES[cfg.filter_type], cfg.filter_bw_hz, cfg.pbt_shift_hz),
		COL_PHOSPHOR_HI)
}

render_lockin_bank_crt :: proc(g: ^Gfx_Ctx, snap: ^DSP_Snapshot, r: sdl3.FRect) {
	draw_crt_screen(g, r.x, r.y, r.w, r.h)
	cx := r.x + r.w * 0.5
	draw_thick_line(g, cx, r.y, cx, r.y + r.h, 1.2, COL_CRT_GRID)

	bar_w := r.w / f32(LOCKIN_BANK_CHANNELS)
	for ch in 0 ..< LOCKIN_BANK_CHANNELS {
		v := f32(clamp(snap.lockin_power[ch], 0.0, 1.0))
		bh := v * (r.h - 32.0)
		bx := r.x + f32(ch) * bar_w
		by := r.y + r.h - 6.0 - bh
		col := COL_AMBER_GREEN if v > 0.72 else (COL_PHOSPHOR if v > 0.35 else COL_PHOSPHOR_DIM)
		draw_fill_rect(g, bx, by, max(bar_w - 0.8, 1.2), bh, col)
	}

	draw_text(g, .XS, r.x + 8, r.y + 6,
		fmt.tprintf("ULTRA-9 %d-THREAD COHERENT LOCK-IN BANK (151 CHANNELS: -150..+150 Hz)", snap.cpu_worker_count),
		COL_TEXT_STENCIL)
	draw_text_right(g, .XS, r.x + r.w - 8, r.y + 6,
		fmt.tprintf("LOCK %+.1f Hz  COH %.0f%%", snap.lockin_peak_hz, snap.lockin_coherence * 100.0),
		COL_AMBER_GREEN if snap.carrier_locked else COL_TEXT_MUTED)
}
