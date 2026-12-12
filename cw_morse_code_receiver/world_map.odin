package main

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ============================================================================
// WORLD MAP, MAIDENHEAD GRID LOCATOR, GREAT-CIRCLE GEODESICS & GREYLINE
// Pure Odin f64 spherical geometry from scratch — zero external files needed.
//
// Home QTH: Lisbon, Portugal
//   Latitude  = +38.7223 deg N
//   Longitude =  -9.1393 deg W
//   Maidenhead Grid Cell = IM58kr
//
// Haversine Great-Circle Distance Formula (plain text):
//   dlat = lat2 - lat1
//   dlon = lon2 - lon1
//   a = sin(dlat / 2)^2 + cos(lat1) * cos(lat2) * sin(dlon / 2)^2
//   c = 2 * atan2(sqrt(a), sqrt(1 - a))
//   distance_km = R_earth * c      (R_earth = 6371.0088 km)
//
// Initial Forward Azimuth Bearing Formula (plain text):
//   y = sin(dlon) * cos(lat2)
//   x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dlon)
//   bearing_deg = (atan2(y, x) * 180 / pi + 360) mod 360
//
// Spherical Linear Interpolation (SLERP) for Curved Great-Circle Arc:
//   Convert (lat, lon) to unit 3D vectors P1, P2 on sphere.
//   omega = acos(clamp(dot(P1, P2), -1, 1))
//   P(t)  = (sin((1 - t) * omega) * P1 + sin(t * omega) * P2) / sin(omega)
//   lat(t) = asin(P(t).z),  lon(t) = atan2(P(t).y, P(t).x)
// ============================================================================

Geo_Point :: struct {
	lon_deg: f64,
	lat_deg: f64,
}

// Validate 4-character (e.g. "FN31") or 6-character (e.g. "IM58kr") Maidenhead locator
is_valid_maidenhead :: proc(s: string) -> bool {
	if len(s) != 4 && len(s) != 6 {
		return false
	}
	c0 := s[0]
	c1 := s[1]
	c2 := s[2]
	c3 := s[3]
	if c0 >= 'a' && c0 <= 'z' { c0 = c0 - 'a' + 'A' }
	if c1 >= 'a' && c1 <= 'z' { c1 = c1 - 'a' + 'A' }

	// Field: [A..R][A..R]
	if c0 < 'A' || c0 > 'R' || c1 < 'A' || c1 > 'R' {
		return false
	}
	// Square: [0..9][0..9]
	if c2 < '0' || c2 > '9' || c3 < '0' || c3 > '9' {
		return false
	}

	if len(s) == 6 {
		c4 := s[4]
		c5 := s[5]
		if c4 >= 'a' && c4 <= 'z' { c4 = c4 - 'a' + 'A' }
		if c5 >= 'a' && c5 <= 'z' { c5 = c5 - 'a' + 'A' }
		// Subsquare: [A..X][A..X]
		if c4 < 'A' || c4 > 'X' || c5 < 'A' || c5 > 'X' {
			return false
		}
	}
	return true
}

// Convert 4-char or 6-char Maidenhead Grid Locator to center (lat, lon) and cell bounds
maidenhead_to_latlon :: proc(grid: string) -> (
	lat_deg, lon_deg: f64,
	lat_min, lat_max, lon_min, lon_max: f64,
	ok: bool,
) {
	if !is_valid_maidenhead(grid) {
		return 0, 0, 0, 0, 0, 0, false
	}

	c0 := grid[0]
	c1 := grid[1]
	if c0 >= 'a' && c0 <= 'z' { c0 = c0 - 'a' + 'A' }
	if c1 >= 'a' && c1 <= 'z' { c1 = c1 - 'a' + 'A' }

	// Field origin (20 deg lon x 10 deg lat)
	lon_base := f64(c0 - 'A') * 20.0 - 180.0
	lat_base := f64(c1 - 'A') * 10.0 - 90.0

	// Square origin (2 deg lon x 1 deg lat)
	lon_base += f64(grid[2] - '0') * 2.0
	lat_base += f64(grid[3] - '0') * 1.0

	cell_w := 2.0
	cell_h := 1.0

	if len(grid) == 6 {
		c4 := grid[4]
		c5 := grid[5]
		if c4 >= 'a' && c4 <= 'z' { c4 = c4 - 'a' + 'A' }
		if c5 >= 'a' && c5 <= 'z' { c5 = c5 - 'a' + 'A' }
		// Subsquare (5 arcmin = 2/24 deg lon, 2.5 arcmin = 1/24 deg lat)
		cell_w = 2.0 / 24.0
		cell_h = 1.0 / 24.0
		lon_base += f64(c4 - 'A') * cell_w
		lat_base += f64(c5 - 'A') * cell_h
	}

	lon_min = lon_base
	lon_max = lon_base + cell_w
	lat_min = lat_base
	lat_max = lat_base + cell_h
	lon_deg = lon_base + 0.5 * cell_w
	lat_deg = lat_base + 0.5 * cell_h
	return lat_deg, lon_deg, lat_min, lat_max, lon_min, lon_max, true
}

// Convert exact (lat_deg, lon_deg) into a 6-character Maidenhead Grid Locator (e.g. "IM58kr", "FN31pr")
latlon_to_maidenhead :: proc(lat_deg, lon_deg: f64, buf: ^[6]u8) -> string {
	lon := clamp(lon_deg + 180.0, 0.0, 359.999999)
	lat := clamp(lat_deg + 90.0,  0.0, 179.999999)

	f_lon := int(math.floor(lon / 20.0))
	f_lat := int(math.floor(lat / 10.0))
	rem_lon := lon - f64(f_lon) * 20.0
	rem_lat := lat - f64(f_lat) * 10.0

	s_lon := int(math.floor(rem_lon / 2.0))
	s_lat := int(math.floor(rem_lat / 1.0))
	rem_lon -= f64(s_lon) * 2.0
	rem_lat -= f64(s_lat) * 1.0

	sub_lon := clamp(int(math.floor(rem_lon / (2.0 / 24.0))), 0, 23)
	sub_lat := clamp(int(math.floor(rem_lat / (1.0 / 24.0))), 0, 23)

	buf[0] = u8('A' + clamp(f_lon, 0, 17))
	buf[1] = u8('A' + clamp(f_lat, 0, 17))
	buf[2] = u8('0' + clamp(s_lon, 0, 9))
	buf[3] = u8('0' + clamp(s_lat, 0, 9))
	buf[4] = u8('a' + sub_lon)
	buf[5] = u8('a' + sub_lat)
	return string(buf[:])
}

// Compute great-circle short-path distance (km) and forward azimuth bearing (deg 0..360)
great_circle_distance_bearing :: proc(lat1_deg, lon1_deg, lat2_deg, lon2_deg: f64) -> (dist_km: f64, bearing_deg: f64) {
	rad :: math.PI / 180.0
	lat1 := lat1_deg * rad
	lon1 := lon1_deg * rad
	lat2 := lat2_deg * rad
	lon2 := lon2_deg * rad

	dlat := lat2 - lat1
	dlon := lon2 - lon1

	sdlat := math.sin(0.5 * dlat)
	sdlon := math.sin(0.5 * dlon)
	a := sdlat * sdlat + math.cos(lat1) * math.cos(lat2) * sdlon * sdlon
	a = clamp(a, 0.0, 1.0)
	c := 2.0 * math.atan2(math.sqrt(a), math.sqrt(1.0 - a))
	dist_km = EARTH_RADIUS_KM * c

	y := math.sin(dlon) * math.cos(lat2)
	x := math.cos(lat1) * math.sin(lat2) - math.sin(lat1) * math.cos(lat2) * math.cos(dlon)
	brg := math.atan2(y, x) * (180.0 / math.PI)
	if brg < 0.0 {
		brg += 360.0
	}
	return dist_km, brg
}

// Generate smooth curved Great-Circle arc points using 3D spherical linear interpolation (SLERP)
generate_great_circle_arc :: proc(
	lat1_deg, lon1_deg: f64,
	lat2_deg, lon2_deg: f64,
	out_pts: []Geo_Point,
) -> int {
	n := len(out_pts)
	if n < 2 {
		return 0
	}
	rad :: math.PI / 180.0
	deg :: 180.0 / math.PI

	lat1 := lat1_deg * rad
	lon1 := lon1_deg * rad
	lat2 := lat2_deg * rad
	lon2 := lon2_deg * rad

	// Convert endpoints to 3D unit sphere vectors
	x1 := math.cos(lat1) * math.cos(lon1)
	y1 := math.cos(lat1) * math.sin(lon1)
	z1 := math.sin(lat1)

	x2 := math.cos(lat2) * math.cos(lon2)
	y2 := math.cos(lat2) * math.sin(lon2)
	z2 := math.sin(lat2)

	dot := clamp(x1 * x2 + y1 * y2 + z1 * z2, -1.0, 1.0)
	omega := math.acos(dot)
	sin_om := math.sin(omega)

	for i in 0 ..< n {
		t := f64(i) / f64(n - 1)
		px, py, pz: f64
		if sin_om < 1e-6 {
			px = (1.0 - t) * x1 + t * x2
			py = (1.0 - t) * y1 + t * y2
			pz = (1.0 - t) * z1 + t * z2
		} else {
			w1 := math.sin((1.0 - t) * omega) / sin_om
			w2 := math.sin(t * omega) / sin_om
			px = w1 * x1 + w2 * x2
			py = w1 * y1 + w2 * y2
			pz = w1 * z1 + w2 * z2
		}
		norm := math.sqrt(px * px + py * py + pz * pz) + 1e-18
		px /= norm
		py /= norm
		pz /= norm

		out_pts[i] = Geo_Point {
			lon_deg = math.atan2(py, px) * deg,
			lat_deg = math.asin(clamp(pz, -1.0, 1.0)) * deg,
		}
	}
	return n
}

// Compute current subsolar latitude and longitude (deg) from system UTC clock
// Used to draw the real-time HF propagation Solar Greyline Terminator on the World Map.
solar_subsolar_point :: proc() -> (sub_lat_deg: f64, sub_lon_deg: f64) {
	now := time.now()
	unix_sec := f64(time.to_unix_nanoseconds(now)) * 1e-9
	// Days since J2000.0 (2000-01-01 12:00:00 UTC -> Unix 946728000)
	d := (unix_sec - 946_728_000.0) / 86_400.0
	// Mean solar longitude (deg) and anomaly
	g := math.mod(357.529 + 0.98560028 * d, 360.0) * (math.PI / 180.0)
	q := math.mod(280.459 + 0.98564736 * d, 360.0)
	L := (q + 1.915 * math.sin(g) + 0.020 * math.sin(2.0 * g)) * (math.PI / 180.0)
	obliquity := 23.439 * (math.PI / 180.0)
	decl := math.asin(math.sin(obliquity) * math.sin(L)) * (180.0 / math.PI)

	// UTC hour angle -> subsolar longitude
	sec_of_day := math.mod(unix_sec, 86_400.0)
	if sec_of_day < 0.0 {
		sec_of_day += 86_400.0
	}
	utc_hours := sec_of_day / 3600.0
	sub_lon := (12.0 - utc_hours) * 15.0
	for sub_lon > 180.0  { sub_lon -= 360.0 }
	for sub_lon < -180.0 { sub_lon += 360.0 }
	return decl, sub_lon
}

// Compute terminator latitude (deg) for a given longitude (deg) and subsolar point
greyline_lat_at_lon :: proc(lon_deg, sub_lat_deg, sub_lon_deg: f64) -> f64 {
	rad :: math.PI / 180.0
	deg :: 180.0 / math.PI
	// Solar elevation = 0 when: sin(lat)*sin(decl) + cos(lat)*cos(decl)*cos(lon - sub_lon) = 0
	// => tan(lat) = -cos(lon - sub_lon) / tan(decl)
	decl := sub_lat_deg * rad
	if math.abs(decl) < 1e-4 {
		decl = 1e-4
	}
	dlon := (lon_deg - sub_lon_deg) * rad
	return math.atan(-math.cos(dlon) / math.tan(decl)) * deg
}

compass_direction :: proc(az_deg: f64) -> string {
	dirs := [8]string{"N", "NE", "E", "SE", "S", "SW", "W", "NW"}
	idx := int(math.floor(math.mod(az_deg + 22.5, 360.0) / 45.0)) & 7
	return dirs[idx]
}

// Human-friendly DX region lookup from Maidenhead prefix (for World Map readout)
maidenhead_region_name :: proc(grid: string) -> string {
	if len(grid) < 4 {
		return "DX STATION"
	}
	c0 := grid[0]
	c1 := grid[1]
	c2 := grid[2]
	c3 := grid[3]
	if c0 >= 'a' && c0 <= 'z' { c0 = c0 - 'a' + 'A' }
	if c1 >= 'a' && c1 <= 'z' { c1 = c1 - 'a' + 'A' }
	sq := [4]u8{c0, c1, c2, c3}
	s4 := string(sq[:])

	// Specific well-known amateur DX & Portuguese grid squares
	switch s4 {
	case "IM58", "IM59": return "LISBON / PORTUGAL"
	case "IN51", "IN50": return "PORTO / N. PORTUGAL"
	case "IM67", "IM57": return "ALGARVE / S. PORTUGAL"
	case "HM58", "HM67", "HM48": return "AZORES / PORTUGAL"
	case "IM12", "IM13": return "MADEIRA / PORTUGAL"
	case "IN80": return "MADRID / SPAIN"
	case "IO91", "IO81", "IO92": return "LONDON / UK"
	case "JN18": return "PARIS / FRANCE"
	case "JO62", "JO52", "JO31": return "BERLIN / GERMANY"
	case "JN48", "JN58": return "MUNICH / C. EUROPE"
	case "JN61": return "ROME / ITALY"
	case "KP20", "KP10": return "HELSINKI / FINLAND"
	case "JO59", "JO89": return "SCANDINAVIA"
	case "HP94", "HP84": return "REYKJAVIK / ICELAND"
	case "FN30", "FN31", "FN20": return "NEW YORK / US EAST"
	case "FM18", "FM19": return "WASHINGTON / US EAST"
	case "EN51", "EN52": return "CHICAGO / US MIDWEST"
	case "CM87", "DM04": return "CALIFORNIA / US WEST"
	case "FN35", "FN25": return "MONTREAL / CANADA"
	case "GG87", "GG66": return "RIO / BRAZIL"
	case "GF05", "GF15": return "BUENOS AIRES / ARG"
	case "FF46": return "SANTIAGO / CHILE"
	case "PM95", "PM85": return "TOKYO / JAPAN"
	case "OM89", "PM01": return "EAST ASIA / CHINA"
	case "QF56", "QF22": return "SYDNEY / AUSTRALIA"
	case "RE78", "RF73": return "NEW ZEALAND"
	case "JF96", "KG33": return "SOUTH AFRICA"
	case "KM72", "KL00": return "CAIRO / E. MED"
	case "KO85": return "MOSCOW / RUSSIA"
	case "BL01", "BL11": return "HAWAII / PACIFIC"
	}

	// General Maidenhead Field fallback
	fld := [2]u8{c0, c1}
	f2 := string(fld[:])
	switch f2 {
	case "IM", "IN": return "IBERIA / W. EUROPE"
	case "HM": return "AZORES / N. ATLANTIC"
	case "IO", "IP": return "BRITISH ISLES"
	case "JN", "JO", "JP": return "CENTRAL EUROPE"
	case "KN", "KO", "KP": return "EASTERN EUROPE"
	case "KM": return "MEDITERRANEAN"
	case "FN", "FM", "EN", "EM": return "EASTERN N. AMERICA"
	case "DN", "DM", "CN", "CM": return "WESTERN N. AMERICA"
	case "GG", "GH", "GF", "FG", "FF": return "SOUTH AMERICA"
	case "PM", "OM", "PL", "OL": return "EAST ASIA"
	case "QF", "QG", "PF", "OF": return "AUSTRALIA"
	case "RE", "RF": return "NEW ZEALAND"
	case "JF", "JG", "KF", "KG": return "SOUTHERN AFRICA"
	case "IL", "IK", "JL", "JK": return "WEST / NORTH AFRICA"
	}
	return "WORLDWIDE DX"
}

// ---------------------------------------------------------------------------
// ITU Amateur Radio Callsign Prefix & NCDXF/IARU IBP 24/7 Beacon Resolver
// Enables automatic World Map TX Origin plotting for EVERY decoded CW callsign
// (including 10m/15m/20m DX & beacons that do not transmit Maidenhead grids!).
// If a station later transmits an exact Maidenhead locator, it upgrades to exact cell.
// ---------------------------------------------------------------------------

Callsign_Origin :: struct {
	prefix: string,
	grid:   string,
	region: string,
}

// Exact locations of all 18 NCDXF/IARU International Beacon Project 24/7 CW beacons
// (transmitting continuously on 14.100, 18.110, 21.150, 24.930, and 28.200 MHz!)
IBP_BEACON_ORIGINS := [?]Callsign_Origin {
	{"4U1UN",  "FN30", "NEW YORK US (IBP BCN)"},
	{"VE8AT",  "CP38", "NUNAVUT CA (IBP BCN)"},
	{"W6WX",   "CM97", "CALIFORNIA US (IBP BCN)"},
	{"KH6RS",  "BL10", "MAUI HAWAII (IBP BCN)"},
	{"ZL6B",   "RE78", "NEW ZEALAND (IBP BCN)"},
	{"VK6RBP", "OF87", "W. AUSTRALIA (IBP BCN)"},
	{"JA2IGY", "PM84", "MT ASAMA JP (IBP BCN)"},
	{"RR9O",   "NO14", "NOVOSIBIRSK RU (IBP BCN)"},
	{"VR2B",   "OL72", "HONG KONG (IBP BCN)"},
	{"4S7B",   "MJ96", "COLOMBO LK (IBP BCN)"},
	{"ZS6DN",  "KG43", "JOHANNESBURG ZA (IBP BCN)"},
	{"5Z4B",   "KI88", "NAIROBI KE (IBP BCN)"},
	{"4X6TU",  "KM72", "TEL AVIV IL (IBP BCN)"},
	{"OH2B",   "KP20", "ESPOO FINLAND (IBP BCN)"},
	{"CS3B",   "IM12", "MADEIRA PT (IBP BCN)"},
	{"LU4AA",  "GF05", "BUENOS AIRES AR (IBP BCN)"},
	{"OA4B",   "FH17", "LIMA PERU (IBP BCN)"},
	{"YV5B",   "FK60", "CARACAS VE (IBP BCN)"},
}

// Worldwide ITU / DXCC amateur radio callsign prefix table (matched longest-prefix-first!)
ITU_PREFIX_ORIGINS := [?]Callsign_Origin {
	// Portugal (Mainland, Madeira, Azores)
	{"CT3", "IM12", "MADEIRA / PORTUGAL"},
	{"CS3", "IM12", "MADEIRA / PORTUGAL"},
	{"CQ3", "IM12", "MADEIRA / PORTUGAL"},
	{"CR3", "IM12", "MADEIRA / PORTUGAL"},
	{"CU",  "HM58", "AZORES / PORTUGAL"},
	{"CT8", "HM58", "AZORES / PORTUGAL"},
	{"CS8", "HM58", "AZORES / PORTUGAL"},
	{"CQ8", "HM58", "AZORES / PORTUGAL"},
	{"CR8", "HM58", "AZORES / PORTUGAL"},
	{"CT",  "IM58", "PORTUGAL"},
	{"CS",  "IM58", "PORTUGAL"},
	{"CQ",  "IM58", "PORTUGAL"},
	{"CR",  "IM58", "PORTUGAL"},

	// Spain, Canary Is, Balearics, Ceuta/Melilla, Gibraltar, Andorra
	{"EA8", "IL28", "CANARY IS / SPAIN"},
	{"EB8", "IL28", "CANARY IS / SPAIN"},
	{"EC8", "IL28", "CANARY IS / SPAIN"},
	{"ED8", "IL28", "CANARY IS / SPAIN"},
	{"EA6", "JM19", "BALEARIC IS / SPAIN"},
	{"EA9", "IM75", "CEUTA / MELILLA"},
	{"EA",  "IN80", "SPAIN"},
	{"EB",  "IN80", "SPAIN"},
	{"EC",  "IN80", "SPAIN"},
	{"ED",  "IN80", "SPAIN"},
	{"EE",  "IN80", "SPAIN"},
	{"EF",  "IN80", "SPAIN"},
	{"EG",  "IN80", "SPAIN"},
	{"EH",  "IN80", "SPAIN"},
	{"ZB2", "IM76", "GIBRALTAR"},
	{"C3",  "JN02", "ANDORRA"},

	// British Isles & Ireland
	{"GM", "IO85", "SCOTLAND / UK"},
	{"MM", "IO85", "SCOTLAND / UK"},
	{"GW", "IO81", "WALES / UK"},
	{"MW", "IO81", "WALES / UK"},
	{"GI", "IO74", "N. IRELAND / UK"},
	{"MI", "IO74", "N. IRELAND / UK"},
	{"GD", "IO74", "ISLE OF MAN"},
	{"GJ", "IN89", "JERSEY"},
	{"GU", "IN89", "GUERNSEY"},
	{"2E", "IO91", "ENGLAND / UK"},
	{"2M", "IO85", "SCOTLAND / UK"},
	{"2W", "IO81", "WALES / UK"},
	{"G",  "IO91", "ENGLAND / UK"},
	{"M",  "IO91", "ENGLAND / UK"},
	{"EI", "IO63", "IRELAND"},
	{"EJ", "IO63", "IRELAND"},

	// Western & Central Europe
	{"F",  "JN18", "FRANCE"},
	{"TM", "JN18", "FRANCE"},
	{"TK", "JN42", "CORSICA / FRANCE"},
	{"ON", "JO20", "BELGIUM"},
	{"OO", "JO20", "BELGIUM"},
	{"OP", "JO20", "BELGIUM"},
	{"OQ", "JO20", "BELGIUM"},
	{"OR", "JO20", "BELGIUM"},
	{"OS", "JO20", "BELGIUM"},
	{"OT", "JO20", "BELGIUM"},
	{"PA", "JO22", "NETHERLANDS"},
	{"PB", "JO22", "NETHERLANDS"},
	{"PC", "JO22", "NETHERLANDS"},
	{"PD", "JO22", "NETHERLANDS"},
	{"PE", "JO22", "NETHERLANDS"},
	{"PF", "JO22", "NETHERLANDS"},
	{"PG", "JO22", "NETHERLANDS"},
	{"PH", "JO22", "NETHERLANDS"},
	{"PI", "JO22", "NETHERLANDS"},
	{"LX", "JN39", "LUXEMBOURG"},
	{"DA", "JO51", "GERMANY"},
	{"DB", "JO51", "GERMANY"},
	{"DC", "JO51", "GERMANY"},
	{"DD", "JO51", "GERMANY"},
	{"DE", "JO51", "GERMANY"},
	{"DF", "JO51", "GERMANY"},
	{"DG", "JO51", "GERMANY"},
	{"DH", "JO51", "GERMANY"},
	{"DI", "JO51", "GERMANY"},
	{"DJ", "JO51", "GERMANY"},
	{"DK", "JO51", "GERMANY"},
	{"DL", "JO51", "GERMANY"},
	{"DM", "JO51", "GERMANY"},
	{"DN", "JO51", "GERMANY"},
	{"DO", "JO51", "GERMANY"},
	{"DP", "JO51", "GERMANY"},
	{"DQ", "JO51", "GERMANY"},
	{"DR", "JO51", "GERMANY"},
	{"HB0","JN47", "LIECHTENSTEIN"},
	{"HB", "JN47", "SWITZERLAND"},
	{"OE", "JN88", "AUSTRIA"},
	{"IS0","JM49", "SARDINIA / ITALY"},
	{"IT9","JM77", "SICILY / ITALY"},
	{"IK", "JN61", "ITALY"},
	{"IZ", "JN61", "ITALY"},
	{"IU", "JN61", "ITALY"},
	{"IW", "JN61", "ITALY"},
	{"I",  "JN61", "ITALY"},
	{"9H", "JM75", "MALTA"},

	// Northern Europe & Scandinavia
	{"OZ", "JO55", "DENMARK"},
	{"OU", "JO55", "DENMARK"},
	{"OV", "JO55", "DENMARK"},
	{"5P", "JO55", "DENMARK"},
	{"5Q", "JO55", "DENMARK"},
	{"OY", "IP62", "FAROE ISLANDS"},
	{"OX", "GP44", "GREENLAND"},
	{"TF", "HP94", "ICELAND"},
	{"LA", "JO59", "NORWAY"},
	{"LB", "JO59", "NORWAY"},
	{"LC", "JO59", "NORWAY"},
	{"LN", "JO59", "NORWAY"},
	{"SM", "JO89", "SWEDEN"},
	{"SA", "JO89", "SWEDEN"},
	{"SB", "JO89", "SWEDEN"},
	{"SC", "JO89", "SWEDEN"},
	{"SD", "JO89", "SWEDEN"},
	{"SE", "JO89", "SWEDEN"},
	{"SF", "JO89", "SWEDEN"},
	{"SG", "JO89", "SWEDEN"},
	{"SH", "JO89", "SWEDEN"},
	{"SI", "JO89", "SWEDEN"},
	{"SJ", "JO89", "SWEDEN"},
	{"SK", "JO89", "SWEDEN"},
	{"SL", "JO89", "SWEDEN"},
	{"OH0","JP90", "ALAND IS / FINLAND"},
	{"OH", "KP20", "FINLAND"},
	{"OF", "KP20", "FINLAND"},
	{"OG", "KP20", "FINLAND"},
	{"OI", "KP20", "FINLAND"},
	{"ES", "KO29", "ESTONIA"},
	{"YL", "KO26", "LATVIA"},
	{"LY", "KO24", "LITHUANIA"},

	// Eastern & Southeastern Europe
	{"SP", "KO02", "POLAND"},
	{"SQ", "KO02", "POLAND"},
	{"SN", "KO02", "POLAND"},
	{"SO", "KO02", "POLAND"},
	{"HF", "KO02", "POLAND"},
	{"3Z", "KO02", "POLAND"},
	{"OK", "JO70", "CZECH REPUBLIC"},
	{"OL", "JO70", "CZECH REPUBLIC"},
	{"OM", "JN88", "SLOVAKIA"},
	{"HA", "JN97", "HUNGARY"},
	{"HG", "JN97", "HUNGARY"},
	{"S5", "JN76", "SLOVENIA"},
	{"9A", "JN75", "CROATIA"},
	{"E7", "JN93", "BOSNIA-HERZEGOVINA"},
	{"YU", "KN04", "SERBIA"},
	{"YT", "KN04", "SERBIA"},
	{"4O", "JN92", "MONTENEGRO"},
	{"Z3", "KN01", "N. MACEDONIA"},
	{"ZA", "JN91", "ALBANIA"},
	{"YO", "KN34", "ROMANIA"},
	{"YP", "KN34", "ROMANIA"},
	{"YQ", "KN34", "ROMANIA"},
	{"YR", "KN34", "ROMANIA"},
	{"LZ", "KN12", "BULGARIA"},
	{"SV9","KM25", "CRETE / GREECE"},
	{"SV", "KM17", "GREECE"},
	{"SX", "KM17", "GREECE"},
	{"SY", "KM17", "GREECE"},
	{"SZ", "KM17", "GREECE"},
	{"5B", "KM65", "CYPRUS"},
	{"C4", "KM65", "CYPRUS"},

	// Russia, Ukraine, Belarus, Caucasus, Central Asia
	{"UA9","MO06", "ASIATIC RUSSIA"},
	{"UA0","OO22", "FAR EAST RUSSIA"},
	{"RA9","MO06", "ASIATIC RUSSIA"},
	{"RA0","OO22", "FAR EAST RUSSIA"},
	{"RW9","MO06", "ASIATIC RUSSIA"},
	{"RW0","OO22", "FAR EAST RUSSIA"},
	{"UA2","KO04", "KALININGRAD"},
	{"UA", "KO85", "RUSSIA"},
	{"UB", "KO85", "RUSSIA"},
	{"UC", "KO85", "RUSSIA"},
	{"UD", "KO85", "RUSSIA"},
	{"UE", "KO85", "RUSSIA"},
	{"UF", "KO85", "RUSSIA"},
	{"UG", "KO85", "RUSSIA"},
	{"UH", "KO85", "RUSSIA"},
	{"UI", "KO85", "RUSSIA"},
	{"RA", "KO85", "RUSSIA"},
	{"RB", "KO85", "RUSSIA"},
	{"RC", "KO85", "RUSSIA"},
	{"RD", "KO85", "RUSSIA"},
	{"RE", "KO85", "RUSSIA"},
	{"RF", "KO85", "RUSSIA"},
	{"RG", "KO85", "RUSSIA"},
	{"RI", "KO85", "RUSSIA"},
	{"RJ", "KO85", "RUSSIA"},
	{"RK", "KO85", "RUSSIA"},
	{"RL", "KO85", "RUSSIA"},
	{"RM", "KO85", "RUSSIA"},
	{"RN", "KO85", "RUSSIA"},
	{"RO", "KO85", "RUSSIA"},
	{"RP", "KO85", "RUSSIA"},
	{"RQ", "KO85", "RUSSIA"},
	{"RR", "KO85", "RUSSIA"},
	{"RT", "KO85", "RUSSIA"},
	{"RU", "KO85", "RUSSIA"},
	{"RV", "KO85", "RUSSIA"},
	{"RW", "KO85", "RUSSIA"},
	{"RX", "KO85", "RUSSIA"},
	{"RY", "KO85", "RUSSIA"},
	{"RZ", "KO85", "RUSSIA"},
	{"UR", "KO50", "UKRAINE"},
	{"US", "KO50", "UKRAINE"},
	{"UT", "KO50", "UKRAINE"},
	{"UU", "KO50", "UKRAINE"},
	{"UV", "KO50", "UKRAINE"},
	{"UW", "KO50", "UKRAINE"},
	{"UX", "KO50", "UKRAINE"},
	{"UY", "KO50", "UKRAINE"},
	{"UZ", "KO50", "UKRAINE"},
	{"EM", "KO50", "UKRAINE"},
	{"EN", "KO50", "UKRAINE"},
	{"EO", "KO50", "UKRAINE"},
	{"EU", "KO33", "BELARUS"},
	{"EV", "KO33", "BELARUS"},
	{"EW", "KO33", "BELARUS"},
	{"ER", "KN47", "MOLDOVA"},
	{"4L", "LN21", "GEORGIA"},
	{"EK", "LN20", "ARMENIA"},
	{"4J", "LN40", "AZERBAIJAN"},
	{"UN", "MO51", "KAZAKHSTAN"},
	{"UK", "MN41", "UZBEKISTAN"},

	// Middle East & North/East/West/South Africa
	{"TA", "KM69", "TURKEY"},
	{"TB", "KM69", "TURKEY"},
	{"TC", "KM69", "TURKEY"},
	{"4X", "KM72", "ISRAEL"},
	{"4Z", "KM72", "ISRAEL"},
	{"OD", "KM73", "LEBANON"},
	{"JY", "KM71", "JORDAN"},
	{"HZ", "LL34", "SAUDI ARABIA"},
	{"A6", "LL75", "U.A.E."},
	{"A7", "LL55", "QATAR"},
	{"A4", "LL93", "OMAN"},
	{"A9", "LL56", "BAHRAIN"},
	{"9K", "LL39", "KUWAIT"},
	{"CN", "IM63", "MOROCCO"},
	{"7X", "JM16", "ALGERIA"},
	{"3V", "JM56", "TUNISIA"},
	{"SU", "KL50", "EGYPT"},
	{"D4", "HK86", "CAPE VERDE"},
	{"6W", "IK14", "SENEGAL"},
	{"9G", "IJ95", "GHANA"},
	{"5N", "JJ16", "NIGERIA"},
	{"5Z", "KI88", "KENYA"},
	{"5H", "KI93", "TANZANIA"},
	{"ET", "KJ99", "ETHIOPIA"},
	{"D2", "JI61", "ANGOLA"},
	{"C9", "KG64", "MOZAMBIQUE"},
	{"V5", "JG87", "NAMIBIA"},
	{"A2", "KG25", "BOTSWANA"},
	{"Z2", "KH52", "ZIMBABWE"},
	{"ZS", "JF96", "SOUTH AFRICA"},
	{"ZR", "JF96", "SOUTH AFRICA"},
	{"ZT", "JF96", "SOUTH AFRICA"},
	{"ZU", "JF96", "SOUTH AFRICA"},
	{"3B8","LG89", "MAURITIUS"},
	{"FR", "LG79", "REUNION IS"},
	{"5R", "LH31", "MADAGASCAR"},

	// North America: USA (by Call Area), Hawaii, Alaska, Puerto Rico, Canada, Mexico
	{"KH6","BL10", "HAWAII / USA"},
	{"NH6","BL10", "HAWAII / USA"},
	{"WH6","BL10", "HAWAII / USA"},
	{"AH6","BL10", "HAWAII / USA"},
	{"KL7","BP51", "ALASKA / USA"},
	{"NL7","BP51", "ALASKA / USA"},
	{"WL7","BP51", "ALASKA / USA"},
	{"AL7","BP51", "ALASKA / USA"},
	{"KP4","FK68", "PUERTO RICO"},
	{"NP4","FK68", "PUERTO RICO"},
	{"WP4","FK68", "PUERTO RICO"},
	{"W1", "FN42", "NEW ENGLAND / USA"},
	{"K1", "FN42", "NEW ENGLAND / USA"},
	{"N1", "FN42", "NEW ENGLAND / USA"},
	{"W2", "FN30", "NEW YORK / USA"},
	{"K2", "FN30", "NEW YORK / USA"},
	{"N2", "FN30", "NEW YORK / USA"},
	{"W3", "FM19", "MID-ATLANTIC / USA"},
	{"K3", "FM19", "MID-ATLANTIC / USA"},
	{"N3", "FM19", "MID-ATLANTIC / USA"},
	{"W4", "EM73", "SOUTHEAST / USA"},
	{"K4", "EM73", "SOUTHEAST / USA"},
	{"N4", "EM73", "SOUTHEAST / USA"},
	{"W5", "EM12", "TEXAS / SOUTH USA"},
	{"K5", "EM12", "TEXAS / SOUTH USA"},
	{"N5", "EM12", "TEXAS / SOUTH USA"},
	{"W6", "CM97", "CALIFORNIA / USA"},
	{"K6", "CM97", "CALIFORNIA / USA"},
	{"N6", "CM97", "CALIFORNIA / USA"},
	{"W7", "CN87", "PACIFIC NW / USA"},
	{"K7", "CN87", "PACIFIC NW / USA"},
	{"N7", "CN87", "PACIFIC NW / USA"},
	{"W8", "EN82", "GREAT LAKES / USA"},
	{"K8", "EN82", "GREAT LAKES / USA"},
	{"N8", "EN82", "GREAT LAKES / USA"},
	{"W9", "EN52", "MIDWEST / USA"},
	{"K9", "EN52", "MIDWEST / USA"},
	{"N9", "EN52", "MIDWEST / USA"},
	{"W0", "DN70", "CENTRAL / USA"},
	{"K0", "DN70", "CENTRAL / USA"},
	{"N0", "DN70", "CENTRAL / USA"},
	{"AA", "FM19", "UNITED STATES"},
	{"AB", "FM19", "UNITED STATES"},
	{"AC", "FM19", "UNITED STATES"},
	{"AD", "FM19", "UNITED STATES"},
	{"AE", "FM19", "UNITED STATES"},
	{"AF", "FM19", "UNITED STATES"},
	{"AG", "FM19", "UNITED STATES"},
	{"AI", "FM19", "UNITED STATES"},
	{"AJ", "FM19", "UNITED STATES"},
	{"AK", "FM19", "UNITED STATES"},
	{"AL", "BP51", "ALASKA / USA"},
	{"KA", "EN52", "UNITED STATES"},
	{"KB", "EN52", "UNITED STATES"},
	{"KC", "EN52", "UNITED STATES"},
	{"KD", "EN52", "UNITED STATES"},
	{"KE", "EN52", "UNITED STATES"},
	{"KF", "EN52", "UNITED STATES"},
	{"KG", "EN52", "UNITED STATES"},
	{"KI", "EN52", "UNITED STATES"},
	{"KJ", "EN52", "UNITED STATES"},
	{"KK", "EN52", "UNITED STATES"},
	{"KM", "EN52", "UNITED STATES"},
	{"KN", "EN52", "UNITED STATES"},
	{"KO", "EN52", "UNITED STATES"},
	{"KQ", "EN52", "UNITED STATES"},
	{"KR", "EN52", "UNITED STATES"},
	{"KS", "EN52", "UNITED STATES"},
	{"KT", "EN52", "UNITED STATES"},
	{"KU", "EN52", "UNITED STATES"},
	{"KV", "EN52", "UNITED STATES"},
	{"KW", "EN52", "UNITED STATES"},
	{"KX", "EN52", "UNITED STATES"},
	{"KY", "EN52", "UNITED STATES"},
	{"KZ", "EN52", "UNITED STATES"},
	{"WA", "FN30", "UNITED STATES"},
	{"WB", "FN30", "UNITED STATES"},
	{"WC", "FN30", "UNITED STATES"},
	{"WD", "FN30", "UNITED STATES"},
	{"WE", "FN30", "UNITED STATES"},
	{"WF", "FN30", "UNITED STATES"},
	{"WG", "FN30", "UNITED STATES"},
	{"WI", "FN30", "UNITED STATES"},
	{"WJ", "FN30", "UNITED STATES"},
	{"WK", "FN30", "UNITED STATES"},
	{"WM", "FN30", "UNITED STATES"},
	{"WN", "FN30", "UNITED STATES"},
	{"WO", "FN30", "UNITED STATES"},
	{"WQ", "FN30", "UNITED STATES"},
	{"WR", "FN30", "UNITED STATES"},
	{"WS", "FN30", "UNITED STATES"},
	{"WT", "FN30", "UNITED STATES"},
	{"WU", "FN30", "UNITED STATES"},
	{"WV", "FN30", "UNITED STATES"},
	{"WW", "FN30", "UNITED STATES"},
	{"WX", "FN30", "UNITED STATES"},
	{"WY", "FN30", "UNITED STATES"},
	{"WZ", "FN30", "UNITED STATES"},
	{"W",  "FM19", "UNITED STATES"},
	{"K",  "FM19", "UNITED STATES"},
	{"N",  "FM19", "UNITED STATES"},
	{"VE1","FN84", "MARITIMES / CANADA"},
	{"VE2","FN35", "QUEBEC / CANADA"},
	{"VE3","FN03", "ONTARIO / CANADA"},
	{"VE7","CN89", "B.C. / CANADA"},
	{"VE", "FN25", "CANADA"},
	{"VA", "FN25", "CANADA"},
	{"VO", "GN37", "NEWFOUNDLAND / CA"},
	{"VY", "FN86", "CANADA"},
	{"XE", "EK09", "MEXICO"},
	{"XF", "EK09", "MEXICO"},
	{"CO", "EL83", "CUBA"},
	{"CM", "EL83", "CUBA"},
	{"HI", "FK58", "DOMINICAN REP."},
	{"TI", "EJ79", "COSTA RICA"},
	{"HP", "FJ08", "PANAMA"},
	{"VP9","FM72", "BERMUDA"},

	// South America
	{"PY", "GG87", "BRAZIL"},
	{"PP", "GG87", "BRAZIL"},
	{"PQ", "GG87", "BRAZIL"},
	{"PR", "GG87", "BRAZIL"},
	{"PS", "GG87", "BRAZIL"},
	{"PT", "GG87", "BRAZIL"},
	{"PU", "GG87", "BRAZIL"},
	{"PV", "GG87", "BRAZIL"},
	{"PW", "GG87", "BRAZIL"},
	{"PX", "GG87", "BRAZIL"},
	{"ZV", "GG87", "BRAZIL"},
	{"ZW", "GG87", "BRAZIL"},
	{"ZX", "GG87", "BRAZIL"},
	{"ZY", "GG87", "BRAZIL"},
	{"ZZ", "GG87", "BRAZIL"},
	{"LU", "GF05", "ARGENTINA"},
	{"LO", "GF05", "ARGENTINA"},
	{"LP", "GF05", "ARGENTINA"},
	{"LQ", "GF05", "ARGENTINA"},
	{"LR", "GF05", "ARGENTINA"},
	{"LS", "GF05", "ARGENTINA"},
	{"LT", "GF05", "ARGENTINA"},
	{"LV", "GF05", "ARGENTINA"},
	{"LW", "GF05", "ARGENTINA"},
	{"CX", "GF15", "URUGUAY"},
	{"CE", "FF46", "CHILE"},
	{"CA", "FF46", "CHILE"},
	{"CB", "FF46", "CHILE"},
	{"CC", "FF46", "CHILE"},
	{"CD", "FF46", "CHILE"},
	{"ZP", "GG14", "PARAGUAY"},
	{"CP", "FH53", "BOLIVIA"},
	{"OA", "FH17", "PERU"},
	{"HC", "FI09", "ECUADOR"},
	{"HK", "FJ24", "COLOMBIA"},
	{"YV", "FK60", "VENEZUELA"},
	{"FY", "GJ34", "FRENCH GUIANA"},

	// Asia & Oceania
	{"JA", "PM95", "JAPAN"},
	{"JB", "PM95", "JAPAN"},
	{"JC", "PM95", "JAPAN"},
	{"JD", "PM95", "JAPAN"},
	{"JE", "PM95", "JAPAN"},
	{"JF", "PM95", "JAPAN"},
	{"JG", "PM95", "JAPAN"},
	{"JH", "PM95", "JAPAN"},
	{"JI", "PM95", "JAPAN"},
	{"JJ", "PM95", "JAPAN"},
	{"JK", "PM95", "JAPAN"},
	{"JL", "PM95", "JAPAN"},
	{"JM", "PM95", "JAPAN"},
	{"JN", "PM95", "JAPAN"},
	{"JO", "PM95", "JAPAN"},
	{"JP", "PM95", "JAPAN"},
	{"JQ", "PM95", "JAPAN"},
	{"JR", "PM95", "JAPAN"},
	{"JS", "PM95", "JAPAN"},
	{"7J", "PM95", "JAPAN"},
	{"7K", "PM95", "JAPAN"},
	{"7L", "PM95", "JAPAN"},
	{"7M", "PM95", "JAPAN"},
	{"7N", "PM95", "JAPAN"},
	{"8J", "PM95", "JAPAN"},
	{"8N", "PM95", "JAPAN"},
	{"HL", "PM37", "SOUTH KOREA"},
	{"DS", "PM37", "SOUTH KOREA"},
	{"6K", "PM37", "SOUTH KOREA"},
	{"BA", "OM89", "CHINA"},
	{"BD", "OM89", "CHINA"},
	{"BG", "OM89", "CHINA"},
	{"BH", "OM89", "CHINA"},
	{"BI", "OM89", "CHINA"},
	{"BY", "OM89", "CHINA"},
	{"VR", "OL72", "HONG KONG"},
	{"BV", "PL05", "TAIWAN"},
	{"VU", "MK82", "INDIA"},
	{"4S", "MJ96", "SRI LANKA"},
	{"AP", "MM63", "PAKISTAN"},
	{"HS", "OK03", "THAILAND"},
	{"E2", "OK03", "THAILAND"},
	{"9M2","OJ03", "W. MALAYSIA"},
	{"9M6","OJ85", "E. MALAYSIA"},
	{"9V", "OJ11", "SINGAPORE"},
	{"DU", "PK04", "PHILIPPINES"},
	{"YB", "OI33", "INDONESIA"},
	{"YC", "OI33", "INDONESIA"},
	{"YD", "OI33", "INDONESIA"},
	{"YE", "OI33", "INDONESIA"},
	{"YF", "OI33", "INDONESIA"},
	{"YG", "OI33", "INDONESIA"},
	{"YH", "OI33", "INDONESIA"},
	{"XV", "OK30", "VIETNAM"},
	{"VK6","OF87", "W. AUSTRALIA"},
	{"VK4","QG62", "QUEENSLAND / AU"},
	{"VK3","QF22", "VICTORIA / AU"},
	{"VK", "QF56", "AUSTRALIA"},
	{"ZL", "RE78", "NEW ZEALAND"},
	{"ZM", "RE78", "NEW ZEALAND"},
	{"FK", "RG37", "NEW CALEDONIA"},
	{"3D2","RH91", "FIJI"},
}

// Resolve an amateur radio callsign (e.g. "OH2B", "CS3B", "CT1ABC", "EA8/DL1XYZ", "W1AW/P")
// to its geographic Maidenhead center cell and human-readable DX region.
callsign_to_origin :: proc(raw_call: string) -> (grid: string, region: string, ok: bool) {
	if len(raw_call) < 3 || len(raw_call) > 14 {
		return "", "", false
	}

	// Copy uppercased callsign onto stack
	buf: [16]u8
	n := min(len(raw_call), len(buf))
	for i in 0 ..< n {
		c := raw_call[i]
		if c >= 'a' && c <= 'z' { c = c - 'a' + 'A' }
		buf[i] = c
	}
	s := string(buf[:n])

	// Handle portable slashes: e.g. "EA8/G3XYZ" -> TX location is "EA8"; "DL1ABC/P" -> "DL1ABC"
	lookup := s
	slash := strings.index_byte(s, '/')
	if slash >= 0 {
		left  := s[:slash]
		right := s[slash + 1:]
		if len(right) == 0 {
			lookup = left
		} else if right == "P" || right == "M" || right == "MM" || right == "AM" ||
		          right == "QRP" || right == "B" || right == "BCN" || right == "LH" ||
		          right == "A" || (len(right) == 1 && right[0] >= '0' && right[0] <= '9') {
			lookup = left
		} else if len(left) >= 1 && len(left) <= 4 && len(right) >= 4 {
			// Prefix/Callsign portable format (e.g. CT/DL1ABC -> transmitting from CT!)
			lookup = left
		} else {
			lookup = left
		}
	}

	if len(lookup) == 0 {
		return "", "", false
	}

	// 1. Exact check against all 18 worldwide 24/7 NCDXF/IARU IBP Beacons first!
	for b in IBP_BEACON_ORIGINS {
		if lookup == b.prefix {
			return b.grid, b.region, true
		}
	}

	// 2. Longest-prefix match against comprehensive ITU / DXCC amateur radio prefix table
	best_len := 0
	best_grid := ""
	best_reg  := ""
	for entry in ITU_PREFIX_ORIGINS {
		if len(entry.prefix) > best_len && strings.has_prefix(lookup, entry.prefix) {
			best_len  = len(entry.prefix)
			best_grid = entry.grid
			best_reg  = entry.region
		}
	}
	if best_len > 0 {
		return best_grid, best_reg, true
	}
	return "", "", false
}

// ---------------------------------------------------------------------------
// Worldwide Nearest-City & Country Geographic Database (145+ Major Cities)
// Computes exact spherical Haversine distance from any decoded (lat, lon)
// to display "NEAREST CITY, COUNTRY" cleanly beside every contact on the map!
// ---------------------------------------------------------------------------

World_City :: struct {
	city:    string,
	country: string,
	lat_deg: f64,
	lon_deg: f64,
}

WORLD_CITIES := [?]World_City {
	// Portugal (Mainland, Madeira & Azores)
	{"LISBON",        "PORTUGAL",        38.7223,   -9.1393},
	{"PORTO",         "PORTUGAL",        41.1579,   -8.6291},
	{"COIMBRA",       "PORTUGAL",        40.2033,   -8.4103},
	{"FARO",          "PORTUGAL",        37.0194,   -7.9322},
	{"FUNCHAL",       "MADEIRA / PT",    32.6669,  -16.9241},
	{"PONTA DELGADA", "AZORES / PT",     37.7412,  -25.6756},

	// Spain, Gibraltar, Andorra
	{"MADRID",        "SPAIN",           40.4168,   -3.7038},
	{"BARCELONA",     "SPAIN",           41.3874,    2.1686},
	{"SEVILLE",       "SPAIN",           37.3891,   -5.9845},
	{"VALENCIA",      "SPAIN",           39.4699,   -0.3763},
	{"BILBAO",        "SPAIN",           43.2630,   -2.9350},
	{"PALMA",         "BALEARICS / ES",  39.5696,    2.6502},
	{"LAS PALMAS",    "CANARY IS / ES",  28.1235,  -15.4363},
	{"GIBRALTAR",     "GIBRALTAR",       36.1408,   -5.3536},
	{"ANDORRA",       "ANDORRA",         42.5063,    1.5218},

	// UK & Ireland
	{"LONDON",        "UK",              51.5074,   -0.1278},
	{"MANCHESTER",    "UK",              53.4808,   -2.2426},
	{"EDINBURGH",     "SCOTLAND / UK",   55.9533,   -3.1883},
	{"CARDIFF",       "WALES / UK",      51.4816,   -3.1791},
	{"BELFAST",       "N. IRELAND / UK", 54.5973,   -5.9301},
	{"DUBLIN",        "IRELAND",         53.3498,   -6.2603},
	{"ST HELIER",     "JERSEY",          49.1880,   -2.1049},

	// Western & Central Europe
	{"PARIS",         "FRANCE",          48.8566,    2.3522},
	{"MARSEILLE",     "FRANCE",          43.2965,    5.3698},
	{"LYON",          "FRANCE",          45.7640,    4.8357},
	{"AJACCIO",       "CORSICA / FR",    41.9192,    8.7386},
	{"BRUSSELS",      "BELGIUM",         50.8503,    4.3517},
	{"AMSTERDAM",     "NETHERLANDS",     52.3676,    4.9041},
	{"LUXEMBOURG",    "LUXEMBOURG",      49.6116,    6.1319},
	{"BERLIN",        "GERMANY",         52.5200,   13.4050},
	{"FRANKFURT",     "GERMANY",         50.1109,    8.6821},
	{"MUNICH",        "GERMANY",         48.1351,   11.5820},
	{"HAMBURG",       "GERMANY",         53.5511,    9.9937},
	{"COLOGNE",       "GERMANY",         50.9375,    6.9603},
	{"ZURICH",        "SWITZERLAND",     47.3769,    8.5417},
	{"GENEVA",        "SWITZERLAND",     46.2044,    6.1432},
	{"VIENNA",        "AUSTRIA",         48.2082,   16.3738},
	{"ROME",          "ITALY",           41.9028,   12.4964},
	{"MILAN",         "ITALY",           45.4642,    9.1900},
	{"NAPLES",        "ITALY",           40.8518,   14.2681},
	{"PALERMO",       "SICILY / ITALY",  38.1157,   13.3615},
	{"CAGLIARI",      "SARDINIA / IT",   39.2238,    9.1217},
	{"VALLETTA",      "MALTA",           35.8989,   14.5146},

	// Northern Europe & Scandinavia
	{"COPENHAGEN",    "DENMARK",         55.6761,   12.5683},
	{"OSLO",          "NORWAY",          59.9139,   10.7522},
	{"BERGEN",        "NORWAY",          60.3913,    5.3221},
	{"TROMSO",        "NORWAY",          69.6492,   18.9553},
	{"STOCKHOLM",     "SWEDEN",          59.3293,   18.0686},
	{"GOTHENBURG",    "SWEDEN",          57.7089,   11.9746},
	{"HELSINKI",      "FINLAND",         60.1699,   24.9384},
	{"MARIEHAMN",     "ALAND / FI",      60.0973,   19.9348},
	{"REYKJAVIK",     "ICELAND",         64.1466,  -21.9426},
	{"TORSHAVN",      "FAROE IS",        62.0079,   -6.7910},
	{"NUUK",          "GREENLAND",       64.1835,  -51.7216},
	{"TALLINN",       "ESTONIA",         59.4370,   24.7536},
	{"RIGA",          "LATVIA",          56.9496,   24.1052},
	{"VILNIUS",       "LITHUANIA",       54.6872,   25.2797},

	// Eastern & Southeastern Europe
	{"WARSAW",        "POLAND",          52.2297,   21.0122},
	{"KRAKOW",        "POLAND",          50.0647,   19.9450},
	{"PRAGUE",        "CZECHIA",         50.0755,   14.4378},
	{"BRATISLAVA",    "SLOVAKIA",        48.1486,   17.1077},
	{"BUDAPEST",      "HUNGARY",         47.4979,   19.0402},
	{"LJUBLJANA",     "SLOVENIA",        46.0569,   14.5058},
	{"ZAGREB",        "CROATIA",         45.8150,   15.9819},
	{"SARAJEVO",      "BOSNIA",          43.8563,   18.4131},
	{"BELGRADE",      "SERBIA",          44.7866,   20.4489},
	{"PODGORICA",     "MONTENEGRO",      42.4304,   19.2594},
	{"SKOPJE",        "N. MACEDONIA",    41.9981,   21.4254},
	{"TIRANA",        "ALBANIA",         41.3275,   19.8187},
	{"BUCHAREST",     "ROMANIA",         44.4268,   26.1025},
	{"SOFIA",         "BULGARIA",        42.6977,   23.3219},
	{"ATHENS",        "GREECE",          37.9838,   23.7275},
	{"HERAKLION",     "CRETE / GREECE",  35.3387,   25.1442},
	{"NICOSIA",       "CYPRUS",          35.1856,   33.3823},

	// Russia, Ukraine, Belarus, Caucasus, Central Asia
	{"MOSCOW",        "RUSSIA",          55.7558,   37.6173},
	{"ST PETERSBURG", "RUSSIA",          59.9311,   30.3609},
	{"KALININGRAD",   "RUSSIA",          54.7104,   20.4522},
	{"YEKATERINBURG", "RUSSIA",          56.8389,   60.6057},
	{"NOVOSIBIRSK",   "RUSSIA",          55.0084,   82.9357},
	{"IRKUTSK",       "RUSSIA",          52.2870,  104.3050},
	{"VLADIVOSTOK",   "RUSSIA",          43.1155,  131.8855},
	{"KYIV",          "UKRAINE",         50.4501,   30.5234},
	{"MINSK",         "BELARUS",         53.9006,   27.5590},
	{"CHISINAU",      "MOLDOVA",         47.0105,   28.8638},
	{"TBILISI",       "GEORGIA",         41.7151,   44.8271},
	{"YEREVAN",       "ARMENIA",         40.1792,   44.4991},
	{"BAKU",          "AZERBAIJAN",      40.4093,   49.8671},
	{"ASTANA",        "KAZAKHSTAN",      51.1694,   71.4491},
	{"TASHKENT",      "UZBEKISTAN",      41.2995,   69.2401},

	// Middle East & Africa
	{"ISTANBUL",      "TURKEY",          41.0082,   28.9784},
	{"ANKARA",        "TURKEY",          39.9334,   32.8597},
	{"TEL AVIV",      "ISRAEL",          32.0853,   34.7818},
	{"BEIRUT",        "LEBANON",         33.8938,   35.5018},
	{"AMMAN",         "JORDAN",          31.9454,   35.9284},
	{"RIYADH",        "SAUDI ARABIA",    24.7136,   46.6753},
	{"DUBAI",         "U.A.E.",          25.2048,   55.2708},
	{"DOHA",          "QATAR",           25.2854,   51.5310},
	{"MUSCAT",        "OMAN",            23.5880,   58.3829},
	{"KUWAIT CITY",   "KUWAIT",          29.3759,   47.9774},
	{"CAIRO",         "EGYPT",           30.0444,   31.2357},
	{"CASABLANCA",    "MOROCCO",         33.5731,   -7.5898},
	{"ALGIERS",       "ALGERIA",         36.7538,    3.0588},
	{"TUNIS",         "TUNISIA",         36.8065,   10.1815},
	{"PRAIA",         "CAPE VERDE",      14.9330,  -23.5133},
	{"DAKAR",         "SENEGAL",         14.7167,  -17.4677},
	{"ACCRA",         "GHANA",            5.6037,   -0.1870},
	{"LAGOS",         "NIGERIA",          6.5244,    3.3792},
	{"NAIROBI",       "KENYA",           -1.2921,   36.8219},
	{"DAR ES SALAAM", "TANZANIA",        -6.7924,   39.2083},
	{"ADDIS ABABA",   "ETHIOPIA",         9.0320,   38.7469},
	{"LUANDA",        "ANGOLA",          -8.8390,   13.2894},
	{"MAPUTO",        "MOZAMBIQUE",     -25.9692,   32.5732},
	{"WINDHOEK",      "NAMIBIA",        -22.5609,   17.0658},
	{"GABORONE",      "BOTSWANA",       -24.6282,   25.9231},
	{"HARARE",        "ZIMBABWE",       -17.8252,   31.0335},
	{"JOHANNESBURG",  "SOUTH AFRICA",   -26.2041,   28.0473},
	{"CAPE TOWN",     "SOUTH AFRICA",   -33.9249,   18.4241},
	{"PORT LOUIS",    "MAURITIUS",      -20.1609,   57.5012},
	{"ANTANANARIVO",  "MADAGASCAR",     -18.8792,   47.5079},

	// North America & Caribbean
	{"NEW YORK",      "USA",             40.7128,  -74.0060},
	{"BOSTON",        "USA",             42.3601,  -71.0589},
	{"WASHINGTON DC", "USA",             38.9072,  -77.0369},
	{"ATLANTA",       "USA",             33.7490,  -84.3880},
	{"MIAMI",         "USA",             25.7617,  -80.1918},
	{"DALLAS",        "USA",             32.7767,  -96.7970},
	{"DETROIT",       "USA",             42.3314,  -83.0458},
	{"CHICAGO",       "USA",             41.8781,  -87.6298},
	{"DENVER",        "USA",             39.7392, -104.9903},
	{"SEATTLE",       "USA",             47.6062, -122.3321},
	{"SAN FRANCISCO", "USA",             37.7749, -122.4194},
	{"LOS ANGELES",   "USA",             34.0522, -118.2437},
	{"ANCHORAGE",     "ALASKA / USA",    61.2181, -149.9003},
	{"HONOLULU",      "HAWAII / USA",    21.3069, -157.8583},
	{"SAN JUAN",      "PUERTO RICO",     18.4655,  -66.1057},
	{"HALIFAX",       "CANADA",          44.6488,  -63.5752},
	{"MONTREAL",      "CANADA",          45.5017,  -73.5673},
	{"TORONTO",       "CANADA",          43.6532,  -79.3832},
	{"VANCOUVER",     "CANADA",          49.2827, -123.1207},
	{"ST JOHNS",      "CANADA",          47.5615,  -52.7126},
	{"EUREKA",        "NUNAVUT / CA",    79.9889,  -85.9408},
	{"MEXICO CITY",   "MEXICO",          19.4326,  -99.1332},
	{"HAVANA",        "CUBA",            23.1136,  -82.3666},
	{"SANTO DOMINGO", "DOMINICAN REP",   18.4861,  -69.9312},
	{"SAN JOSE",      "COSTA RICA",       9.9281,  -84.0907},
	{"PANAMA CITY",   "PANAMA",           8.9824,  -79.5199},
	{"HAMILTON",      "BERMUDA",         32.2948,  -64.7814},

	// South America
	{"RIO DE JANEIRO","BRAZIL",         -22.9068,  -43.1729},
	{"SAO PAULO",     "BRAZIL",         -23.5505,  -46.6333},
	{"BRASILIA",      "BRAZIL",         -15.7975,  -47.8919},
	{"RECIFE",        "BRAZIL",          -8.0476,  -34.8770},
	{"BUENOS AIRES",  "ARGENTINA",      -34.6037,  -58.3816},
	{"MONTEVIDEO",    "URUGUAY",        -34.9011,  -56.1645},
	{"SANTIAGO",      "CHILE",          -33.4489,  -70.6693},
	{"ASUNCION",      "PARAGUAY",       -25.2637,  -57.5759},
	{"LA PAZ",        "BOLIVIA",        -16.4897,  -68.1193},
	{"LIMA",          "PERU",           -12.0464,  -77.0428},
	{"QUITO",         "ECUADOR",         -0.1807,  -78.4678},
	{"BOGOTA",        "COLOMBIA",         4.7110,  -74.0721},
	{"CARACAS",       "VENEZUELA",       10.4806,  -66.9036},
	{"CAYENNE",       "FR. GUIANA",       4.9224,  -52.3135},

	// Asia & Oceania
	{"TOKYO",         "JAPAN",           35.6762,  139.6503},
	{"OSAKA",         "JAPAN",           34.6937,  135.5023},
	{"SAPPORO",       "JAPAN",           43.0618,  141.3545},
	{"SEOUL",         "SOUTH KOREA",     37.5665,  126.9780},
	{"BEIJING",       "CHINA",           39.9042,  116.4074},
	{"SHANGHAI",      "CHINA",           31.2304,  121.4737},
	{"HONG KONG",     "HONG KONG",       22.3193,  114.1694},
	{"TAIPEI",        "TAIWAN",          25.0330,  121.5654},
	{"NEW DELHI",     "INDIA",           28.6139,   77.2090},
	{"MUMBAI",        "INDIA",           19.0760,   72.8777},
	{"COLOMBO",       "SRI LANKA",        6.9271,   79.8612},
	{"KARACHI",       "PAKISTAN",        24.8607,   67.0011},
	{"BANGKOK",       "THAILAND",        13.7563,  100.5018},
	{"KUALA LUMPUR",  "MALAYSIA",         3.1390,  101.6869},
	{"SINGAPORE",     "SINGAPORE",        1.3521,  103.8198},
	{"MANILA",        "PHILIPPINES",     14.5995,  120.9842},
	{"JAKARTA",       "INDONESIA",       -6.2088,  106.8456},
	{"HO CHI MINH",   "VIETNAM",         10.8231,  106.6297},
	{"SYDNEY",        "AUSTRALIA",      -33.8688,  151.2093},
	{"MELBOURNE",     "AUSTRALIA",      -37.8136,  144.9631},
	{"BRISBANE",      "AUSTRALIA",      -27.4705,  153.0260},
	{"PERTH",         "AUSTRALIA",      -31.9505,  115.8605},
	{"AUCKLAND",      "NEW ZEALAND",    -36.8485,  174.7633},
	{"WELLINGTON",    "NEW ZEALAND",    -41.2865,  174.7762},
	{"NOUMEA",        "NEW CALEDONIA",  -22.2758,  166.4580},
	{"SUVA",          "FIJI",           -18.1416,  178.4419},
}

// Find the exact nearest world city & country to (lat_deg, lon_deg) via Haversine great-circle distance
nearest_city_and_country :: proc(lat_deg, lon_deg: f64) -> (city: string, country: string, city_dist_km: f64) {
	best_d := 1.0e12
	best_c := "DX"
	best_k := "WORLD"
	for wc in WORLD_CITIES {
		d, _ := great_circle_distance_bearing(lat_deg, lon_deg, wc.lat_deg, wc.lon_deg)
		if d < best_d {
			best_d = d
			best_c = wc.city
			best_k = wc.country
		}
	}
	return best_c, best_k, best_d
}

// ---------------------------------------------------------------------------
// High-Resolution Natural Earth 1:50m World Land Coastlines & Country Borders
// Embedded directly inside the standalone executable via #load (zero external files!):
//   - 1,060 coastline rings (21,608 vertices at 0.01 deg / ~1.1 km precision!)
//   -   388 national land borders (3,806 vertices)
// ---------------------------------------------------------------------------

WORLD_GEO_50M_BIN :: #load("world_geo_50m.bin")

World_Geo_Dataset :: struct {
	loaded:       bool,
	all_pts:      []Geo_Point,
	coast_rings:  [][]Geo_Point,
	border_lines: [][]Geo_Point,
}

g_world_geo: World_Geo_Dataset

world_geo_ensure_loaded :: proc() -> ^World_Geo_Dataset {
	if g_world_geo.loaded {
		return &g_world_geo
	}
	data := WORLD_GEO_50M_BIN
	if len(data) < 12 || data[0] != 'W' || data[1] != 'G' || data[2] != 'E' || data[3] != 'O' {
		g_world_geo.loaded = true
		return &g_world_geo
	}

	read_u32_le :: proc(d: []u8, off: int) -> u32 {
		return u32(d[off]) | (u32(d[off + 1]) << 8) | (u32(d[off + 2]) << 16) | (u32(d[off + 3]) << 24)
	}
	read_u16_le :: proc(d: []u8, off: int) -> u16 {
		return u16(d[off]) | (u16(d[off + 1]) << 8)
	}
	read_i16_le :: proc(d: []u8, off: int) -> i16 {
		return i16(u16(d[off]) | (u16(d[off + 1]) << 8))
	}

	n_coast  := int(read_u32_le(data, 4))
	n_border := int(read_u32_le(data, 8))

	// First pass: count total points for one contiguous cache-friendly allocation
	off := 12
	total_pts := 0
	for _ in 0 ..< (n_coast + n_border) {
		if off + 2 > len(data) { break }
		cnt := int(read_u16_le(data, off))
		off += 2 + cnt * 4
		total_pts += cnt
	}

	g_world_geo.all_pts      = make([]Geo_Point, total_pts)
	g_world_geo.coast_rings  = make([][]Geo_Point, n_coast)
	g_world_geo.border_lines = make([][]Geo_Point, n_border)

	// Second pass: decode fixed-point centidegree (0.01 deg) coordinates to f64
	off = 12
	pt_cursor := 0
	for i in 0 ..< n_coast {
		if off + 2 > len(data) { break }
		cnt := int(read_u16_le(data, off))
		off += 2
		start := pt_cursor
		for _ in 0 ..< cnt {
			if off + 4 > len(data) { break }
			lon_q := read_i16_le(data, off)
			lat_q := read_i16_le(data, off + 2)
			off += 4
			g_world_geo.all_pts[pt_cursor] = Geo_Point{f64(lon_q) * 0.01, f64(lat_q) * 0.01}
			pt_cursor += 1
		}
		g_world_geo.coast_rings[i] = g_world_geo.all_pts[start:pt_cursor]
	}
	for i in 0 ..< n_border {
		if off + 2 > len(data) { break }
		cnt := int(read_u16_le(data, off))
		off += 2
		start := pt_cursor
		for _ in 0 ..< cnt {
			if off + 4 > len(data) { break }
			lon_q := read_i16_le(data, off)
			lat_q := read_i16_le(data, off + 2)
			off += 4
			g_world_geo.all_pts[pt_cursor] = Geo_Point{f64(lon_q) * 0.01, f64(lat_q) * 0.01}
			pt_cursor += 1
		}
		g_world_geo.border_lines[i] = g_world_geo.all_pts[start:pt_cursor]
	}

	g_world_geo.loaded = true
	return &g_world_geo
}

// ============================================================================
// ASYNC ONLINE OFFICIAL CALLSIGN REGISTRY REVERSE CITY / GRID LOOKUP ENGINE
//
// Queries official free public amateur radio registries asynchronously on a
// dedicated background worker thread (ZERO real-time DSP or 60 FPS GUI stall!):
//   1. HamDB Official Registry  (https://api.hamdb.org/v1/<CALL>/json/CW285K)
//      — US FCC ULS, Canada ISED, Australia ACMA, International: city, state,
//        country, exact lat/lon & 6-char Maidenhead grid!
//   2. Callook Official FCC ULS (https://callook.info/<CALL>/json)
//      — Official US FCC license record: exact city, state, lat/lon, gridsquare
//   3. RadioID Worldwide DB     (https://radioid.net/api/dmr/user/?callsign=<CALL>)
//      — 250,000+ licensed hams across Portugal (CT/CS/CR), Europe, World:
//        registered city, state, country!
//   4. City-to-Coords Geocode   (Local 145+ city table -> OpenStreetMap Nominatim)
//      — Resolves registered towns (e.g. Coimbra, Aveiro, Newington) to exact
//        (lat, lon) & 6-char Maidenhead grid cell!
// ============================================================================

Callsign_Online_Result :: struct {
	call_buf:    [16]u8,
	call_len:    int,
	city_buf:    [32]u8,
	city_len:    int,
	state_buf:   [24]u8,
	state_len:   int,
	country_buf: [28]u8,
	country_len: int,
	grid_buf:    [8]u8,
	grid_len:    int,
	source_buf:  [16]u8,
	source_len:  int,
	lat_deg:     f64,
	lon_deg:     f64,
	has_latlon:  bool,
	found:       bool,
}

copy_upper_trimmed :: proc(dst: []u8, src: string) -> int {
	s := strings.trim_space(src)
	n := min(len(s), len(dst))
	for i in 0 ..< n {
		c := s[i]
		if c >= 'a' && c <= 'z' { c = c - 'a' + 'A' }
		// Keep ASCII-safe characters for WWII CRT display
		if c < 32 || c > 126 { c = ' ' }
		dst[i] = c
	}
	return n
}

// Sanitize a raw callsign (strip portable /P, /M, /QRP etc., keep strictly [A-Z0-9])
sanitize_callsign_for_registry :: proc(raw_call: string, out_buf: ^[16]u8) -> string {
	s := strings.trim_space(raw_call)
	// Strip portable suffixes like W1AW/P or CT/DL1ABC -> choose core callsign
	slash := strings.index_byte(s, '/')
	if slash >= 0 {
		left  := s[:slash]
		right := s[slash + 1:]
		s = right if (len(left) <= 4 && len(right) >= 4) else left
	}
	n := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 'a' && c <= 'z' { c = c - 'a' + 'A' }
		if (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
			if n < len(out_buf) {
				out_buf[n] = c
				n += 1
			}
		}
	}
	return string(out_buf[:n])
}

// URL-encode a simple ASCII city/country string safely (no shell involved!)
url_encode_simple :: proc(s: string, out_buf: []u8) -> string {
	hex := "0123456789ABCDEF"
	n := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' {
			if n < len(out_buf) {
				out_buf[n] = c
				n += 1
			}
		} else if c == ' ' {
			if n + 3 <= len(out_buf) {
				out_buf[n]     = '%'
				out_buf[n + 1] = '2'
				out_buf[n + 2] = '0'
				n += 3
			}
		} else {
			if n + 3 <= len(out_buf) {
				out_buf[n]     = '%'
				out_buf[n + 1] = hex[(c >> 4) & 0xF]
				out_buf[n + 2] = hex[c & 0xF]
				n += 3
			}
		}
	}
	return string(out_buf[:n])
}

// Instant local city match against our 145+ WORLD_CITIES database before hitting Nominatim
lookup_city_in_local_db :: proc(city: string, country: string) -> (lat_deg, lon_deg: f64, ok: bool) {
	if len(city) < 2 {
		return 0, 0, false
	}
	for wc in WORLD_CITIES {
		if strings.equal_fold(wc.city, city) {
			if len(country) == 0 || strings.contains(wc.country, country) || strings.contains(country, wc.country) ||
			   (strings.equal_fold(country, "UNITED STATES") && strings.contains(wc.country, "USA")) ||
			   (strings.equal_fold(country, "UNITED KINGDOM") && strings.contains(wc.country, "UK")) {
				return wc.lat_deg, wc.lon_deg, true
			}
		}
	}
	return 0, 0, false
}

// Parse Official HamDB JSON response (pure Odin core:encoding/json)
parse_hamdb_json :: proc(data: []u8, call: string) -> (res: Callsign_Online_Result, ok: bool) {
	HamDB_Callsign :: struct {
		call:    string,
		grid:    string,
		lat:     string,
		lon:     string,
		addr2:   string,
		state:   string,
		country: string,
	}
	HamDB_Msg :: struct {
		status: string,
	}
	HamDB_Inner :: struct {
		callsign: HamDB_Callsign,
		messages: HamDB_Msg,
	}
	HamDB_Root :: struct {
		hamdb: HamDB_Inner,
	}

	root: HamDB_Root
	err := json.unmarshal(data, &root, allocator = context.temp_allocator)
	if err != nil {
		return res, false
	}
	if !strings.equal_fold(strings.trim_space(root.hamdb.messages.status), "OK") {
		return res, false
	}
	cs := root.hamdb.callsign
	city := strings.trim_space(cs.addr2)
	ctry := strings.trim_space(cs.country)
	grid := strings.trim_space(cs.grid)
	lat, lat_ok := strconv.parse_f64(strings.trim_space(cs.lat))
	lon, lon_ok := strconv.parse_f64(strings.trim_space(cs.lon))
	valid_ll := lat_ok && lon_ok && !(math.abs(lat) < 0.001 && math.abs(lon) < 0.001) &&
	            lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0

	if len(city) == 0 && !valid_ll && !is_valid_maidenhead(grid) {
		return res, false
	}

	res.call_len    = copy_upper_trimmed(res.call_buf[:], call)
	res.city_len    = copy_upper_trimmed(res.city_buf[:], city)
	res.state_len   = copy_upper_trimmed(res.state_buf[:], cs.state)
	res.country_len = copy_upper_trimmed(res.country_buf[:], "USA" if strings.equal_fold(ctry, "United States") else ctry)
	res.source_len  = copy_upper_trimmed(res.source_buf[:], "HAMDB")
	if is_valid_maidenhead(grid) {
		res.grid_len = min(len(grid), len(res.grid_buf))
		for i in 0 ..< res.grid_len { res.grid_buf[i] = grid[i] }
	}
	if valid_ll {
		res.lat_deg    = lat
		res.lon_deg    = lon
		res.has_latlon = true
	} else if res.grid_len >= 4 {
		glat, glon, _, _, _, _, gok := maidenhead_to_latlon(string(res.grid_buf[:res.grid_len]))
		if gok {
			res.lat_deg    = glat
			res.lon_deg    = glon
			res.has_latlon = true
		}
	}
	res.found = true
	return res, true
}

// Parse Official FCC ULS Callook.info JSON response (pure Odin core:encoding/json)
parse_callook_json :: proc(data: []u8, call: string) -> (res: Callsign_Online_Result, ok: bool) {
	Callook_Addr :: struct {
		line2: string, // e.g. "NEWINGTON, CT 06111"
	}
	Callook_Loc :: struct {
		latitude:   string,
		longitude:  string,
		gridsquare: string,
	}
	Callook_Root :: struct {
		status:   string,
		address:  Callook_Addr,
		location: Callook_Loc,
	}

	root: Callook_Root
	err := json.unmarshal(data, &root, allocator = context.temp_allocator)
	if err != nil || !strings.equal_fold(strings.trim_space(root.status), "VALID") {
		return res, false
	}

	// Parse "NEWINGTON, CT 06111" -> city="NEWINGTON", state="CT"
	l2 := strings.trim_space(root.address.line2)
	city := l2
	state := ""
	comma := strings.index_byte(l2, ',')
	if comma >= 0 {
		city = strings.trim_space(l2[:comma])
		rest := strings.trim_space(l2[comma + 1:])
		sp := strings.index_byte(rest, ' ')
		state = rest[:sp] if sp > 0 else rest
	}

	lat, lat_ok := strconv.parse_f64(strings.trim_space(root.location.latitude))
	lon, lon_ok := strconv.parse_f64(strings.trim_space(root.location.longitude))
	valid_ll := lat_ok && lon_ok && !(math.abs(lat) < 0.001 && math.abs(lon) < 0.001)
	grid := strings.trim_space(root.location.gridsquare)

	if len(city) == 0 && !valid_ll && !is_valid_maidenhead(grid) {
		return res, false
	}

	res.call_len    = copy_upper_trimmed(res.call_buf[:], call)
	res.city_len    = copy_upper_trimmed(res.city_buf[:], city)
	res.state_len   = copy_upper_trimmed(res.state_buf[:], state)
	res.country_len = copy_upper_trimmed(res.country_buf[:], "USA")
	res.source_len  = copy_upper_trimmed(res.source_buf[:], "FCC ULS")
	if is_valid_maidenhead(grid) {
		res.grid_len = min(len(grid), len(res.grid_buf))
		for i in 0 ..< res.grid_len { res.grid_buf[i] = grid[i] }
	}
	if valid_ll {
		res.lat_deg    = lat
		res.lon_deg    = lon
		res.has_latlon = true
	}
	res.found = true
	return res, true
}

// Parse Worldwide RadioID.net Licensed Amateur JSON response (Portugal CT, Europe, Worldwide!)
parse_radioid_json :: proc(data: []u8, call: string) -> (res: Callsign_Online_Result, ok: bool) {
	RadioID_User :: struct {
		callsign: string,
		city:     string,
		state:    string,
		country:  string,
	}
	RadioID_Root :: struct {
		count:   int,
		results: []RadioID_User,
	}

	root: RadioID_Root
	err := json.unmarshal(data, &root, allocator = context.temp_allocator)
	if err != nil || len(root.results) == 0 {
		return res, false
	}
	u := root.results[0]
	city := strings.trim_space(u.city)
	ctry := strings.trim_space(u.country)
	if len(city) == 0 && len(ctry) == 0 {
		return res, false
	}

	res.call_len    = copy_upper_trimmed(res.call_buf[:], call)
	res.city_len    = copy_upper_trimmed(res.city_buf[:], city)
	res.state_len   = copy_upper_trimmed(res.state_buf[:], u.state)
	res.country_len = copy_upper_trimmed(res.country_buf[:], "USA" if strings.equal_fold(ctry, "United States") else ctry)
	res.source_len  = copy_upper_trimmed(res.source_buf[:], "RADIOID")
	res.found = true
	return res, true
}

// Parse OpenStreetMap Nominatim JSON geocoder response [{"lat":"...","lon":"..."}]
parse_nominatim_json :: proc(data: []u8) -> (lat_deg, lon_deg: f64, ok: bool) {
	Nom_Item :: struct {
		lat: string,
		lon: string,
	}
	items: []Nom_Item
	err := json.unmarshal(data, &items, allocator = context.temp_allocator)
	if err != nil || len(items) == 0 {
		return 0, 0, false
	}
	lat, lat_ok := strconv.parse_f64(strings.trim_space(items[0].lat))
	lon, lon_ok := strconv.parse_f64(strings.trim_space(items[0].lon))
	if !lat_ok || !lon_ok {
		return 0, 0, false
	}
	return lat, lon, true
}

// Safe direct execve HTTP GET via /usr/bin/curl (no shell, short 4s timeout!)
http_get_json :: proc(url: string) -> (body: []u8, ok: bool) {
	state, stdout, stderr, err := os.process_exec(
		os.Process_Desc {
			command = []string{"curl", "-fsS", "--max-time", "4", "-A", "CW-285K-AmateurRadio/1.0", url},
		},
		context.allocator,
	)
	delete(stderr)
	if err != nil || state.exit_code != 0 || len(stdout) == 0 {
		delete(stdout)
		return nil, false
	}
	return stdout, true
}

// Perform complete official internet callsign registry lookup (called ONLY on background thread!)
lookup_callsign_online_sync :: proc(raw_call: string) -> Callsign_Online_Result {
	defer free_all(context.temp_allocator)
	res: Callsign_Online_Result
	san_buf: [16]u8
	call := sanitize_callsign_for_registry(raw_call, &san_buf)
	if len(call) < 3 {
		return res
	}
	res.call_len = copy_upper_trimmed(res.call_buf[:], call)

	// 1. Official HamDB Registry (FCC US, ISED Canada, International)
	{
		url := fmt.tprintf("https://api.hamdb.org/v1/%s/json/CW285K", call)
		if body, ok := http_get_json(url); ok {
			defer delete(body)
			if r, rok := parse_hamdb_json(body, call); rok {
				res = r
			}
		}
	}

	// 2. Official FCC ULS Mirror via Callook.info (if HamDB had no record)
	if !res.found {
		url := fmt.tprintf("https://callook.info/%s/json", call)
		if body, ok := http_get_json(url); ok {
			defer delete(body)
			if r, rok := parse_callook_json(body, call); rok {
				res = r
			}
		}
	}

	// 3. Worldwide RadioID.net Licensed Amateur DB (Portugal CT, EU, Worldwide!)
	if !res.found {
		url := fmt.tprintf("https://radioid.net/api/dmr/user/?callsign=%s", call)
		if body, ok := http_get_json(url); ok {
			defer delete(body)
			if r, rok := parse_radioid_json(body, call); rok {
				res = r
			}
		}
	}

	if !res.found {
		return res
	}

	// 4. If registry gave exact City + Country without lat/lon, geocode City -> (lat, lon)!
	city_s := string(res.city_buf[:res.city_len])
	ctry_s := string(res.country_buf[:res.country_len])
	if !res.has_latlon && len(city_s) > 0 {
		if llat, llon, lok := lookup_city_in_local_db(city_s, ctry_s); lok {
			res.lat_deg = llat
			res.lon_deg = llon
			res.has_latlon = true
		} else {
			c_enc_buf: [96]u8
			k_enc_buf: [96]u8
			c_enc := url_encode_simple(city_s, c_enc_buf[:])
			k_enc := url_encode_simple(ctry_s, k_enc_buf[:])
			nom_url := fmt.tprintf("https://nominatim.openstreetmap.org/search?city=%s&country=%s&format=json&limit=1", c_enc, k_enc)
			if body, ok := http_get_json(nom_url); ok {
				defer delete(body)
				if nlat, nlon, nok := parse_nominatim_json(body); nok {
					res.lat_deg = nlat
					res.lon_deg = nlon
					res.has_latlon = true
				}
			}
		}
	}

	// 5. Fill 6-character Maidenhead grid & fallback city/country if coordinates resolved
	if res.has_latlon {
		if res.grid_len < 4 {
			g6: [6]u8
			gs := latlon_to_maidenhead(res.lat_deg, res.lon_deg, &g6)
			res.grid_len = 6
			for i in 0 ..< 6 { res.grid_buf[i] = gs[i] }
		}
		if res.city_len == 0 {
			nc, nk, _ := nearest_city_and_country(res.lat_deg, res.lon_deg)
			res.city_len    = copy_upper_trimmed(res.city_buf[:], nc)
			res.country_len = copy_upper_trimmed(res.country_buf[:], nk)
		}
	}

	return res
}

LOOKUP_QUEUE_CAP :: 32
LOOKUP_CACHE_CAP :: 256

Callsign_Lookup_Engine :: struct {
	mutex:      sync.Mutex,
	cond:       sync.Cond,
	worker:     ^thread.Thread,
	shutdown:   bool,

	req_calls:  [LOOKUP_QUEUE_CAP][16]u8,
	req_lens:   [LOOKUP_QUEUE_CAP]int,
	req_head:   int,
	req_tail:   int,

	res_items:  [LOOKUP_QUEUE_CAP]Callsign_Online_Result,
	res_head:   int,
	res_tail:   int,

	cache_keys: [LOOKUP_CACHE_CAP][16]u8,
	cache_lens: [LOOKUP_CACHE_CAP]int,
	cache_vals: [LOOKUP_CACHE_CAP]Callsign_Online_Result,
	cache_cnt:  int,
}

callsign_lookup_worker_proc :: proc(t: ^thread.Thread) {
	eng := (^Callsign_Lookup_Engine)(t.data)
	for {
		call_buf: [16]u8
		call_len := 0

		sync.mutex_lock(&eng.mutex)
		for !eng.shutdown && eng.req_head == eng.req_tail {
			sync.cond_wait(&eng.cond, &eng.mutex)
		}
		if eng.shutdown {
			sync.mutex_unlock(&eng.mutex)
			return
		}
		idx := eng.req_head % LOOKUP_QUEUE_CAP
		call_buf = eng.req_calls[idx]
		call_len = eng.req_lens[idx]
		eng.req_head += 1
		sync.mutex_unlock(&eng.mutex)

		call_s := string(call_buf[:call_len])
		res := lookup_callsign_online_sync(call_s)

		sync.mutex_lock(&eng.mutex)
		// Store in cache (both hits and misses prevent redundant internet traffic!)
		if eng.cache_cnt < LOOKUP_CACHE_CAP {
			ci := eng.cache_cnt
			eng.cache_keys[ci] = call_buf
			eng.cache_lens[ci] = call_len
			eng.cache_vals[ci] = res
			eng.cache_cnt += 1
		}
		if res.found && (eng.res_tail - eng.res_head) < LOOKUP_QUEUE_CAP {
			ri := eng.res_tail % LOOKUP_QUEUE_CAP
			eng.res_items[ri] = res
			eng.res_tail += 1
		}
		sync.mutex_unlock(&eng.mutex)
	}
}

callsign_lookup_engine_create :: proc() -> ^Callsign_Lookup_Engine {
	eng := new(Callsign_Lookup_Engine)
	t := thread.create(callsign_lookup_worker_proc)
	t.data = eng
	eng.worker = t
	thread.start(t)
	return eng
}

callsign_lookup_engine_destroy :: proc(eng: ^Callsign_Lookup_Engine) {
	if eng == nil {
		return
	}
	sync.mutex_lock(&eng.mutex)
	eng.shutdown = true
	sync.cond_broadcast(&eng.cond)
	sync.mutex_unlock(&eng.mutex)
	if eng.worker != nil {
		thread.join(eng.worker)
		thread.destroy(eng.worker)
		eng.worker = nil
	}
	free(eng)
}

// Non-blocking enqueue of a newly decoded CW callsign for official registry reverse city lookup
callsign_lookup_enqueue :: proc(eng: ^Callsign_Lookup_Engine, raw_call: string) {
	if eng == nil || len(raw_call) < 3 {
		return
	}
	san_buf: [16]u8
	call := sanitize_callsign_for_registry(raw_call, &san_buf)
	if len(call) < 3 {
		return
	}

	sync.mutex_lock(&eng.mutex)
	defer sync.mutex_unlock(&eng.mutex)

	// Already cached? Immediately re-emit if found, otherwise skip!
	for i in 0 ..< eng.cache_cnt {
		if strings.equal_fold(string(eng.cache_keys[i][:eng.cache_lens[i]]), call) {
			if eng.cache_vals[i].found && (eng.res_tail - eng.res_head) < LOOKUP_QUEUE_CAP {
				ri := eng.res_tail % LOOKUP_QUEUE_CAP
				eng.res_items[ri] = eng.cache_vals[i]
				eng.res_tail += 1
			}
			return
		}
	}

	// Already queued?
	for p := eng.req_head; p < eng.req_tail; p += 1 {
		idx := p % LOOKUP_QUEUE_CAP
		if strings.equal_fold(string(eng.req_calls[idx][:eng.req_lens[idx]]), call) {
			return
		}
	}

	if (eng.req_tail - eng.req_head) < LOOKUP_QUEUE_CAP {
		idx := eng.req_tail % LOOKUP_QUEUE_CAP
		eng.req_calls[idx] = san_buf
		eng.req_lens[idx]  = len(call)
		eng.req_tail += 1
		sync.cond_signal(&eng.cond)
	}
}

// Non-blocking drain of completed online registry lookups
callsign_lookup_try_pop :: proc(eng: ^Callsign_Lookup_Engine) -> (res: Callsign_Online_Result, ok: bool) {
	if eng == nil {
		return res, false
	}
	sync.mutex_lock(&eng.mutex)
	defer sync.mutex_unlock(&eng.mutex)
	if eng.res_head == eng.res_tail {
		return res, false
	}
	ri := eng.res_head % LOOKUP_QUEUE_CAP
	res = eng.res_items[ri]
	eng.res_head += 1
	return res, true
}
