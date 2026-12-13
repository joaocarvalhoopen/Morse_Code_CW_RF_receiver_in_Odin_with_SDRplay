package main

import "core:fmt"
import "core:math"
import "core:strings"
import "vendor:sdl3"

// The decoder emits ASCII, including its printable prosigns. Keep the last
// displayed bytes on the GUI thread so a new snapshot or rolling-buffer
// trim cannot change a selection between mouse-down and copy.
Decoder_Text_View :: struct {
	text: [MAX_DECODED_CHARS]u8,
	count: int,
	bounds: sdl3.FRect,
	advance: f32,
	starts: [MAX_DECODED_CHARS+1]int,
	rows, visible, scroll: int,
	anchor, caret: int,
	notice: string,
	notice_until: u64,
}

DECODE_ROW_HEIGHT :: f32(32)

decoder_view_held :: proc(v: ^Decoder_Text_View) -> bool {
	return v.anchor != v.caret || v.scroll > 0
}

decoder_view_resume :: proc(v: ^Decoder_Text_View) {
	v.anchor, v.caret, v.scroll = 0, 0, 0
}

decoder_view_layout :: proc(v: ^Decoder_Text_View, bounds: sdl3.FRect, advance: f32) {
	v.bounds, v.advance = bounds, advance
	v.visible = max(1, int(bounds.h/DECODE_ROW_HEIGHT))
	cols := max(1, int(bounds.w/advance))
	// Store byte ranges in the original message. Soft wraps never insert
	// newlines or remove the spaces between words on the clipboard.
	v.rows = 0
	for pos := 0; pos < v.count; {
		end := min(pos+cols, v.count)
		if end < v.count {
			for j := end-1; j >= pos+cols/2; j -= 1 {
				if v.text[j] == ' ' { end = j+1; break }
			}
		}
		v.rows += 1
		v.starts[v.rows] = end
		pos = end
	}
	v.scroll = min(v.scroll, max(0, v.rows-v.visible))
}

decoder_view_first :: proc(v: ^Decoder_Text_View) -> int {
	return max(0, v.rows-v.visible-v.scroll)
}

decoder_view_contains :: proc(v: ^Decoder_Text_View, x, y: f32) -> bool {
	return pt_in_rect(x, y, v.bounds) && y < v.bounds.y+v.bounds.h
}

decoder_view_hit :: proc(v: ^Decoder_Text_View, x, y: f32, word := false) -> int {
	first := decoder_view_first(v)
	if y < v.bounds.y { return v.count if word else v.starts[first] }
	row := first + int((y-v.bounds.y)/DECODE_ROW_HEIGHT)
	if row >= min(v.rows, first+v.visible) {
		return v.count if word else v.starts[min(v.rows,first+v.visible)]
	}
	col := (x-v.bounds.x)/v.advance
	// A drag ends at the nearest caret. A double click uses the glyph
	// under the pointer, even on the right half of the final letter.
	idx := int(math.floor(col)) if word else int(math.round(col))
	if word && (idx < 0 || idx >= v.starts[row+1]-v.starts[row]) { return v.count }
	return clamp(v.starts[row]+idx, v.starts[row], v.starts[row+1])
}

decoder_select_word :: proc(v: ^Decoder_Text_View, pos: int) {
	v.anchor, v.caret = pos, pos
	if pos >= v.count || v.text[pos] == ' ' { return }
	for v.anchor > 0 && v.text[v.anchor-1] != ' ' { v.anchor -= 1 }
	for v.caret < v.count && v.text[v.caret] != ' ' { v.caret += 1 }
}

decoder_copy :: proc(v: ^Decoder_Text_View, all := false) {
	lo, hi := min(v.anchor,v.caret), max(v.anchor,v.caret)
	if all { lo, hi = 0, v.count }
	if hi <= lo { return }

	buf := strings.clone_to_cstring(string(v.text[lo:hi]))
	defer delete(buf)
	if sdl3.SetClipboardText(buf) {
		v.notice = "COPIED"
		decoder_view_resume(v)
	} else {
		fmt.eprintfln("[Clipboard] %s", sdl3.GetError())
		v.notice = "COPY FAILED"
	}
	v.notice_until = sdl3.GetTicks()+1800
}

// Shared by the receiver and expanded map. Only the text view pauses.
// RF processing, live Morse symbols and the decoder continue as usual.
render_decoder_text :: proc(g: ^Gfx_Ctx, ui: ^UI_State, snap: ^DSP_Snapshot, bounds: sdl3.FRect, bar_y: f32) {
	v := &ui.decoder_view
	dragging := ui.drag_target == .Decoder_Text
	if !dragging && !decoder_view_held(v) {
		v.count = copy(v.text[:], snap.decoded_text[:snap.decoded_len])
	}
	advance := measure_text(g, .MD, "M") if g.fonts[.MD].loaded else f32(sdl3.DEBUG_TEXT_FONT_CHARACTER_SIZE)
	decoder_view_layout(v, bounds, advance)
	first := decoder_view_first(v)
	lo, hi := min(v.anchor,v.caret), max(v.anchor,v.caret)
	for row in first ..< min(first+v.visible, v.rows) {
		start, end := v.starts[row], v.starts[row+1]
		y := bounds.y + f32(row-first)*DECODE_ROW_HEIGHT
		left, right := max(start, lo), min(end, hi)
		if left < right {
			draw_fill_rect(g, bounds.x+f32(left-start)*advance, y, f32(right-left)*advance,
				DECODE_ROW_HEIGHT, RGBA{34, 88, 123, 255})
		}
		// Keep the receiver's gold Maidenhead highlighting.
		for pos := start; pos < end; {
			next := pos
			for next < end && v.text[next] != ' ' { next += 1 }
			if next > pos {
				word := string(v.text[pos:next])
				grid := is_valid_maidenhead(word)
				draw_text(g, .MD, bounds.x+f32(pos-start)*advance, y+2, word,
					COL_GOLD_SIGNAL if grid else COL_PHOSPHOR_HI, grid)
			}
			pos = next+1
		}
	}

	right := bounds.x+bounds.w
	if v.count == 0 {
		draw_text(g, .SM, bounds.x, bounds.y+2, "Waiting for decoded CW...", COL_TEXT_MUTED)
		return
	}
	held := decoder_view_held(v) || dragging
	if held && ui_button(g, ui, right-250, bar_y, 112, 31, "GO LIVE", false, .XS) {
		decoder_view_resume(v)
	}
	hint := "DRAG TO SELECT"
	if hi > lo {
		hint = "CTRL+C"
	} else if v.scroll > 0 {
		hint = fmt.tprintf("%d LINES BACK", v.scroll)
	}
	if sdl3.GetTicks() < v.notice_until { hint = v.notice }
	draw_text_right(g, .XS, right-(268 if held else 144), bar_y+7, hint, COL_AMBER_GREEN)
	if ui_button(g, ui, right-128, bar_y, 128, 31, "COPY" if hi > lo else "COPY ALL", hi > lo, .XS) {
		decoder_copy(v, hi == lo)
	}
}
