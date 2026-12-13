package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"

// ============================================================================
// ADAPTIVE AUTOMATIC CW (MORSE CODE) DECODER & MAIDENHEAD LOCATOR EXTRACTOR
//
// Features:
//   - Complete ITU-R M.1677-1 International Morse Code table (A-Z, 0-9, punct)
//   - Portuguese & European extended ITU Morse characters (C-cedilla, E-acute, etc.)
//   - Amateur radio prosigns (<AR>, <BT>, <SK>, <KN>, <AS>, <BK>, <SOS>)
//   - Adaptive mark and space WPM tracking (5 WPM .. 60 WPM)
//   - Hysteresis noise/fade rejection & Farnsworth spacing support
//   - Real-time Double-Paddle Iambic Key event emitter (DIT = left, DAH = right)
//   - Real-time Callsign & Maidenhead Grid Locator parser (4-char and 6-char)
//     automatically plotting curved Lisbon great-circle paths on the World Map!
// ============================================================================

Morse_Entry :: struct {
	code: string,
	text: string,
}

MORSE_TABLE := [?]Morse_Entry {
	// Letters A-Z
	{".-",    "A"}, {"-...",  "B"}, {"-.-.",  "C"}, {"-..",   "D"},
	{".",     "E"}, {"..-.",  "F"}, {"--.",   "G"}, {"....",  "H"},
	{"..",    "I"}, {".---",  "J"}, {"-.-",   "K"}, {".-..",  "L"},
	{"--",    "M"}, {"-.",    "N"}, {"---",   "O"}, {".--.",  "P"},
	{"--.-",  "Q"}, {".-.",   "R"}, {"...",   "S"}, {"-",     "T"},
	{"..-",   "U"}, {"...-",  "V"}, {".--",   "W"}, {"-..-",  "X"},
	{"-.--",  "Y"}, {"--..",  "Z"},

	// Digits 0-9
	{"-----", "0"}, {".----", "1"}, {"..---", "2"}, {"...--", "3"},
	{"....-", "4"}, {".....", "5"}, {"-....", "6"}, {"--...", "7"},
	{"---..", "8"}, {"----.", "9"},

	// Punctuation & Amateur Radio symbols
	{".-.-.-", "."}, {"--..--", ","}, {"..--..", "?"}, {".----.", "'"},
	{"-.-.--", "!"}, {"-..-.",  "/"}, {"-.--.",  "("}, {"-.--.-", ")"},
	{".-...",  "&"}, {"---...", ":"}, {"-.-.-.", ";"}, {"-...-",  "="},
	{".-.-.",  "+"}, {"-....-", "-"}, {"..--.-", "_"}, {".-..-.", "\""},
	{".--.-.", "@"},

	// Prosigns
	{"...-.-",  "<SK>"},
	{"...-.",   "<SN>"},
	{"-...-.-", "<BK>"},
	{"...---...", "<SOS>"},

	// Portuguese & European ITU extended characters (rendered ASCII-safe for WWII teletype)
	{"-.-..",   "C"}, // C-cedilla (Ç)
	{"..-..",   "E"}, // E-acute (É)
	{".--.-",   "A"}, // A-grave/ring (À/Å)
	{"--.--",   "N"}, // N-tilde (Ñ)
	{"---.",    "O"}, // O-umlaut/tilde (Ó/Ö)
	{"..--",    "U"}, // U-umlaut (Ü)
	{"----",    "CH"},
}

morse_lookup :: proc(code: string) -> string {
	for e in MORSE_TABLE {
		if e.code == code {
			return e.text
		}
	}
	return "?"
}

// Lookup Morse pattern for a character (used by HF CW Simulator & self-tests!)
char_to_morse :: proc(ch: u8) -> string {
	c := ch
	if c >= 'a' && c <= 'z' {
		c = c - 'a' + 'A'
	}
	for e in MORSE_TABLE {
		if len(e.text) == 1 && e.text[0] == c {
			return e.code
		}
	}
	return ""
}

DURATION_HIST_LEN :: 16

Morse_Decoder :: struct {
	fs:               f64,
	time_sec:         f64,

	// Adaptive timing estimates (seconds)
	dit_sec:          f64,
	dah_sec:          f64,
	wpm:              f64,
	confidence:       f64,
	on_hist:          [DURATION_HIST_LEN]f64,
	off_hist:         [DURATION_HIST_LEN]f64,
	pending:          int,
	spacing:          f64,
	gap_count:        int,
	disabled:         bool,
	on_hist_count:    int,
	on_hist_pos:      int,

	// Hysteresis key state machine with symmetric de-glitching & fade-bridging
	key_down:         bool,
	raw_down:         bool,
	pend_dur_sec:     f64,
	state_dur_sec:    f64,
	char_flushed:     bool,
	word_flushed:     bool,
	active_element:   Paddle_Element,

	// Current Morse symbol buffer (dots & dashes)
	sym_buf:          [16]u8,
	sym_len:          int,

	// Decoded rolling teletype text buffer
	text_buf:         [MAX_DECODED_CHARS]u8,
	text_len:         int,
	text_seq:         u64,

	// Token parser for Callsigns & Maidenhead Grid Locators
	tok_buf:          [32]u8,
	tok_len:          int,
	prev_tok_buf:     [32]u8,
	prev_tok_len:     int,
	last_call_buf:    [16]u8,
	last_call_len:    int,
	last_grid_buf:    [8]u8,
	last_grid_len:    int,

	// Paddle event ring for smooth WWII double-paddle animation
	paddle_events:    [MAX_PADDLE_EVENTS]Paddle_Event,
	paddle_write_idx: u64,

	// Map contact list populated whenever a Maidenhead grid cell or callsign is decoded!
	contacts:             [MAX_MAP_CONTACTS]Map_Contact,
	contact_count:        int,
	selected_contact:     int,

	// One-shot pending callsign handoff to async online official registry lookup thread
	pending_lookup_buf:   [16]u8,
	pending_lookup_len:   int,
	pending_lookup_ready: bool,
}

morse_decoder_init :: proc(fs: f64 = CW_PROC_RATE_HZ) -> Morse_Decoder {
	d := Morse_Decoder {
		fs               = fs,
		spacing          = 1,
		dit_sec          = 0.060, // 20 WPM default (T_dit = 1.2 / 20 = 0.060 s)
		dah_sec          = 0.180,
		wpm              = 20.0,
		confidence       = 0.0,
		char_flushed     = true,
		word_flushed     = true,
		selected_contact = -1,
	}
	return d
}

morse_decoder_clear_text :: proc(d: ^Morse_Decoder) {
	morse_decoder_reset_timing(d)
	d.text_len = 0
	d.text_seq += 1
}

morse_decoder_reset_timing :: proc(d: ^Morse_Decoder) {
	d.on_hist_count, d.on_hist_pos, d.pending = 0, 0, 0
	d.sym_len, d.tok_len, d.prev_tok_len = 0, 0, 0
	d.last_call_len, d.last_grid_len = 0, 0
	d.pending_lookup_ready = false
	d.key_down, d.raw_down = false, false
	d.pend_dur_sec, d.state_dur_sec = 0, 0
	d.char_flushed, d.word_flushed = true, true
	d.active_element = .None
	d.dit_sec, d.dah_sec, d.wpm = 0.06, 0.18, 20
	d.confidence, d.spacing = 0, 1
	d.gap_count = 0
}

// Score recent marks AND the following spaces. A row of dashes has no
// short marks but still has one-unit spaces. Cap individual residuals so a
// single static crash or missed edge cannot set the speed.
morse_fit_clock :: proc(d: ^Morse_Decoder) {
	n := d.on_hist_count
	if n < 2 { return }
	best, best_wpm := 1.0e30, d.wpm
	for half_wpm in 10 ..= 120 {
		wpm := 0.5 * f64(half_wpm)
		u := 1.2 / wpm
		score := 0.0
		for j in 0 ..< n {
			k := (d.on_hist_pos - 1 - j + DURATION_HIST_LEN) % DURATION_HIST_LEN
			m := d.on_hist[k] / u
			mark_err := min(math.abs(m-1), math.abs(m-3)*0.6)
			cost := min(mark_err * mark_err, 0.65)
			if g := d.off_hist[k] / u; g > 0 {
				// Extra character and word spacing is allowed (Farnsworth).
				space_err := min(math.abs(g-1), math.abs(g-3)*0.55)
				cost += min(space_err*space_err, 0.10 if g > 3 else 0.50)
				if g >= 2 { cost += 0.04 }
			}
			score += cost * (1.0 if j < 6 else 0.35)
		}
		if n >= 5 { score += min(math.abs(wpm/d.wpm-1), 1.0)*0.2 }
		if score < best { best, best_wpm = score, wpm }
	}
	d.wpm = best_wpm
	d.dit_sec = 1.2 / d.wpm
	d.dah_sec = 3*d.dit_sec
	d.confidence = clamp(1 - best / (0.25*f64(n)), 0, 1) * min(1.0, f64(n)/8)
}

morse_finish_char :: proc(d: ^Morse_Decoder, freq_hz, snr_db: f64) {
	if d.char_flushed || d.sym_len == 0 { return }
	decoded := morse_lookup(string(d.sym_buf[:d.sym_len]))
	morse_append_text(d, decoded)
	d.sym_len, d.char_flushed = 0, true
	if len(decoded) == 1 && ((decoded[0] >= 'A' && decoded[0] <= 'Z') ||
	   (decoded[0] >= '0' && decoded[0] <= '9') || decoded[0] == '/') {
		if d.tok_len < len(d.tok_buf) {
			d.tok_buf[d.tok_len] = decoded[0]
			d.tok_len += 1
		}
	} else {
		morse_process_token(d, freq_hz, snr_db)
	}
}

morse_check_gap :: proc(d: ^Morse_Decoder, gap, freq_hz, snr_db: f64, complete: bool) {
	units := gap / d.dit_sec
	if units < 1.95 { return }
	morse_finish_char(d, freq_hz, snr_db)
	if d.word_flushed { return }
	// Compact contest exchanges can leave only five units between
	// words. Decide using the previous spacing estimate, before a long
	// gap can teach the decoder to join two calls. Keep the wider
	// threshold while acquiring or when Farnsworth spacing is evident.
	word_gap := 4.9*d.spacing
	if d.gap_count == 0 {
		word_gap = 6.0
	} else if d.spacing < 1.15 {
		word_gap = 4.25*d.spacing
	}
	if units >= word_gap {
		morse_process_token(d, freq_hz, snr_db)
		morse_append_text(d, " ")
		d.word_flushed = true
		return
	}
	// Learn the character spacing independently. Only use completed gaps,
	// never a word pause or an idle receiver as a clock reference.
	if complete {
		scale := clamp(units/3, 1.0, 3.0)
		d.spacing += (scale-d.spacing) * (1.0 if d.gap_count == 0 else 0.25)
		d.gap_count += 1
	}
}

// Hold only the first few marks while the clock is ambiguous. Replay them
// in order once the spacing is known, including their original boundaries.
morse_emit_pending :: proc(d: ^Morse_Decoder, freq_hz, snr_db: f64) {
	for d.pending > 0 {
		k := (d.on_hist_pos - d.pending + DURATION_HIST_LEN) % DURATION_HIST_LEN
		d.pending -= 1
		dur := d.on_hist[k]
		if dur < d.dit_sec*0.36 || dur > d.dit_sec*4.8 { continue }
		elem: Paddle_Element = .Dah if dur >= 2*d.dit_sec else .Dit
		if d.sym_len < len(d.sym_buf) {
			d.sym_buf[d.sym_len] = '-' if elem == .Dah else '.'
			d.sym_len += 1
		}
		morse_emit_paddle(d, elem, dur)
		d.char_flushed, d.word_flushed = false, false
		if d.off_hist[k] > 0 {
			morse_check_gap(d, d.off_hist[k], freq_hz, snr_db, true)
		}
	}
}

morse_append_text :: proc(d: ^Morse_Decoder, s: string) {
	for b in transmute([]u8)s {
		if d.text_len >= MAX_DECODED_CHARS - 2 {
			// Keep newest 75% of rolling buffer
			keep := (MAX_DECODED_CHARS * 3) / 4
			shift := d.text_len - keep
			for i in 0 ..< keep {
				d.text_buf[i] = d.text_buf[i + shift]
			}
			d.text_len = keep
		}
		d.text_buf[d.text_len] = b
		d.text_len += 1
	}
	d.text_seq += 1
}

// Check if token strictly matches amateur radio callsign structure (e.g. CT1ABC, W1AW, JA1XYZ, 4U1UN, OH2B, DL3KWR/P)
// Rejects band/power/RST tokens like "10M", "100W", "5NN", "599", "TEST", and Maidenhead locators.
is_probable_callsign :: proc(tok: string) -> bool {
	if len(tok) < 3 || len(tok) > 12 {
		return false
	}
	// Reject Maidenhead grids or pure numbers
	if is_valid_maidenhead(tok) {
		return false
	}
	// Reject common CW abbreviations & Q-codes
	if tok == "CQ" || tok == "DE" || tok == "QTH" || tok == "LOC" || tok == "GRID" ||
	   tok == "RST" || tok == "599" || tok == "5NN" || tok == "59N" || tok == "57N" ||
	   tok == "PSE" || tok == "TEST" || tok == "AR" || tok == "SK" || tok == "KN" ||
	   tok == "BT" || tok == "TU" || tok == "73" || tok == "88" || tok == "K" ||
	   tok == "BK" || tok == "CFM" || tok == "QRZ" || tok == "QSL" || tok == "QRM" ||
	   tok == "QRN" || tok == "QSB" || tok == "QRP" || tok == "VVV" || tok == "DX" {
		return false
	}

	// Validate core callsign portion (handle portable slashes like CT/DL1ABC or W1AW/P)
	core := tok
	slash := strings.index_byte(tok, '/')
	if slash >= 0 {
		left  := tok[:slash]
		right := tok[slash + 1:]
		if len(left) == 0 || len(right) == 0 || strings.index_byte(right, '/') >= 0 {
			return false
		}
		if len(left) <= 4 && len(right) >= 4 {
			core = right
		} else if len(right) > 3 {
			return false
		}
		for c in transmute([]u8)tok {
			if c != '/' && !(c >= 'A' && c <= 'Z') && !(c >= '0' && c <= '9') { return false }
		}
	}

	if len(core) < 3 || len(core) > 8 {
		return false
	}

	// Every character must be A-Z or 0-9
	for i in 0 ..< len(core) {
		c := core[i]
		if !((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
			return false
		}
	}

	// Must match standard ITU amateur callsign format:
	//   [A-Z][0-9][A-Z]+       (e.g. W1AW, G3XYZ, F5ABC)
	//   [A-Z][A-Z][0-9][A-Z]+  (e.g. OH2B, CS3B, CT1ABC, JA2IGY)
	//   [0-9][A-Z][0-9][A-Z]+  (e.g. 4U1UN, 4X6TU, 5Z4B, 9A1A, 2E0ABC)
	is_alpha :: proc(c: u8) -> bool { return c >= 'A' && c <= 'Z' }
	is_digit :: proc(c: u8) -> bool { return c >= '0' && c <= '9' }

	suffix_start := -1
	if is_alpha(core[0]) && is_digit(core[1]) {
		suffix_start = 2
	} else if len(core) >= 4 && is_alpha(core[0]) && is_alpha(core[1]) && is_digit(core[2]) {
		suffix_start = 3
	} else if len(core) >= 4 && is_digit(core[0]) && is_alpha(core[1]) && is_digit(core[2]) {
		suffix_start = 3
	} else {
		return false
	}

	// Optional second digit in special event calls (e.g. TM100CW)
	for suffix_start < len(core) && suffix_start < 5 && is_digit(core[suffix_start]) {
		suffix_start += 1
	}
	if suffix_start >= len(core) || (len(core) - suffix_start) > 4 {
		return false
	}
	// Suffix must be 1..4 letters!
	for i in suffix_start ..< len(core) {
		if !is_alpha(core[i]) {
			return false
		}
	}

	// Final verification: must map to a valid ITU / DXCC prefix allocation!
	_, _, valid_itu := callsign_to_origin(tok)
	return valid_itu
}

// Called when a complete word token is finished (on word space or newline)
morse_process_token :: proc(d: ^Morse_Decoder, freq_hz: f64, snr_db: f64) {
	if d.tok_len == 0 {
		return
	}
	tok := string(d.tok_buf[:d.tok_len])
	prev := string(d.prev_tok_buf[:d.prev_tok_len])

	// 1. Check for exact Maidenhead Grid Locator (4-char like FN31 or 6-char like IM58kr / JO62QM)
	if is_valid_maidenhead(tok) {
		d.last_grid_len = min(len(tok), len(d.last_grid_buf))
		for i in 0 ..< d.last_grid_len {
			d.last_grid_buf[i] = tok[i]
		}
		call_str := string(d.last_call_buf[:d.last_call_len])
		register_map_contact(d, tok, call_str, freq_hz, snr_db, true)
	} else if is_probable_callsign(tok) &&
	          (prev == "DE" || prev == "CQ" || prev == "TEST" || prev == "VVV" ||
	           prev == tok || (len(tok) >= 4 && d.confidence >= 0.55)) {
		// Valid ITU amateur radio callsign detected!
		if tok != string(d.last_call_buf[:d.last_call_len]) { d.last_grid_len = 0 }
		d.last_call_len = min(len(tok), len(d.last_call_buf))
		for i in 0 ..< d.last_call_len {
			d.last_call_buf[i] = tok[i]
		}
		// Immediately plot the station's TX Origin on the World Map from its ITU/IBP prefix!
		// (If the message later contains an exact Maidenhead grid cell, or the background official
		//  registry lookup returns registered city/coords, it upgrades automatically!)
		orig_grid, orig_region, ok_orig := callsign_to_origin(tok)
		if ok_orig {
			register_map_contact(d, orig_grid, tok, freq_hz, snr_db, false, orig_region)
		}
		// Queue async reverse city/location lookup against official internet callsign registries!
		d.pending_lookup_len = min(len(tok), len(d.pending_lookup_buf))
		for i in 0 ..< d.pending_lookup_len {
			d.pending_lookup_buf[i] = tok[i]
		}
		d.pending_lookup_ready = true
	}

	// Save current token as previous token and reset
	d.prev_tok_len = d.tok_len
	for i in 0 ..< d.tok_len {
		d.prev_tok_buf[i] = d.tok_buf[i]
	}
	d.tok_len = 0
}

// Add or update a decoded Maidenhead or ITU-Callsign contact on the World Map
register_map_contact :: proc(
	d: ^Morse_Decoder,
	grid: string,
	callsign: string,
	freq_hz: f64,
	snr_db: f64,
	is_exact_grid: bool = true,
	override_region: string = "",
) {
	lat, lon, lat_min, lat_max, lon_min, lon_max, ok := maidenhead_to_latlon(grid)
	if !ok {
		return
	}
	dist_km, az_deg := great_circle_distance_bearing(LISBON_LAT_DEG, LISBON_LON_DEG, lat, lon)
	lp_km := max(2.0 * math.PI * EARTH_RADIUS_KM - dist_km, 0.0)
	lp_az := math.mod(az_deg + 180.0, 360.0)

	mc := Map_Contact {
		lat_deg       = lat,
		lon_deg       = lon,
		cell_lat_min  = lat_min,
		cell_lat_max  = lat_max,
		cell_lon_min  = lon_min,
		cell_lon_max  = lon_max,
		distance_km   = dist_km,
		distance_nm   = dist_km / 1.852,
		distance_mi   = dist_km / 1.609344,
		azimuth_deg   = az_deg,
		long_path_km  = lp_km,
		long_path_az  = lp_az,
		freq_hz       = freq_hz,
		snr_db        = snr_db,
		timestamp_sec = d.time_sec,
		is_exact_grid = is_exact_grid,
		active        = true,
	}

	src_name := "MAIDENHEAD" if is_exact_grid else ("IBP BEACON" if (len(override_region) > 0 && strings.contains(override_region, "IBP BCN")) else "ITU PREFIX")
	mc.reg_source_len = min(len(src_name), len(mc.reg_source_buf))
	for i in 0 ..< mc.reg_source_len {
		mc.reg_source_buf[i] = src_name[i]
	}

	// Copy normalized grid string (e.g. "PM95" or "IM58kr")
	mc.grid_len = min(len(grid), len(mc.grid_buf))
	for i in 0 ..< mc.grid_len {
		c := grid[i]
		if i < 2 && c >= 'a' && c <= 'z' { c = c - 'a' + 'A' }
		if i >= 4 && c >= 'A' && c <= 'Z' { c = c - 'A' + 'a' }
		mc.grid_buf[i] = c
	}

	// Copy callsign (or default "CW STN")
	cs := callsign if len(callsign) > 0 else "CW STN"
	mc.call_len = min(len(cs), len(mc.call_buf))
	for i in 0 ..< mc.call_len {
		mc.call_buf[i] = cs[i]
	}

	// Stamp exact real-time UTC wall clock time & date when contact was decoded!
	now_utc := time.now()
	y_u, m_u, d_u := time.date(now_utc)
	hh_u, mm_u, ss_u := time.clock_from_time(now_utc)
	time_s := fmt.tprintf("%02d:%02d:%02d UTC", hh_u, mm_u, ss_u)
	date_s := fmt.tprintf("%04d-%02d-%02d", y_u, int(m_u), d_u)
	mc.utc_unix_sec = time.to_unix_seconds(now_utc)
	mc.utc_time_len = min(len(time_s), len(mc.utc_time_buf))
	for i in 0 ..< mc.utc_time_len {
		mc.utc_time_buf[i] = time_s[i]
	}
	mc.utc_date_len = min(len(date_s), len(mc.utc_date_buf))
	for i in 0 ..< mc.utc_date_len {
		mc.utc_date_buf[i] = date_s[i]
	}

	// Resolve exact nearest world city & country via Haversine spherical distance!
	near_city, near_country, _ := nearest_city_and_country(lat, lon)
	mc.city_len = min(len(near_city), len(mc.city_buf))
	for i in 0 ..< mc.city_len {
		mc.city_buf[i] = near_city[i]
	}
	mc.country_len = min(len(near_country), len(mc.country_buf))
	for i in 0 ..< mc.country_len {
		mc.country_buf[i] = near_country[i]
	}

	// Format clean "NEAREST CITY, COUNTRY" display string (avoiding duplicate e.g. "HONG KONG, HONG KONG")
	full_loc: string
	if strings.equal_fold(near_city, near_country) {
		full_loc = near_city
	} else {
		full_loc = fmt.tprintf("%s, %s", near_city, near_country)
	}
	if len(override_region) > 0 && strings.contains(override_region, "IBP BCN") {
		full_loc = fmt.tprintf("%s (IBP)", full_loc)
	}
	mc.region_len = min(len(full_loc), len(mc.region_buf))
	for i in 0 ..< mc.region_len {
		mc.region_buf[i] = full_loc[i]
	}

	// Check if same callsign OR same grid already exists:
	// - Never let a coarse prefix lookup downgrade an already-decoded exact Maidenhead grid for the same call!
	// - DO let an exact Maidenhead grid upgrade an existing prefix entry for that callsign!
	g_new := string(mc.grid_buf[:mc.grid_len])
	c_new := string(mc.call_buf[:mc.call_len])
	for i in 0 ..< d.contact_count {
		old := d.contacts[i]
		g_old := string(old.grid_buf[:old.grid_len])
		c_old := string(old.call_buf[:old.call_len])
		same_call := len(callsign) > 0 && strings.equal_fold(c_old, c_new)
		same_grid := strings.equal_fold(g_old, g_new)
		if same_call {
			if (old.is_exact_grid || old.is_online_reg) && !is_exact_grid {
				// Already have exact grid for this callsign; refresh UTC time, timestamp & SNR and select it!
				d.contacts[i].timestamp_sec = d.time_sec
				d.contacts[i].snr_db = snr_db
				d.contacts[i].freq_hz = freq_hz
				d.contacts[i].utc_unix_sec = mc.utc_unix_sec
				d.contacts[i].utc_time_buf = mc.utc_time_buf
				d.contacts[i].utc_time_len = mc.utc_time_len
				d.contacts[i].utc_date_buf = mc.utc_date_buf
				d.contacts[i].utc_date_len = mc.utc_date_len
				d.selected_contact = i
				return
			}
			d.contacts[i] = mc
			d.selected_contact = i
			return
		}
		if same_grid && is_exact_grid && c_old == "CW STN" {
			d.contacts[i] = mc
			d.selected_contact = i
			return
		}
	}

	if d.contact_count < MAX_MAP_CONTACTS {
		d.contacts[d.contact_count] = mc
		d.selected_contact = d.contact_count
		d.contact_count += 1
	} else {
		// Shift left and append newest at end
		for i in 0 ..< MAX_MAP_CONTACTS - 1 {
			d.contacts[i] = d.contacts[i + 1]
		}
		d.contacts[MAX_MAP_CONTACTS - 1] = mc
		d.selected_contact = MAX_MAP_CONTACTS - 1
	}
}

// Upgrade an existing World Map contact with verified official internet registry City, Country & Coordinates!
morse_apply_online_lookup :: proc(d: ^Morse_Decoder, res_in: Callsign_Online_Result) {
	res := res_in
	if !res.found || res.call_len == 0 {
		return
	}
	target_call := string(res.call_buf[:res.call_len])
	city_s      := string(res.city_buf[:res.city_len])
	state_s     := string(res.state_buf[:res.state_len])
	ctry_s      := string(res.country_buf[:res.country_len])
	src_s       := string(res.source_buf[:res.source_len])
	grid_s      := string(res.grid_buf[:res.grid_len])

	for i in 0 ..< d.contact_count {
		mc := &d.contacts[i]
		san_buf: [16]u8
		mc_san := sanitize_callsign_for_registry(string(mc.call_buf[:mc.call_len]), &san_buf)
		if !strings.equal_fold(mc_san, target_call) {
			continue
		}

		// A portable operation may be far from the registered address.
		if mc.is_exact_grid {
			if !res.has_latlon { continue }
			km, _ := great_circle_distance_bearing(mc.lat_deg, mc.lon_deg, res.lat_deg, res.lon_deg)
			if km >= 250 { continue }
		}
		mc.is_online_reg = true
		mc.reg_source_len = min(len(src_s), len(mc.reg_source_buf))
		for k in 0 ..< mc.reg_source_len { mc.reg_source_buf[k] = src_s[k] }

		// Format official registered "CITY, STATE, COUNTRY" or "CITY, COUNTRY"
		full_loc: string
		if len(city_s) > 0 {
			mc.city_len = min(len(city_s), len(mc.city_buf))
			for k in 0 ..< mc.city_len { mc.city_buf[k] = city_s[k] }
		}
		if len(ctry_s) > 0 {
			mc.country_len = min(len(ctry_s), len(mc.country_buf))
			for k in 0 ..< mc.country_len { mc.country_buf[k] = ctry_s[k] }
		}

		use_city := string(mc.city_buf[:mc.city_len])
		use_ctry := string(mc.country_buf[:mc.country_len])
		if len(use_city) > 0 && len(state_s) > 0 && len(state_s) <= 3 && strings.equal_fold(use_ctry, "USA") {
			full_loc = fmt.tprintf("%s, %s, USA", use_city, state_s)
		} else if len(use_city) > 0 && len(use_ctry) > 0 && !strings.equal_fold(use_city, use_ctry) {
			full_loc = fmt.tprintf("%s, %s", use_city, use_ctry)
		} else if len(use_city) > 0 {
			full_loc = use_city
		} else {
			full_loc = use_ctry
		}

		// Update coordinates & Lisbon great-circle path if station didn't transmit an explicit on-air grid
		// (OR if the on-air grid matches the registry location within 250 km!)
		if res.has_latlon {
			dist_diff, _ := great_circle_distance_bearing(mc.lat_deg, mc.lon_deg, res.lat_deg, res.lon_deg)
			if !mc.is_exact_grid || dist_diff < 250.0 {
				if !mc.is_exact_grid {
					mc.lat_deg = res.lat_deg
					mc.lon_deg = res.lon_deg
					if is_valid_maidenhead(grid_s) {
						_, _, lmin, lmax, omin, omax, gok := maidenhead_to_latlon(grid_s)
						if gok {
							mc.cell_lat_min = lmin
							mc.cell_lat_max = lmax
							mc.cell_lon_min = omin
							mc.cell_lon_max = omax
						}
						mc.grid_len = min(len(grid_s), len(mc.grid_buf))
						for k in 0 ..< mc.grid_len { mc.grid_buf[k] = grid_s[k] }
					}
					dist_km, az_deg := great_circle_distance_bearing(LISBON_LAT_DEG, LISBON_LON_DEG, mc.lat_deg, mc.lon_deg)
					mc.distance_km  = dist_km
					mc.distance_nm  = dist_km / 1.852
					mc.distance_mi  = dist_km / 1.609344
					mc.azimuth_deg  = az_deg
					mc.long_path_km = max(2.0 * math.PI * EARTH_RADIUS_KM - dist_km, 0.0)
					mc.long_path_az = math.mod(az_deg + 180.0, 360.0)
				}
				if len(full_loc) > 0 {
					mc.region_len = min(len(full_loc), len(mc.region_buf))
					for k in 0 ..< mc.region_len { mc.region_buf[k] = full_loc[k] }
				}
			}
		} else if !mc.is_exact_grid && len(full_loc) > 0 {
			mc.region_len = min(len(full_loc), len(mc.region_buf))
			for k in 0 ..< mc.region_len { mc.region_buf[k] = full_loc[k] }
		}
	}
}

morse_emit_paddle :: proc(d: ^Morse_Decoder, elem: Paddle_Element, dur_s: f64) {
	idx := d.paddle_write_idx % MAX_PADDLE_EVENTS
	d.paddle_events[idx] = Paddle_Event {
		elem        = elem,
		duration_s  = dur_s,
		timestamp_s = d.time_sec,
	}
	d.paddle_write_idx += 1
}

// Feed a soft key decision. Timestamp each accepted edge at the start of
// the candidate run, even if the debounce length changes with speed.
morse_decoder_step :: proc(
	d: ^Morse_Decoder, key_prob: f64, enabled, auto_wpm: bool, fixed_wpm, freq_hz, snr_db: f64,
) {
	dt := 1.0 / d.fs
	d.time_sec += dt
	if !enabled {
		if !d.disabled {
			morse_decoder_reset_timing(d)
			d.disabled = true
		}
		return
	}
	d.disabled = false
	if !auto_wpm {
		d.wpm = clamp(fixed_wpm, 5, 60)
		d.dit_sec = 1.2 / d.wpm
		d.dah_sec = 3*d.dit_sec
	}
	if key_prob >= 0.60 { d.raw_down = true }
	if key_prob <= 0.40 { d.raw_down = false }
	if d.raw_down != d.key_down {
		d.pend_dur_sec += dt
	} else {
		d.pend_dur_sec = 0
	}

	acquiring := auto_wpm && d.on_hist_count < 4
	debounce := 0.006 if acquiring else clamp(d.dit_sec * 0.27, 0.006, 0.040)
	if acquiring && d.key_down { debounce = clamp(0.08*d.state_dur_sec, 0.006, 0.026) }
	d.state_dur_sec += dt
	if d.pend_dur_sec < debounce {
		if d.key_down {
			if d.state_dur_sec >= 2*d.dit_sec { d.active_element = .Dah }
		} else if !d.raw_down {
			if d.pending > 0 && d.state_dur_sec >= max(0.30, 2*d.dit_sec) {
				morse_emit_pending(d, freq_hz, snr_db)
			}
			if d.pending == 0 && !d.word_flushed {
				morse_check_gap(d, d.state_dur_sec, freq_hz, snr_db, false)
			}
			if d.on_hist_count > 0 && d.state_dur_sec > max(4.0, 12*d.dit_sec*d.spacing) {
				morse_decoder_reset_timing(d)
			}
		}
		return
	}

	duration := d.state_dur_sec - d.pend_dur_sec
	d.state_dur_sec = d.pend_dur_sec
	d.pend_dur_sec = 0
	d.key_down = d.raw_down
	d.active_element = .Dit if d.key_down else .None
	if d.key_down {
		if d.on_hist_count > 0 {
			last := (d.on_hist_pos + DURATION_HIST_LEN - 1) % DURATION_HIST_LEN
			d.off_hist[last] = duration
			if d.pending == 0 { morse_check_gap(d, duration, freq_hz, snr_db, true) }
		}
		return
	}

	if duration < 0.010 || duration > 0.95 { return }
	d.on_hist[d.on_hist_pos] = duration
	d.off_hist[d.on_hist_pos] = 0
	d.on_hist_pos = (d.on_hist_pos + 1) % DURATION_HIST_LEN
	d.on_hist_count = min(d.on_hist_count+1, DURATION_HIST_LEN)
	d.pending += 1
	if auto_wpm {
		morse_fit_clock(d)
	} else {
		u := duration/d.dit_sec
		match := 1 - min(1.0, math.abs(u-1), math.abs(u-3)*0.6)
		d.confidence += 0.25*(match-d.confidence)
	}
	if !auto_wpm || d.on_hist_count >= 4 { morse_emit_pending(d, freq_hz, snr_db) }
}
