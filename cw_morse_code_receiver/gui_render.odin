package main

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"

import "vendor:sdl3"
import stbtt "vendor:stb/truetype"

// ============================================================================
// WWII U.S. ARMY SIGNAL CORPS GREEN-TONE GPU RENDERER & 4K FONT ATLAS
// Built purely on Odin vendor:sdl3 + vendor:stb/truetype.
// Designed natively for 3840 x 2160 (4K UHD) Fullscreen presentation.
// ============================================================================

LOGICAL_W :: 3840
LOGICAL_H :: 2160

RGBA :: [4]u8

// Authentic WWII U.S. Signal Corps Olive-Drab & P1 Phosphor CRT Green Palette
COL_CHASSIS_DARK   :: RGBA{  9,  15,  10, 255}  // Outer crinkle-enamel steel
COL_PANEL_BG       :: RGBA{ 18,  29,  20, 255}  // Olive-drab panel face
COL_PANEL_INNER    :: RGBA{ 24,  38,  26, 255}  // Raised control subplate
COL_PANEL_HI       :: RGBA{ 56,  84,  58, 255}  // Machined bevel highlight
COL_PANEL_LO       :: RGBA{  7,  12,   8, 255}  // Recessed shadow bevel
COL_BRASS_OLIVE    :: RGBA{112, 134,  88, 255}  // Aged military olive-brass trim
COL_BRASS_BRIGHT   :: RGBA{178, 194, 122, 255}  // Polished brass contact / accent
COL_BRASS_DARK     :: RGBA{ 58,  70,  46, 255}  // Dark knurled bezel
COL_CRT_BG         :: RGBA{  3,  11,   5, 255}  // Deep curved CRT phosphor glass
COL_CRT_GRID       :: RGBA{ 18,  52,  25, 255}  // Etched CRT graticule line
COL_CRT_GRID_SUB   :: RGBA{ 11,  34,  16, 255}  // Fine graticule line
COL_PHOSPHOR       :: RGBA{ 48, 240,  96, 255}  // Classic P1 green phosphor
COL_PHOSPHOR_HI    :: RGBA{150, 255, 174, 255}  // Bright P1 phosphor core
COL_PHOSPHOR_DIM   :: RGBA{ 24, 128,  52, 255}  // Afterglow / secondary trace
COL_AMBER_GREEN    :: RGBA{222, 245,  74, 255}  // WWII tungsten / weak-signal alert
COL_GOLD_SIGNAL    :: RGBA{242, 206,  72, 255}  // Maidenhead / geodesic highlight
COL_TEXT_STENCIL   :: RGBA{204, 228, 196, 255}  // Engraved Signal Corps white-sage
COL_TEXT_MUTED     :: RGBA{118, 152, 114, 255}  // Secondary etched label
COL_ALERT_RED      :: RGBA{235,  72,  56, 255}  // Overload / clip jewel lamp
COL_BTN_IDLE       :: RGBA{ 24,  39,  27, 255}
COL_BTN_HOVER      :: RGBA{ 34,  56,  38, 255}
COL_BTN_ACTIVE     :: RGBA{ 22,  76,  36, 255}

rgba_to_fcolor :: proc(col: RGBA) -> sdl3.FColor {
	return sdl3.FColor{
		f32(col.r) / 255.0,
		f32(col.g) / 255.0,
		f32(col.b) / 255.0,
		f32(col.a) / 255.0,
	}
}

// ---------------------------------------------------------------------------
// High-DPI Baked TrueType Font Atlas (stb_truetype -> SDL3 Texture)
// ---------------------------------------------------------------------------

Font_Size_Id :: enum {
	XS = 0, // 17 px
	SM,     // 21 px
	MD,     // 26 px
	LG,     // 34 px
	XL,     // 46 px
	FREQ,   // 86 px (Main WWII Illuminated Frequency Drum)
}

FONT_PIXEL_SIZES := [Font_Size_Id]f32 {
	.XS   = 17.0,
	.SM   = 21.0,
	.MD   = 26.0,
	.LG   = 34.0,
	.XL   = 46.0,
	.FREQ = 86.0,
}

FONT_FIRST_CHAR :: 32
FONT_NUM_CHARS  :: 96 // ASCII 32..127

Baked_Font :: struct {
	tex:        ^sdl3.Texture,
	atlas_w:    c.int,
	atlas_h:    c.int,
	pixel_h:    f32,
	ascent:     f32,
	chars:      [FONT_NUM_CHARS]stbtt.bakedchar,
	loaded:     bool,
}

Gfx_Ctx :: struct {
	window:      ^sdl3.Window,
	renderer:    ^sdl3.Renderer,
	fonts:       [Font_Size_Id]Baked_Font,
	fonts_ready: bool,
	wf_tex:      ^sdl3.Texture,
	wf_pixels:   []u32, // WATERFALL_WIDTH * WATERFALL_HEIGHT RGBA32
	wf_last_seq: u64,
}

gfx_load_fonts :: proc(g: ^Gfx_Ctx) {
	// Search crisp military-grade monospace & bold TrueType fonts installed on Linux
	candidates := [?]string {
		"/usr/share/fonts/liberation/LiberationMono-Bold.ttf",
		"/usr/share/fonts/TTF/JetBrainsMonoNerdFont-Regular.ttf",
		"/usr/share/fonts/noto/NotoSansMono-ExtraBold.ttf",
		"/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
		"/usr/share/fonts/TTF/BlexMonoNerdFontMono-Medium.ttf",
		"/usr/share/fonts/dejavu/DejaVuSansMono-Bold.ttf",
	}

	ttf_data: []u8
	found := false
	for path in candidates {
		data, err := os.read_entire_file(path, context.allocator)
		if err == nil && len(data) > 0 {
			ttf_data = data
			found = true
			fmt.printfln("[GUI] Loaded 4K WWII TrueType font: %s", path)
			break
		}
	}
	if !found {
		fmt.eprintln("[GUI] Warning: No system TTF found, using SDL3 built-in fallback font")
		return
	}
	defer delete(ttf_data)

	for fid in Font_Size_Id {
		ph := FONT_PIXEL_SIZES[fid]
		aw: c.int = 512
		ah: c.int = 512
		if ph >= 44.0 {
			aw = 1024
			ah = 1024
		}

		alpha_bmp := make([]u8, int(aw) * int(ah))
		defer delete(alpha_bmp)

		bf := &g.fonts[fid]
		bf.atlas_w = aw
		bf.atlas_h = ah
		bf.pixel_h = ph

		res := stbtt.BakeFontBitmap(
			raw_data(ttf_data), 0, ph,
			raw_data(alpha_bmp), aw, ah,
			FONT_FIRST_CHAR, FONT_NUM_CHARS,
			&bf.chars[0],
		)
		if res == 0 {
			continue
		}

		asc, desc, lg: f32
		stbtt.GetScaledFontVMetrics(raw_data(ttf_data), 0, ph, &asc, &desc, &lg)
		bf.ascent = asc

		// Convert single-channel alpha bitmap -> white RGBA32 texture (so SetTextureColorMod tints cleanly!)
		rgba := make([]u32, int(aw) * int(ah))
		defer delete(rgba)
		for i in 0 ..< int(aw) * int(ah) {
			a := u32(alpha_bmp[i])
			rgba[i] = (a << 24) | 0x00FFFFFF
		}

		tex := sdl3.CreateTexture(g.renderer, .RGBA32, .STATIC, aw, ah)
		if tex == nil {
			continue
		}
		sdl3.UpdateTexture(tex, nil, raw_data(rgba), aw * 4)
		sdl3.SetTextureBlendMode(tex, sdl3.BLENDMODE_BLEND)
		sdl3.SetTextureScaleMode(tex, .LINEAR)
		bf.tex = tex
		bf.loaded = true
	}
	g.fonts_ready = true
}

gfx_init :: proc(fullscreen: bool) -> (g: Gfx_Ctx, ok: bool) {
	if !sdl3.Init(sdl3.INIT_VIDEO | sdl3.INIT_EVENTS) {
		fmt.eprintfln("[GUI] SDL3 Init failed: %s", sdl3.GetError())
		return g, false
	}

	flags := sdl3.WINDOW_HIGH_PIXEL_DENSITY | sdl3.WINDOW_RESIZABLE
	if fullscreen {
		flags |= sdl3.WINDOW_FULLSCREEN
	}

	init_w: c.int = LOGICAL_W if fullscreen else 1920
	init_h: c.int = LOGICAL_H if fullscreen else 1080

	if !sdl3.CreateWindowAndRenderer(
		"SIGNAL CORPS CW-285K — WWII MORSE CODE RECEIVER [14-BIT 6 MSPS | F64/C128]",
		init_w, init_h,
		flags,
		&g.window, &g.renderer,
	) {
		fmt.eprintfln("[GUI] CreateWindowAndRenderer failed: %s", sdl3.GetError())
		sdl3.Quit()
		return g, false
	}

	// Present at exact 4K (3840x2160) logical coordinates; native 1:1 on 4K displays, crisp scaling on others!
	sdl3.SetRenderLogicalPresentation(g.renderer, LOGICAL_W, LOGICAL_H, .LETTERBOX)
	sdl3.SetRenderVSync(g.renderer, 1)
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)

	gfx_load_fonts(&g)

	// Streaming GPU texture for the aligned high-resolution Waterfall plot
	g.wf_pixels = make([]u32, WATERFALL_WIDTH * WATERFALL_HEIGHT)
	for i in 0 ..< len(g.wf_pixels) {
		g.wf_pixels[i] = 0xFF050B03 // Deep CRT dark green-black (ABGR/RGBA32 little-endian: A=FF, B=05, G=0B, R=03)
	}
	g.wf_tex = sdl3.CreateTexture(g.renderer, .RGBA32, .STREAMING, WATERFALL_WIDTH, WATERFALL_HEIGHT)
	if g.wf_tex != nil {
		sdl3.SetTextureScaleMode(g.wf_tex, .LINEAR)
		sdl3.UpdateTexture(g.wf_tex, nil, raw_data(g.wf_pixels), WATERFALL_WIDTH * 4)
	}

	return g, true
}

gfx_destroy :: proc(g: ^Gfx_Ctx) {
	for fid in Font_Size_Id {
		if g.fonts[fid].tex != nil {
			sdl3.DestroyTexture(g.fonts[fid].tex)
			g.fonts[fid].tex = nil
		}
	}
	if g.wf_tex != nil {
		sdl3.DestroyTexture(g.wf_tex)
		g.wf_tex = nil
	}
	delete(g.wf_pixels)
	if g.renderer != nil {
		sdl3.DestroyRenderer(g.renderer)
		g.renderer = nil
	}
	if g.window != nil {
		sdl3.DestroyWindow(g.window)
		g.window = nil
	}
	sdl3.Quit()
}

// ---------------------------------------------------------------------------
// Text Measurement & Drawing (with optional CRT Phosphor Additive Glow!)
// ---------------------------------------------------------------------------

measure_text :: proc(g: ^Gfx_Ctx, fid: Font_Size_Id, text: string) -> f32 {
	bf := &g.fonts[fid]
	if !bf.loaded {
		return f32(len(text)) * (FONT_PIXEL_SIZES[fid] * 0.6)
	}
	w: f32 = 0.0
	for ch in text {
		ic := int(ch)
		if ic >= FONT_FIRST_CHAR && ic < FONT_FIRST_CHAR + FONT_NUM_CHARS {
			w += bf.chars[ic - FONT_FIRST_CHAR].xadvance
		} else {
			w += bf.pixel_h * 0.5
		}
	}
	return w
}

draw_text :: proc(g: ^Gfx_Ctx, fid: Font_Size_Id, x, y: f32, text: string, col: RGBA, glow: bool = false) {
	if len(text) == 0 {
		return
	}
	bf := &g.fonts[fid]
	if !bf.loaded {
		// Graceful fallback if TTF missing
		sdl3.SetRenderDrawColor(g.renderer, col.r, col.g, col.b, col.a)
		cstr := fmt.ctprint(text)
		sdl3.RenderDebugText(g.renderer, x, y, cstr)
		return
	}

	draw_pass :: proc(g: ^Gfx_Ctx, bf: ^Baked_Font, x, y: f32, text: string, col: RGBA, additive: bool) {
		if additive {
			sdl3.SetTextureBlendMode(bf.tex, sdl3.BLENDMODE_ADD)
		} else {
			sdl3.SetTextureBlendMode(bf.tex, sdl3.BLENDMODE_BLEND)
		}
		sdl3.SetTextureColorMod(bf.tex, col.r, col.g, col.b)
		sdl3.SetTextureAlphaMod(bf.tex, col.a)

		cur_x := x
		cur_y := y + bf.ascent

		for i in 0 ..< len(text) {
			ch := int(text[i])
			if ch < FONT_FIRST_CHAR || ch >= FONT_FIRST_CHAR + FONT_NUM_CHARS {
				cur_x += bf.pixel_h * 0.5
				continue
			}
			q: stbtt.aligned_quad
			stbtt.GetBakedQuad(&bf.chars[0], bf.atlas_w, bf.atlas_h, c.int(ch - FONT_FIRST_CHAR), &cur_x, &cur_y, &q, true)
			src := sdl3.FRect{
				x = q.s0 * f32(bf.atlas_w),
				y = q.t0 * f32(bf.atlas_h),
				w = (q.s1 - q.s0) * f32(bf.atlas_w),
				h = (q.t1 - q.t0) * f32(bf.atlas_h),
			}
			dst := sdl3.FRect{
				x = q.x0,
				y = q.y0,
				w = q.x1 - q.x0,
				h = q.y1 - q.y0,
			}
			sdl3.RenderTexture(g.renderer, bf.tex, &src, &dst)
		}
	}

	if glow {
		halo := RGBA{col.r, col.g, col.b, u8(min(int(col.a) / 4, 72))}
		draw_pass(g, bf, x - 2, y, text, halo, true)
		draw_pass(g, bf, x + 2, y, text, halo, true)
		draw_pass(g, bf, x, y - 2, text, halo, true)
		draw_pass(g, bf, x, y + 2, text, halo, true)
	}
	draw_pass(g, bf, x, y, text, col, false)
}

draw_text_centered :: proc(g: ^Gfx_Ctx, fid: Font_Size_Id, cx, y: f32, text: string, col: RGBA, glow: bool = false) {
	w := measure_text(g, fid, text)
	draw_text(g, fid, cx - w * 0.5, y, text, col, glow)
}

draw_text_right :: proc(g: ^Gfx_Ctx, fid: Font_Size_Id, rx, y: f32, text: string, col: RGBA, glow: bool = false) {
	w := measure_text(g, fid, text)
	draw_text(g, fid, rx - w, y, text, col, glow)
}

// ---------------------------------------------------------------------------
// Core GPU Geometry Drawing Primitives (SDL3 RenderGeometry + Additive Glow)
// ---------------------------------------------------------------------------

draw_fill_rect :: proc(g: ^Gfx_Ctx, x, y, w, h: f32, col: RGBA) {
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
	sdl3.SetRenderDrawColor(g.renderer, col.r, col.g, col.b, col.a)
	r := sdl3.FRect{x, y, w, h}
	sdl3.RenderFillRect(g.renderer, &r)
}

draw_rect :: proc(g: ^Gfx_Ctx, x, y, w, h: f32, col: RGBA, thickness: f32 = 1.0) {
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
	sdl3.SetRenderDrawColor(g.renderer, col.r, col.g, col.b, col.a)
	if thickness <= 1.2 {
		r := sdl3.FRect{x, y, w, h}
		sdl3.RenderRect(g.renderer, &r)
		return
	}
	t := thickness
	r1 := sdl3.FRect{x, y, w, t}
	r2 := sdl3.FRect{x, y + h - t, w, t}
	r3 := sdl3.FRect{x, y, t, h}
	r4 := sdl3.FRect{x + w - t, y, t, h}
	sdl3.RenderFillRect(g.renderer, &r1)
	sdl3.RenderFillRect(g.renderer, &r2)
	sdl3.RenderFillRect(g.renderer, &r3)
	sdl3.RenderFillRect(g.renderer, &r4)
}

draw_gradient_rect_v :: proc(g: ^Gfx_Ctx, x, y, w, h: f32, top_col, bot_col: RGBA) {
	ct := rgba_to_fcolor(top_col)
	cb := rgba_to_fcolor(bot_col)
	verts := [4]sdl3.Vertex {
		{position = {x, y},         color = ct},
		{position = {x + w, y},     color = ct},
		{position = {x + w, y + h}, color = cb},
		{position = {x, y + h},     color = cb},
	}
	idx := [6]c.int{0, 1, 2, 0, 2, 3}
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
	sdl3.RenderGeometry(g.renderer, nil, &verts[0], 4, &idx[0], 6)
}

draw_thick_line :: proc(g: ^Gfx_Ctx, x1, y1, x2, y2, thickness: f32, col: RGBA, additive: bool = false) {
	dx := x2 - x1
	dy := y2 - y1
	dist := math.sqrt(dx * dx + dy * dy)
	if dist < 0.001 {
		return
	}
	hw := thickness * 0.5
	nx := -dy / dist * hw
	ny :=  dx / dist * hw

	fc := rgba_to_fcolor(col)
	verts := [4]sdl3.Vertex {
		{position = {x1 + nx, y1 + ny}, color = fc},
		{position = {x2 + nx, y2 + ny}, color = fc},
		{position = {x2 - nx, y2 - ny}, color = fc},
		{position = {x1 - nx, y1 - ny}, color = fc},
	}
	idx := [6]c.int{0, 1, 2, 0, 2, 3}
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_ADD if additive else sdl3.BLENDMODE_BLEND)
	sdl3.RenderGeometry(g.renderer, nil, &verts[0], 4, &idx[0], 6)
	if additive {
		sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
	}
}

draw_glow_line :: proc(g: ^Gfx_Ctx, x1, y1, x2, y2, thickness: f32, col: RGBA) {
	outer := RGBA{col.r, col.g, col.b, u8(min(int(col.a) / 4, 65))}
	mid   := RGBA{col.r, col.g, col.b, u8(min(int(col.a) / 2, 130))}
	draw_thick_line(g, x1, y1, x2, y2, thickness * 3.4, outer, true)
	draw_thick_line(g, x1, y1, x2, y2, thickness * 1.8, mid, true)
	draw_thick_line(g, x1, y1, x2, y2, thickness, col, false)
}

// Batched GPU triangle-quad polyline via SDL3 RenderGeometry:
// Renders crisp thick lines across the full 3840x2160 4K logical canvas on all backends!
draw_polyline :: proc(g: ^Gfx_Ctx, pts: []sdl3.FPoint, thickness: f32, col: RGBA, additive: bool = false) {
	n := len(pts)
	if n < 2 {
		return
	}
	CHUNK :: 128
	verts:   [CHUNK * 4]sdl3.Vertex
	indices: [CHUNK * 6]c.int
	fc := rgba_to_fcolor(col)
	hw := thickness * 0.5

	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_ADD if additive else sdl3.BLENDMODE_BLEND)

	seg := 0
	for seg < n - 1 {
		cnt := min(CHUNK, (n - 1) - seg)
		v_n := 0
		i_n := 0
		for k in 0 ..< cnt {
			p0 := pts[seg + k]
			p1 := pts[seg + k + 1]
			dx := p1.x - p0.x
			dy := p1.y - p0.y
			d  := math.sqrt(dx * dx + dy * dy)
			if d < 0.0001 {
				continue
			}
			nx := -dy / d * hw
			ny :=  dx / d * hw
			base := c.int(v_n)
			verts[v_n + 0] = sdl3.Vertex{position = {p0.x + nx, p0.y + ny}, color = fc}
			verts[v_n + 1] = sdl3.Vertex{position = {p1.x + nx, p1.y + ny}, color = fc}
			verts[v_n + 2] = sdl3.Vertex{position = {p1.x - nx, p1.y - ny}, color = fc}
			verts[v_n + 3] = sdl3.Vertex{position = {p0.x - nx, p0.y - ny}, color = fc}
			indices[i_n + 0] = base + 0
			indices[i_n + 1] = base + 1
			indices[i_n + 2] = base + 2
			indices[i_n + 3] = base + 0
			indices[i_n + 4] = base + 2
			indices[i_n + 5] = base + 3
			v_n += 4
			i_n += 6
		}
		if i_n > 0 {
			sdl3.RenderGeometry(g.renderer, nil, &verts[0], c.int(v_n), &indices[0], c.int(i_n))
		}
		seg += cnt
	}

	if additive {
		sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
	}
}

draw_filled_circle :: proc(g: ^Gfx_Ctx, cx, cy, radius: f32, col: RGBA, segs: int = 32, additive: bool = false) {
	n := clamp(segs, 8, 64)
	verts: [66]sdl3.Vertex
	indices: [192]c.int
	fc := rgba_to_fcolor(col)
	verts[0] = sdl3.Vertex{position = {cx, cy}, color = fc}
	for i in 0 ..= n {
		ang := 2.0 * math.PI * f32(i) / f32(n)
		verts[i + 1] = sdl3.Vertex{
			position = {cx + radius * math.cos(ang), cy + radius * math.sin(ang)},
			color    = fc,
		}
	}
	for i in 0 ..< n {
		indices[i * 3 + 0] = 0
		indices[i * 3 + 1] = c.int(i + 1)
		indices[i * 3 + 2] = c.int(i + 2)
	}
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_ADD if additive else sdl3.BLENDMODE_BLEND)
	sdl3.RenderGeometry(g.renderer, nil, &verts[0], c.int(n + 2), &indices[0], c.int(n * 3))
	if additive {
		sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
	}
}

draw_radial_glow :: proc(g: ^Gfx_Ctx, cx, cy, radius: f32, col: RGBA) {
	n :: 28
	verts: [n + 2]sdl3.Vertex
	indices: [n * 3]c.int
	c_in  := rgba_to_fcolor(col)
	c_out := sdl3.FColor{c_in[0], c_in[1], c_in[2], 0.0}
	verts[0] = sdl3.Vertex{position = {cx, cy}, color = c_in}
	for i in 0 ..= n {
		ang := 2.0 * math.PI * f32(i) / f32(n)
		verts[i + 1] = sdl3.Vertex{
			position = {cx + radius * math.cos(ang), cy + radius * math.sin(ang)},
			color    = c_out,
		}
	}
	for i in 0 ..< n {
		indices[i * 3 + 0] = 0
		indices[i * 3 + 1] = c.int(i + 1)
		indices[i * 3 + 2] = c.int(i + 2)
	}
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_ADD)
	sdl3.RenderGeometry(g.renderer, nil, &verts[0], c.int(n + 2), &indices[0], c.int(n * 3))
	sdl3.SetRenderDrawBlendMode(g.renderer, sdl3.BLENDMODE_BLEND)
}

draw_circle_outline :: proc(g: ^Gfx_Ctx, cx, cy, radius, thickness: f32, col: RGBA, segs: int = 40) {
	prev_x := cx + radius
	prev_y := cy
	for i in 1 ..= segs {
		ang := 2.0 * math.PI * f32(i) / f32(segs)
		nx := cx + radius * math.cos(ang)
		ny := cy + radius * math.sin(ang)
		draw_thick_line(g, prev_x, prev_y, nx, ny, thickness, col)
		prev_x = nx
		prev_y = ny
	}
}

draw_arc_thick :: proc(g: ^Gfx_Ctx, cx, cy, radius, a0_rad, a1_rad, thickness: f32, col: RGBA, segs: int = 36) {
	prev_x := cx + radius * math.cos(a0_rad)
	prev_y := cy + radius * math.sin(a0_rad)
	for i in 1 ..= segs {
		t := f32(i) / f32(segs)
		ang := a0_rad + (a1_rad - a0_rad) * t
		nx := cx + radius * math.cos(ang)
		ny := cy + radius * math.sin(ang)
		draw_thick_line(g, prev_x, prev_y, nx, ny, thickness, col)
		prev_x = nx
		prev_y = ny
	}
}

// ---------------------------------------------------------------------------
// Authentic WWII Signal Corps Hardware Aesthetic Helpers
// ---------------------------------------------------------------------------

// Machined slotted military screw head
draw_wwii_screw :: proc(g: ^Gfx_Ctx, cx, cy, r: f32) {
	draw_filled_circle(g, cx + 1.5, cy + 1.5, r + 1.5, RGBA{4, 7, 5, 210}, 16)
	draw_filled_circle(g, cx, cy, r, COL_BRASS_DARK, 16)
	draw_circle_outline(g, cx, cy, r, 1.5, COL_BRASS_OLIVE, 16)
	// Angled screw slot
	d := r * 0.72
	draw_thick_line(g, cx - d, cy - d * 0.5, cx + d, cy + d * 0.5, 2.2, RGBA{8, 12, 8, 255})
}

// WWII Olive-Drab Riveted Chassis Subpanel with engraved brass-olive header bar
draw_wwii_panel :: proc(g: ^Gfx_Ctx, x, y, w, h: f32, title: string = "") {
	// Drop shadow
	draw_fill_rect(g, x + 4, y + 4, w, h, RGBA{3, 6, 4, 210})
	// Subtle vertical olive-steel gradient
	draw_gradient_rect_v(g, x, y, w, h, RGBA{24, 38, 26, 255}, RGBA{15, 24, 17, 255})

	// Beveled top-left highlight & bottom-right shadow
	draw_thick_line(g, x, y + 1, x + w, y + 1, 2.5, COL_PANEL_HI)
	draw_thick_line(g, x + 1, y, x + 1, y + h, 2.5, COL_PANEL_HI)
	draw_thick_line(g, x, y + h - 1, x + w, y + h - 1, 2.5, COL_PANEL_LO)
	draw_thick_line(g, x + w - 1, y, x + w - 1, y + h, 2.5, COL_PANEL_LO)

	// Inner engraved trim frame
	draw_rect(g, x + 5, y + 5, w - 10, h - 10, RGBA{42, 64, 44, 160}, 1.5)

	// 4 Corner WWII slotted screws
	sr :: f32(7.0)
	off :: f32(16.0)
	draw_wwii_screw(g, x + off, y + off, sr)
	draw_wwii_screw(g, x + w - off, y + off, sr)
	draw_wwii_screw(g, x + off, y + h - off, sr)
	draw_wwii_screw(g, x + w - off, y + h - off, sr)

	// Optional stenciled top header bar
	if len(title) > 0 {
		draw_fill_rect(g, x + 32, y + 6, w - 64, 30, RGBA{13, 22, 15, 225})
		draw_rect(g, x + 32, y + 6, w - 64, 30, RGBA{66, 94, 62, 180}, 1.2)
		draw_text(g, .SM, x + 44, y + 9, title, COL_TEXT_STENCIL)
	}
}

// Deep recessed P1-Phosphor CRT Glass Screen with beveled bezel & subtle scanline tint
draw_crt_screen :: proc(g: ^Gfx_Ctx, x, y, w, h: f32) {
	// Outer recessed metal bezel
	draw_fill_rect(g, x - 4, y - 4, w + 8, h + 8, RGBA{8, 13, 9, 255})
	draw_rect(g, x - 4, y - 4, w + 8, h + 8, COL_BRASS_DARK, 2.0)
	// Deep phosphor glass interior
	draw_gradient_rect_v(g, x, y, w, h, RGBA{3, 12, 6, 255}, RGBA{2, 8, 4, 255})
	// Inner glass highlight rim
	draw_rect(g, x, y, w, h, RGBA{32, 92, 46, 175}, 1.8)
}

// Glowing WWII Jeweled Pilot Lamp
draw_pilot_lamp :: proc(g: ^Gfx_Ctx, cx, cy, r: f32, lit: bool, col: RGBA) {
	// Brass bezel collar
	draw_filled_circle(g, cx, cy, r + 3.5, COL_BRASS_DARK, 20)
	draw_circle_outline(g, cx, cy, r + 3.5, 1.5, COL_BRASS_OLIVE, 20)
	if lit {
		draw_radial_glow(g, cx, cy, r * 3.0, RGBA{col.r, col.g, col.b, 120})
		draw_filled_circle(g, cx, cy, r, col, 20)
		// Specular glass highlight dot
		draw_filled_circle(g, cx - r * 0.28, cy - r * 0.28, r * 0.34, RGBA{240, 255, 240, 210}, 12)
	} else {
		dim := RGBA{col.r / 6, col.g / 6, col.b / 6, 255}
		draw_filled_circle(g, cx, cy, r, dim, 20)
	}
}

// Tactile WWII Military Push-Button (returns true if clicked!)
draw_wwii_button :: proc(
	g: ^Gfx_Ctx,
	x, y, w, h: f32,
	label: string,
	active: bool,
	hovered: bool,
	fid: Font_Size_Id = .SM,
	accent: RGBA = COL_PHOSPHOR,
) {
	bg := COL_BTN_ACTIVE if active else (COL_BTN_HOVER if hovered else COL_BTN_IDLE)
	draw_fill_rect(g, x + 2, y + 2, w, h, RGBA{4, 7, 5, 200})
	draw_gradient_rect_v(g, x, y, w, h, bg, RGBA{bg.r / 2 + 4, bg.g / 2 + 6, bg.b / 2 + 4, 255})

	border := accent if active else (COL_BRASS_OLIVE if hovered else RGBA{58, 82, 58, 220})
	draw_rect(g, x, y, w, h, border, 2.0 if active else 1.5)

	if active {
		// Glowing phosphor top bar inside active button
		draw_fill_rect(g, x + 4, y + 3, w - 8, 4, accent)
		draw_radial_glow(g, x + w * 0.5, y + h * 0.5, min(w, h) * 0.7, RGBA{accent.r, accent.g, accent.b, 35})
	}

	txt_col := COL_PHOSPHOR_HI if active else (COL_TEXT_STENCIL if hovered else RGBA{178, 206, 174, 255})
	fh := FONT_PIXEL_SIZES[fid]
	draw_text_centered(g, fid, x + w * 0.5, y + (h - fh) * 0.5 - 1.0, label, txt_col, active)
}

// WWII Fluted Bakelite & Olive Rotary Knob (value_norm in [0..1])
draw_wwii_knob :: proc(
	g: ^Gfx_Ctx,
	cx, cy, r: f32,
	value_norm: f64,
	title: string,
	val_str: string,
	hovered: bool,
) {
	// Outer calibrated tick scale from -135 deg to +135 deg (top = -90 deg)
	a_start :: f32(-225.0 * math.PI / 180.0)
	a_end   :: f32(  45.0 * math.PI / 180.0)
	for i in 0 ..= 10 {
		t := f32(i) / 10.0
		ang := a_start + (a_end - a_start) * t
		r0 := r + 5.0
		r1 := r + (13.0 if (i % 5 == 0) else 9.0)
		tc := COL_PHOSPHOR if f64(t) <= value_norm + 0.02 else COL_BRASS_OLIVE
		draw_thick_line(g, cx + r0 * math.cos(ang), cy + r0 * math.sin(ang),
			cx + r1 * math.cos(ang), cy + r1 * math.sin(ang), 2.0, tc)
	}

	// Metallic skirt shadow & fluted bakelite cap
	draw_filled_circle(g, cx + 3, cy + 4, r + 2, RGBA{4, 7, 5, 220}, 28)
	draw_filled_circle(g, cx, cy, r, RGBA{26, 38, 28, 255}, 28)
	draw_circle_outline(g, cx, cy, r, 2.5, COL_BRASS_BRIGHT if hovered else COL_BRASS_OLIVE, 28)
	draw_filled_circle(g, cx, cy, r * 0.76, RGBA{16, 24, 18, 255}, 24)
	draw_circle_outline(g, cx, cy, r * 0.76, 1.5, RGBA{58, 84, 58, 200}, 24)

	// Pointer indicator line
	ang := a_start + (a_end - a_start) * f32(clamp(value_norm, 0.0, 1.0))
	px0 := cx + r * 0.25 * math.cos(ang)
	py0 := cy + r * 0.25 * math.sin(ang)
	px1 := cx + r * 0.88 * math.cos(ang)
	py1 := cy + r * 0.88 * math.sin(ang)
	draw_glow_line(g, px0, py0, px1, py1, 3.2, COL_PHOSPHOR_HI)

	// Center brass cap
	draw_filled_circle(g, cx, cy, r * 0.20, COL_BRASS_OLIVE, 14)

	// Stencil labels
	draw_text_centered(g, .XS, cx, cy - r - 30, title, COL_TEXT_STENCIL)
	draw_text_centered(g, .XS, cx, cy + r + 10, val_str, COL_PHOSPHOR)
}

// High-contrast perceptual power-to-color mapping across 36 dB dynamic range above clean noise gate!
// Clearly distinguishes quiet background, sub-noise integrated DX, weak CW, medium CW, strong CW,
// and S9+ booming CW so transmit power changes, QSB fading, and Morse dots/dashes pop along the timeline!
waterfall_color :: proc(norm_val: f64, z_score: f64, palette: Waterfall_Palette) -> u32 {
	t := clamp(norm_val, 0.0, 1.0)
	// Perceptual power curve: holds background noise velvet-dark while expanding weak->strong CW color & luminance!
	p := math.pow(t, 0.90)
	r, g, b: f64

	switch palette {
	case .P1_Green:
		// WWII Signal Corps High-Contrast Phosphor-Power Scale (+0..+36 dB above noise gate):
		//   +0..+3 dB   (noise):     velvet CRT black-green (clean dark gaps between Morse dits/dahs!)
		//   +3..+11 dB  (weak CW):   deep emerald-teal -> vivid P1 emerald green
		//   +11..+20 dB (medium CW): electric lime-green -> bright chartreuse
		//   +20..+29 dB (strong CW): radiant radar gold -> hot amber-orange
		//   +29..+36 dB (S9+ peak):  blazing incandescent white-gold core!
		if p < 0.06 {
			u := p / 0.06
			r = 1.0 + 2.0 * u
			g = 4.0 + 10.0 * u
			b = 2.0 + 5.0 * u
		} else if p < 0.28 {
			u := (p - 0.06) / 0.22
			r = 3.0 + 16.0 * u
			g = 14.0 + 148.0 * u
			b = 7.0 + 56.0 * u
		} else if p < 0.54 {
			u := (p - 0.28) / 0.26
			r = 19.0 + 176.0 * u
			g = 162.0 + 88.0 * u
			b = 63.0 - 38.0 * u
		} else if p < 0.80 {
			u := (p - 0.54) / 0.26
			r = 195.0 + 60.0 * u
			g = 250.0 - 78.0 * u
			b = 25.0 - 15.0 * u
		} else {
			u := (p - 0.80) / 0.20
			r = 255.0
			g = 172.0 + 83.0 * u
			b = 10.0 + 235.0 * u
		}

	case .P7_AmberGreen:
		// WWII Radar P7 Long-Persistence High-Contrast Power Scale:
		//   velvet black -> deep cyan-teal -> vivid P7 green -> bright amber-orange -> pure white
		if p < 0.06 {
			u := p / 0.06
			r = 1.0 + 2.0 * u
			g = 4.0 + 10.0 * u
			b = 4.0 + 14.0 * u
		} else if p < 0.34 {
			u := (p - 0.06) / 0.28
			r = 3.0 + 38.0 * u
			g = 14.0 + 166.0 * u
			b = 18.0 + 66.0 * u
		} else if p < 0.72 {
			u := (p - 0.34) / 0.38
			r = 41.0 + 214.0 * u
			g = 180.0 + 42.0 * u
			b = 84.0 - 66.0 * u
		} else {
			u := (p - 0.72) / 0.28
			r = 255.0
			g = 222.0 + 33.0 * u
			b = 18.0 + 232.0 * u
		}

	case .Tactical_Gold:
		// High-Contrast Thermal-Gold Radar Scale: black -> olive-green -> gold -> fiery orange -> white
		if p < 0.07 {
			u := p / 0.07
			r = 2.0 + 6.0 * u
			g = 5.0 + 12.0 * u
			b = 2.0 + 3.0 * u
		} else if p < 0.40 {
			u := (p - 0.07) / 0.33
			r = 8.0 + 168.0 * u
			g = 17.0 + 188.0 * u
			b = 5.0 + 16.0 * u
		} else if p < 0.74 {
			u := (p - 0.40) / 0.34
			r = 176.0 + 79.0 * u
			g = 205.0 - 75.0 * u
			b = 21.0 - 11.0 * u
		} else {
			u := (p - 0.74) / 0.26
			r = 255.0
			g = 130.0 + 125.0 * u
			b = 10.0 + 238.0 * u
		}

	case .SNR_HeatGreen:
		// Highlights radiometer Z-score sub-noise integrated carriers directly in the waterfall!
		z_boost := clamp((z_score - 3.8) / 10.0, 0.0, 1.0)
		u := max(p, z_boost * 0.90)
		if u < 0.32 {
			k := u / 0.32
			r = 2.0 + 18.0 * k
			g = 6.0 + 148.0 * k
			b = 4.0 + 62.0 * k
		} else if u < 0.68 {
			k := (u - 0.32) / 0.36
			r = 20.0 + 235.0 * k
			g = 154.0 + 88.0 * k
			b = 66.0 - 48.0 * k
		} else {
			k := (u - 0.68) / 0.32
			r = 255.0
			g = 242.0 - 115.0 * k + 128.0 * k * k
			b = 18.0 + 225.0 * k * k
		}
	}

	// Highlight statistically verified sub-noise Z-score carriers in distinct emerald-cyan glow
	// when they sit right below the instantaneous noise gate!
	if palette != .SNR_HeatGreen && z_score > 6.2 && t < 0.12 {
		zb := clamp((z_score - 6.2) / 10.0, 0.0, 1.0)
		r = max(r, 24.0 * zb)
		g = max(g, 175.0 * zb)
		b = max(b, 145.0 * zb)
	}

	ri := u32(clamp(r, 0.0, 255.0))
	gi := u32(clamp(g, 0.0, 255.0))
	bi := u32(clamp(b, 0.0, 255.0))
	// Little-endian RGBA32: byte0=R, byte1=G, byte2=B, byte3=A
	return (u32(255) << 24) | (bi << 16) | (gi << 8) | ri
}

WATERFALL_FLOOR_OFFSET_DB :: f64(4.5)
WATERFALL_POWER_SPAN_DB   :: f64(36.0)

// Scroll waterfall GPU texture downward by 1 row and insert newest FFT line at top
gfx_push_waterfall_row :: proc(g: ^Gfx_Ctx, snap: ^DSP_Snapshot, cfg: ^Receiver_Config) {
	if snap.waterfall_seq == g.wf_last_seq || g.wf_tex == nil {
		return
	}
	g.wf_last_seq = snap.waterfall_seq

	// Scroll rows downward cleanly
	row_len :: WATERFALL_WIDTH
	for row := WATERFALL_HEIGHT - 1; row >= 1; row -= 1 {
		dst_off := row * row_len
		src_off := (row - 1) * row_len
		copy(g.wf_pixels[dst_off : dst_off + row_len], g.wf_pixels[src_off : src_off + row_len])
	}

	// Clean noise-gate floor (+4.5 dB above median noise) keeps background velvet black-green so
	// Morse key-up gaps, QSB fades, and weak vs medium vs strong CW power differences jump out!
	floor_db := cfg.wf_min_db
	if snap.band_noise_dbfs > -175.0 && snap.band_noise_dbfs < -2.0 {
		floor_db = snap.band_noise_dbfs + WATERFALL_FLOOR_OFFSET_DB
	} else {
		sum_n := 0.0
		cnt_n := 0
		for x := 0; x < SPECTRUM_DISPLAY_BINS; x += 16 {
			if snap.spec_noise_db[x] > -175.0 && snap.spec_noise_db[x] < -2.0 {
				sum_n += snap.spec_noise_db[x]
				cnt_n += 1
			}
		}
		if cnt_n > 8 {
			floor_db = (sum_n / f64(cnt_n)) + WATERFALL_FLOOR_OFFSET_DB
		}
	}

	// Compute raw normalized power per bin, then add authentic subtle CRT phosphor beam bloom
	// on strong signals (norm > 0.35) so stronger transmissions visibly glow wider & hotter!
	raw_norm: [WATERFALL_WIDTH]f64
	for x in 0 ..< WATERFALL_WIDTH {
		raw_norm[x] = clamp((snap.waterfall_row_db[x] - floor_db) / WATERFALL_POWER_SPAN_DB, 0.0, 1.0)
	}
	for x in 0 ..< WATERFALL_WIDTH {
		v := raw_norm[x]
		if x > 0 && raw_norm[x - 1] > 0.38 {
			v = max(v, (raw_norm[x - 1] - 0.22) * 0.72)
		}
		if x < WATERFALL_WIDTH - 1 && raw_norm[x + 1] > 0.38 {
			v = max(v, (raw_norm[x + 1] - 0.22) * 0.72)
		}
		if x > 1 && raw_norm[x - 2] > 0.72 {
			v = max(v, (raw_norm[x - 2] - 0.55) * 0.55)
		}
		if x < WATERFALL_WIDTH - 2 && raw_norm[x + 2] > 0.72 {
			v = max(v, (raw_norm[x + 2] - 0.55) * 0.55)
		}
		g.wf_pixels[x] = waterfall_color(v, snap.waterfall_row_z[x], cfg.waterfall_palette)
	}

	sdl3.UpdateTexture(g.wf_tex, nil, raw_data(g.wf_pixels), WATERFALL_WIDTH * 4)
}
