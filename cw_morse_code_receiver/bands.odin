package main

import "core:math"

// ============================================================================
// WORLD & PORTUGUESE (ANACOM / IARU REGION 1) AMATEUR RADIO CW BANDS
// Covers LF, MF, HF, VHF, and UHF amateur bands across ITU Regions 1, 2, 3,
// including Portugal-specific allocations such as 60m WRC-15 and 4m (70 MHz).
// ============================================================================

Band_Marker :: struct {
	freq_hz: f64,
	label:   string,
}

CW_Band :: struct {
	name:             string,   // Short button name, e.g. "40m"
	full_name:        string,   // Descriptive title
	cw_start_hz:      f64,      // CW sub-band start (Hz)
	cw_end_hz:        f64,      // CW sub-band end (Hz)
	full_band_start:  f64,      // Full amateur allocation start in Portugal / R1
	full_band_end:    f64,      // Full amateur allocation end in Portugal / R1
	center_hz:        f64,      // Default LO center frequency for the CW band
	default_tune_hz:  f64,      // Starting tune frequency
	pt_notes:         string,   // Portugal ANACOM & IARU R1/R2/R3 notes
	is_pt_special:    bool,     // Highlighted Portuguese / Region 1 special band
	recommend_hdr:    bool,     // Recommend RSPdx HDR mode (< 2 MHz)
	markers:          [4]Band_Marker,
	marker_count:     int,
}

NUM_AMATEUR_BANDS :: 18

AMATEUR_CW_BANDS := [NUM_AMATEUR_BANDS]CW_Band {
	// 0: 2200m LF Band
	{
		name            = "2200m",
		full_name       = "2200m LF CW (135.7 - 137.8 kHz)",
		cw_start_hz     = 135_700.0,
		cw_end_hz       = 137_800.0,
		full_band_start = 135_700.0,
		full_band_end   = 137_800.0,
		center_hz       = 136_750.0,
		default_tune_hz = 136_500.0,
		pt_notes        = "PT ANACOM / ITU ALL: 135.7-137.8 kHz (1W EIRP, QRSS/CW)",
		is_pt_special   = false,
		recommend_hdr   = true,
		markers         = {
			{136_000.0, "CW"},
			{136_172.0, "QRSS"},
			{137_400.0, "SLOW"},
			{},
		},
		marker_count    = 3,
	},
	// 1: 630m MF Band
	{
		name            = "630m",
		full_name       = "630m MF CW (472 - 479 kHz)",
		cw_start_hz     = 472_000.0,
		cw_end_hz       = 479_000.0,
		full_band_start = 472_000.0,
		full_band_end   = 479_000.0,
		center_hz       = 475_500.0,
		default_tune_hz = 474_200.0,
		pt_notes        = "PT ANACOM / ITU ALL: 472-479 kHz (1W EIRP, CW 472-475 kHz)",
		is_pt_special   = false,
		recommend_hdr   = true,
		markers         = {
			{472_500.0, "CW DX"},
			{474_200.0, "CALL"},
			{476_000.0, "QRSS"},
			{},
		},
		marker_count    = 3,
	},
	// 2: 160m Top Band
	{
		name            = "160m",
		full_name       = "160m TOP BAND CW (1.810 - 1.838 MHz)",
		cw_start_hz     = 1_810_000.0,
		cw_end_hz       = 1_838_000.0,
		full_band_start = 1_810_000.0,
		full_band_end   = 1_850_000.0,
		center_hz       = 1_824_000.0,
		default_tune_hz = 1_822_500.0,
		pt_notes        = "PT ANACOM: 1.810-1.850 MHz | R2: 1.800-2.000 | CW 1.810-1.838",
		is_pt_special   = false,
		recommend_hdr   = true,
		markers         = {
			{1_815_000.0, "DX"},
			{1_822_500.0, "CW"},
			{1_830_000.0, "QRP"},
			{1_836_000.0, "QRP2"},
		},
		marker_count    = 4,
	},
	// 3: 80m Band
	{
		name            = "80m",
		full_name       = "80m HF CW (3.500 - 3.570 MHz)",
		cw_start_hz     = 3_500_000.0,
		cw_end_hz       = 3_570_000.0,
		full_band_start = 3_500_000.0,
		full_band_end   = 3_800_000.0,
		center_hz       = 3_535_000.0,
		default_tune_hz = 3_525_000.0,
		pt_notes        = "PT ANACOM / R1: 3.500-3.800 | CW 3.500-3.570 | QRP 3.560",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{3_505_000.0, "DX"},
			{3_525_000.0, "CALL"},
			{3_555_000.0, "QRS"},
			{3_560_000.0, "QRP"},
		},
		marker_count    = 4,
	},
	// 4: 60m Band (Portugal ANACOM WRC-15)
	{
		name            = "60m PT",
		full_name       = "60m WRC-15 CW (5.3515 - 5.3665 MHz)",
		cw_start_hz     = 5_351_500.0,
		cw_end_hz       = 5_366_500.0,
		full_band_start = 5_351_500.0,
		full_band_end   = 5_366_500.0,
		center_hz       = 5_359_000.0,
		default_tune_hz = 5_353_000.0,
		pt_notes        = "PT ANACOM WRC-15: 5.3515-5.3665 MHz (15W EIRP) | CW 5.3515-5.354",
		is_pt_special   = true,
		recommend_hdr   = false,
		markers         = {
			{5_352_000.0, "CW"},
			{5_353_000.0, "PT CW"},
			{5_354_000.0, "TOP"},
			{},
		},
		marker_count    = 3,
	},
	// 5: 40m Band (Primary Daytime/Nighttime Global & European CW Band)
	{
		name            = "40m",
		full_name       = "40m HF CW (7.000 - 7.040 MHz)",
		cw_start_hz     = 7_000_000.0,
		cw_end_hz       = 7_040_000.0,
		full_band_start = 7_000_000.0,
		full_band_end   = 7_200_000.0,
		center_hz       = 7_020_000.0,
		default_tune_hz = 7_018_000.0,
		pt_notes        = "PT ANACOM / R1: 7.000-7.200 | R2: 7.000-7.300 | CW 7.000-7.040",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{7_010_000.0, "DX"},
			{7_020_000.0, "STR KEY"},
			{7_030_000.0, "QRP"},
			{7_035_000.0, "QRS"},
		},
		marker_count    = 4,
	},
	// 6: 30m WARC Band
	{
		name            = "30m",
		full_name       = "30m WARC CW (10.100 - 10.130 MHz)",
		cw_start_hz     = 10_100_000.0,
		cw_end_hz       = 10_130_000.0,
		full_band_start = 10_100_000.0,
		full_band_end   = 10_150_000.0,
		center_hz       = 10_115_000.0,
		default_tune_hz = 10_116_000.0,
		pt_notes        = "PT ANACOM / WORLD: 10.100-10.150 (CW/Digi Only) | QRP 10.116",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{10_106_000.0, "QRP"},
			{10_116_000.0, "CALL"},
			{10_120_000.0, "DX"},
			{},
		},
		marker_count    = 3,
	},
	// 7: 20m Classic Worldwide DX CW Band
	{
		name            = "20m",
		full_name       = "20m WORLD DX CW (14.000 - 14.070 MHz)",
		cw_start_hz     = 14_000_000.0,
		cw_end_hz       = 14_070_000.0,
		full_band_start = 14_000_000.0,
		full_band_end   = 14_350_000.0,
		center_hz       = 14_045_000.0,
		default_tune_hz = 14_025_000.0,
		pt_notes        = "PT ANACOM / WORLD: 14.000-14.350 | CW 14.000-14.070 | IBP 14.100 (CS3B)",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{14_025_000.0, "DX"},
			{14_055_000.0, "QRS"},
			{14_060_000.0, "QRP"},
			{14_100_000.0, "IBP BCN"},
		},
		marker_count    = 4,
	},
	// 8: 17m WARC Band
	{
		name            = "17m",
		full_name       = "17m WARC CW (18.068 - 18.095 MHz)",
		cw_start_hz     = 18_068_000.0,
		cw_end_hz       = 18_095_000.0,
		full_band_start = 18_068_000.0,
		full_band_end   = 18_168_000.0,
		center_hz       = 18_088_000.0,
		default_tune_hz = 18_080_000.0,
		pt_notes        = "PT ANACOM / WORLD: 18.068-18.168 | CW 18.068-18.095 | IBP 18.110",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{18_075_000.0, "DX"},
			{18_086_000.0, "QRP"},
			{18_110_000.0, "IBP BCN"},
			{},
		},
		marker_count    = 3,
	},
	// 9: 15m Band
	{
		name            = "15m",
		full_name       = "15m HF DX CW (21.000 - 21.070 MHz)",
		cw_start_hz     = 21_000_000.0,
		cw_end_hz       = 21_070_000.0,
		full_band_start = 21_000_000.0,
		full_band_end   = 21_450_000.0,
		center_hz       = 21_055_000.0,
		default_tune_hz = 21_025_000.0,
		pt_notes        = "PT ANACOM / WORLD: 21.000-21.450 | CW 21.000-21.070 | IBP 21.150",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{21_025_000.0, "DX"},
			{21_055_000.0, "QRS"},
			{21_060_000.0, "QRP"},
			{21_150_000.0, "IBP BCN"},
		},
		marker_count    = 4,
	},
	// 10: 12m WARC Band
	{
		name            = "12m",
		full_name       = "12m WARC CW (24.890 - 24.915 MHz)",
		cw_start_hz     = 24_890_000.0,
		cw_end_hz       = 24_915_000.0,
		full_band_start = 24_890_000.0,
		full_band_end   = 24_990_000.0,
		center_hz       = 24_910_000.0,
		default_tune_hz = 24_900_000.0,
		pt_notes        = "PT ANACOM / WORLD: 24.890-24.990 | CW 24.890-24.915 | IBP 24.930",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{24_895_000.0, "DX"},
			{24_906_000.0, "QRP"},
			{24_930_000.0, "IBP BCN"},
			{},
		},
		marker_count    = 3,
	},
	// 11: 10m CW Band
	{
		name            = "10m",
		full_name       = "10m HF CW (28.000 - 28.070 MHz)",
		cw_start_hz     = 28_000_000.0,
		cw_end_hz       = 28_070_000.0,
		full_band_start = 28_000_000.0,
		full_band_end   = 29_700_000.0,
		center_hz       = 28_035_000.0,
		default_tune_hz = 28_025_000.0,
		pt_notes        = "PT ANACOM / WORLD: 28.000-29.700 | CW 28.000-28.070 | See 10m BCN for 24/7 DX Beacons!",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{28_015_000.0, "DX"},
			{28_025_000.0, "CALL"},
			{28_055_000.0, "QRS"},
			{28_060_000.0, "QRP"},
		},
		marker_count    = 4,
	},
	// 12: 10m Worldwide 24/7 CW Propagation Beacons (IBP 28.200 + EU/PT Beacons 28.190 - 28.310 MHz!)
	{
		name            = "10m BCN",
		full_name       = "10m 24/7 CW BEACONS & IBP (28.190 - 28.310 MHz)",
		cw_start_hz     = 28_190_000.0,
		cw_end_hz       = 28_310_000.0,
		full_band_start = 28_000_000.0,
		full_band_end   = 29_700_000.0,
		center_hz       = 28_250_000.0,
		default_tune_hz = 28_200_000.0,
		pt_notes        = "24/7 CW BEACONS: 28.200 IBP (CS3B Madeira, OH2B, 4U1UN, ZS6DN) | 28.190-28.310 EU/DX",
		is_pt_special   = true,
		recommend_hdr   = false,
		markers         = {
			{28_200_000.0, "IBP 24/7"},
			{28_225_000.0, "EU BCN"},
			{28_260_000.0, "DX BCN"},
			{28_290_000.0, "CW BCN"},
		},
		marker_count    = 4,
	},
	// 12: 6m Magic Band
	{
		name            = "6m",
		full_name       = "6m MAGIC BAND CW (50.000 - 50.100 MHz)",
		cw_start_hz     = 50_000_000.0,
		cw_end_hz       = 50_100_000.0,
		full_band_start = 50_000_000.0,
		full_band_end   = 52_000_000.0,
		center_hz       = 50_050_000.0,
		default_tune_hz = 50_090_000.0,
		pt_notes        = "PT ANACOM: 50.000-52.000 | Beacons 50.000-50.080 | CW Call 50.090",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{50_020_000.0, "BCN"},
			{50_050_000.0, "CT BCN"},
			{50_090_000.0, "CW CALL"},
			{},
		},
		marker_count    = 3,
	},
	// 13: 4m Band (Special Portugal ANACOM & Region 1 European Band!)
	{
		name            = "4m PT",
		full_name       = "4m PORTUGAL / EU CW (70.000 - 70.220 MHz)",
		cw_start_hz     = 70_000_000.0,
		cw_end_hz       = 70_220_000.0,
		full_band_start = 70_157_000.0,
		full_band_end   = 70_287_500.0,
		center_hz       = 70_110_000.0,
		default_tune_hz = 70_180_000.0,
		pt_notes        = "PT ANACOM SPECIAL: 70.1570-70.2125 / 70.2375-70.2875 | EU CW 70.000-70.100",
		is_pt_special   = true,
		recommend_hdr   = false,
		markers         = {
			{70_050_000.0, "EU BCN"},
			{70_157_000.0, "PT LOW"},
			{70_180_000.0, "PT CW"},
			{70_200_000.0, "CALL"},
		},
		marker_count    = 4,
	},
	// 14: 2m VHF CW / EME Band
	{
		name            = "2m",
		full_name       = "2m VHF CW & EME (144.000 - 144.150 MHz)",
		cw_start_hz     = 144_000_000.0,
		cw_end_hz       = 144_150_000.0,
		full_band_start = 144_000_000.0,
		full_band_end   = 146_000_000.0,
		center_hz       = 144_075_000.0,
		default_tune_hz = 144_050_000.0,
		pt_notes        = "PT ANACOM / R1: 144.000-146.000 | EME 144.000-144.035 | Call 144.050",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{144_025_000.0, "EME"},
			{144_050_000.0, "CW CALL"},
			{144_100_000.0, "DX"},
			{},
		},
		marker_count    = 3,
	},
	// 15: 70cm UHF CW Band
	{
		name            = "70cm",
		full_name       = "70cm UHF CW & EME (432.000 - 432.100 MHz)",
		cw_start_hz     = 432_000_000.0,
		cw_end_hz       = 432_100_000.0,
		full_band_start = 430_000_000.0,
		full_band_end   = 440_000_000.0,
		center_hz       = 432_050_000.0,
		default_tune_hz = 432_050_000.0,
		pt_notes        = "PT ANACOM / R1: 430-440 MHz | CW/EME 432.000-432.100 | Call 432.050",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{432_025_000.0, "EME"},
			{432_050_000.0, "CW CALL"},
			{432_088_000.0, "DX"},
			{},
		},
		marker_count    = 3,
	},
	// 16: 23cm Microwave CW Band
	{
		name            = "23cm",
		full_name       = "23cm SHF CW & EME (1296.000 - 1296.150 MHz)",
		cw_start_hz     = 1_296_000_000.0,
		cw_end_hz       = 1_296_150_000.0,
		full_band_start = 1_240_000_000.0,
		full_band_end   = 1_300_000_000.0,
		center_hz       = 1_296_075_000.0,
		default_tune_hz = 1_296_050_000.0,
		pt_notes        = "PT ANACOM / R1: 1240-1300 MHz | EME 1296.000-1296.025 | Call 1296.050",
		is_pt_special   = false,
		recommend_hdr   = false,
		markers         = {
			{1_296_015_000.0, "EME"},
			{1_296_050_000.0, "CW CALL"},
			{1_296_100_000.0, "DX"},
			{},
		},
		marker_count    = 3,
	},
}

// Keep the selected carrier clear of the zero-IF DC notch. Small VFO
// steps stay digital. Only move the LO near DC or the capture boundary.
set_tune_freq :: proc(cfg: ^Receiver_Config, new_hz: f64) {
	f := clamp(new_hz, 10_000.0, 1_990_000_000.0)
	cfg.tune_freq_hz = f
	offset := math.abs(f-cfg.center_freq_hz)
	limit := 94_000.0 if cfg.sdr_if_bw_idx == 0 else 111_000.0
	if offset < 100 || offset > limit {
		cfg.center_freq_hz = f + 750
	}
}

select_amateur_band :: proc(cfg: ^Receiver_Config, band_idx: int) {
	idx := clamp(band_idx, 0, NUM_AMATEUR_BANDS - 1)
	b := AMATEUR_CW_BANDS[idx]
	cfg.band_index     = idx
	cfg.center_freq_hz = b.center_hz
	set_tune_freq(cfg, b.default_tune_hz)
	cfg.sdr_hdr_enable = b.recommend_hdr
	cfg.span_mode      = .Full_CW_Band
}

// Used by direct MHz entry and the contact log. Prefer a CW sub-band
// over a wider overlapping allocation (notably the 10 m beacon segment).
tune_to_station :: proc(cfg: ^Receiver_Config, freq: f64) {
	for band, i in AMATEUR_CW_BANDS {
		if freq >= band.cw_start_hz && freq <= band.cw_end_hz {
			if cfg.band_index != i { select_amateur_band(cfg, i) }
			set_tune_freq(cfg, freq)
			return
		}
	}
	set_tune_freq(cfg, freq)
	cfg.span_mode = .Span_40kHz
}

// Receive tests follow the Region 1 telegraphy windows. Exclude the
// separate 10 m beacon preset and 4 m's mixed voice segment. Some LF,
// 60 m and UHF windows are shared with other narrow signals.
CW_SURVEY_BANDS :: [?]string{
	"80m", "40m", "10m", "6m", "160m", "30m", "20m", "17m",
	"15m", "12m", "60m PT", "630m", "2200m", "2m", "70cm", "23cm",
}

cw_survey_range :: proc(b: CW_Band) -> (lo, hi: f64) {
	switch b.name {
	case "630m":   return 472_000, 475_000
	case "60m PT": return 5_351_500, 5_354_000
	case "6m":     return 50_030_000, 50_100_000
	case "2m":     return 144_025_000, 144_100_000
	}
	return b.cw_start_hz, b.cw_end_hz
}

// Full-band detection limits, clipped to usable capture. Keep free tuning
// useful outside the listed CW segments, too.
station_search_range :: proc(cfg: ^Receiver_Config) -> (lo, hi: f64) {
	b := AMATEUR_CW_BANDS[cfg.band_index]
	lo, hi = b.cw_start_hz, b.cw_end_hz
	if cfg.cw_survey {
		lo, hi = cw_survey_range(b)
	} else if cfg.tune_freq_hz < lo-1000 || cfg.tune_freq_hz > hi+1000 {
		lo, hi = cfg.tune_freq_hz-20_000, cfg.tune_freq_hz+20_000
	}
	return max(lo, cfg.center_freq_hz-112_000), min(hi, cfg.center_freq_hz+112_000)
}

get_band_view_range :: proc(cfg: ^Receiver_Config) -> (start_hz, end_hz: f64) {
	width := 0.0
	switch cfg.span_mode {
	case .Full_CW_Band:
		lo, hi := station_search_range(cfg)
		margin := max(0.08*(hi-lo), 1000.0)
		return max(lo-margin, cfg.center_freq_hz-112_800), min(hi+margin, cfg.center_freq_hz+112_800)
	case .Span_40kHz: width = 40_000
	case .Span_20kHz: width = 20_000
	case .Span_5kHz:  width = 5_000
	case .Span_2kHz:  width = 2_000
	}
	limit := 112_800-width/2
	mid := clamp(cfg.tune_freq_hz, cfg.center_freq_hz-limit, cfg.center_freq_hz+limit)
	return mid-width/2, mid+width/2
}

find_band_by_name :: proc(name: string) -> int {
	for i in 0 ..< NUM_AMATEUR_BANDS {
		if AMATEUR_CW_BANDS[i].name == name {
			return i
		}
	}
	return -1
}
