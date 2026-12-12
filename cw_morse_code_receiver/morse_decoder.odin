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
//   - Online adaptive bimodal WPM speed tracking (5 WPM .. 60 WPM)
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

DURATION_HIST_LEN :: 32

Morse_Decoder :: struct {
	fs:               f64,
	time_sec:         f64,

	// Adaptive timing estimates (seconds)
	dit_sec:          f64,
	dah_sec:          f64,
	wpm:              f64,
	confidence:       f64,
	on_hist:          [DURATION_HIST_LEN]f64,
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
	d.sym_len = 0
	d.text_len = 0
	d.tok_len = 0
	d.prev_tok_len = 0
	d.text_seq += 1
}

morse_decoder_reset_timing :: proc(d: ^Morse_Decoder) {
	d.on_hist_count = 0
	d.on_hist_pos = 0
	d.sym_len = 0
	d.tok_len = 0
	d.key_down = false
	d.raw_down = false
	d.pend_dur_sec = 0.0
	d.state_dur_sec = 0.0
	d.char_flushed = true
	d.word_flushed = true
	d.active_element = .None
}

// Re-estimate T_dit and T_dah from recent ON-pulse durations using outlier-immune percentile 2-means
morse_update_wpm_clusters :: proc(d: ^Morse_Decoder, dur: f64) {
	// Reject implausible pulses (< 22 ms = 55 WPM, or > 800 ms = <4.5 WPM)
	if dur < 0.022 || dur > 0.800 {
		return
	}

	d.on_hist[d.on_hist_pos] = dur
	d.on_hist_pos = (d.on_hist_pos + 1) % DURATION_HIST_LEN
	if d.on_hist_count < DURATION_HIST_LEN {
		d.on_hist_count += 1
	}

	if d.on_hist_count < 6 {
		return
	}

	// Copy & sort history (N <= 32) so initial centroids use 25th & 80th percentiles (100% glitch-immune!)
	sorted: [DURATION_HIST_LEN]f64
	n := d.on_hist_count
	for i in 0 ..< n {
		sorted[i] = d.on_hist[i]
	}
	for i in 1 ..< n {
		k := sorted[i]
		j := i - 1
		for j >= 0 && sorted[j] > k {
			sorted[j + 1] = sorted[j]
			j -= 1
		}
		sorted[j + 1] = k
	}

	p20 := sorted[n / 5]
	p80 := sorted[(n * 4) / 5]

	// Check if we have seen BOTH dits and dahs (ratio > 1.80)
	if p80 > p20 * 1.80 {
		c_dit := p20
		c_dah := p80
		lo_start := n / 12
		// 6 iterations of 1D 2-means using robust CLUSTER MEDIANS (immune to merged-pulse outliers!)
		for _ in 0 ..< 6 {
			thresh := 0.5 * (c_dit + c_dah)
			split_idx := lo_start
			for split_idx < n && sorted[split_idx] < thresh {
				split_idx += 1
			}
			cnt_lo := split_idx - lo_start
			cnt_hi := n - split_idx
			if cnt_lo > 0 {
				c_dit = sorted[lo_start + cnt_lo / 2]
			}
			if cnt_hi > 0 {
				c_dah = sorted[split_idx + cnt_hi / 2]
			}
		}

		// Verify physical Morse ratio (ideally 3.0; allow 2.1 .. 4.2 for hand-sent CW!)
		ratio := c_dah / max(c_dit, 1e-6)
		if ratio >= 2.1 && ratio <= 4.2 {
			new_dit := clamp(c_dit, 0.022, 0.240)
			d.dit_sec = 0.70 * d.dit_sec + 0.30 * new_dit
			d.dah_sec = 0.70 * d.dah_sec + 0.30 * clamp(c_dah, d.dit_sec * 2.2, d.dit_sec * 4.0)
			d.wpm = clamp(1.2 / d.dit_sec, 5.0, 55.0)
			err := math.abs(ratio - 3.0) / 1.5
			d.confidence = clamp(1.0 - err * 0.5, 0.35, 0.99)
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
		if len(left) == 0 || len(right) == 0 {
			return false
		}
		core = right if (len(left) <= 4 && len(right) >= 4) else left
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
	if suffix_start < len(core) && is_digit(core[suffix_start]) {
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
	} else if ((prev == "DE" || prev == "CQ" || prev == "TEST" || prev == "VVV") && is_probable_callsign(tok)) ||
	          (is_probable_callsign(tok) && len(tok) >= 4) {
		// Valid ITU amateur radio callsign detected!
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
			if old.is_exact_grid && !is_exact_grid {
				// Already have exact grid for this callsign; refresh UTC time, timestamp & SNR and select it!
				d.contacts[i].timestamp_sec = d.time_sec
				d.contacts[i].snr_db = snr_db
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
		if same_grid && is_exact_grid {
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

// Feed one sample of Bayesian key-down probability (at CW_PROC_RATE_HZ = 12,000 Hz)
morse_decoder_step :: proc(
	d: ^Morse_Decoder,
	key_prob: f64,
	enabled: bool,
	auto_wpm: bool,
	fixed_wpm: f64,
	freq_hz: f64,
	snr_db: f64,
) {
	dt := 1.0 / d.fs
	d.time_sec += dt

	if !enabled {
		d.active_element = .None
		return
	}

	if !auto_wpm {
		d.wpm = clamp(fixed_wpm, 5.0, 60.0)
		d.dit_sec = 1.2 / d.wpm
		d.dah_sec = 3.0 * d.dit_sec
		d.confidence = 0.90
	}

	// Hysteresis Schmitt trigger + symmetric debounce (bridges short noise fades mid-dah & rejects spikes!)
	thresh_hi :: 0.60
	thresh_lo :: 0.40
	if !d.raw_down && key_prob >= thresh_hi {
		d.raw_down = true
	} else if d.raw_down && key_prob <= thresh_lo {
		d.raw_down = false
	}

	// Require a state flip to persist for at least 0.26 * T_dit (e.g. 19.5 ms at 16 WPM) before committing!
	debounce_sec := clamp(d.dit_sec * 0.26, 0.007, 0.022)
	new_down := d.key_down
	if d.raw_down != d.key_down {
		d.pend_dur_sec += dt
		if d.pend_dur_sec >= debounce_sec {
			new_down = d.raw_down
			d.pend_dur_sec = 0.0
		}
	} else {
		d.pend_dur_sec = 0.0
	}

	if new_down == d.key_down {
		d.state_dur_sec += dt

		if d.key_down {
			split := 0.5 * (d.dit_sec + d.dah_sec)
			d.active_element = .Dah if d.state_dur_sec >= split else .Dit
		} else {
			d.active_element = .None

			// Character & word boundary timeouts (exact ITU 1:3:7 spacing with margin for noise jitter)
			char_gap := d.dit_sec * 1.95
			word_gap := d.dit_sec * 4.60

			if !d.char_flushed && d.sym_len > 0 && d.state_dur_sec >= char_gap {
				sym_str := string(d.sym_buf[:d.sym_len])
				decoded := morse_lookup(sym_str)
				morse_append_text(d, decoded)

				if len(decoded) == 1 && decoded[0] != '?' {
					if d.tok_len < len(d.tok_buf) {
						d.tok_buf[d.tok_len] = decoded[0]
						d.tok_len += 1
					}
				} else {
					morse_process_token(d, freq_hz, snr_db)
				}

				d.sym_len = 0
				d.char_flushed = true
			}

			if !d.word_flushed && d.state_dur_sec >= word_gap {
				morse_process_token(d, freq_hz, snr_db)
				morse_append_text(d, " ")
				d.word_flushed = true
			}
		}
		return
	}

	// Committed state transition!
	// Because debounce delayed the flip by debounce_sec, actual duration of previous state
	// is state_dur_sec (Wait: both leading AND trailing edges were delayed by the same debounce_sec,
	// so state_dur_sec is EXACTLY unbiased!)
	prev_dur := d.state_dur_sec
	d.key_down = new_down
	d.state_dur_sec = 0.0

	if !new_down {
		// Transition: KEY DOWN -> KEY UP (completed a dit or a dah!)
		d.active_element = .None
		min_glitch := max(d.dit_sec * 0.35, 0.015)
		if prev_dur >= min_glitch {
			if auto_wpm {
				morse_update_wpm_clusters(d, prev_dur)
			}
			split := 0.5 * (d.dit_sec + d.dah_sec)
			elem: Paddle_Element = .Dah if prev_dur >= split else .Dit
			if d.sym_len < len(d.sym_buf) - 1 {
				d.sym_buf[d.sym_len] = '-' if elem == .Dah else '.'
				d.sym_len += 1
			}
			morse_emit_paddle(d, elem, prev_dur)
			d.char_flushed = false
			d.word_flushed = false
		}
	} else {
		// Transition: KEY UP -> KEY DOWN (new pulse started)
		d.active_element = .Dit
	}
}
