# SPDX-License-Identifier: GPL-3.0-or-later
extends Control
class_name Hud
## Einfaches HUD (Prototyp): Abschnitt, Upload-Stufe, GB/s (Balken + Live-Kurve),
## FPS, Frametime, Link-Status. Tacho/Ergebnisseite folgen in spaeteren Schritten.

var runner
var link
var grass

var _font: Font
var _curve: PackedFloat32Array = PackedFloat32Array()
var _peak := 1.0

func _ready() -> void:
	_font = ThemeDB.fallback_font
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE

func _process(_delta: float) -> void:
	if runner != null and not runner.finished:
		var bw: float = runner.current.get("bandwidth_gbs", 0.0)
		_curve.append(bw)
		if _curve.size() > 260:
			_curve = _curve.slice(_curve.size() - 260)
		_peak = maxf(_peak, bw)
	queue_redraw()

func _draw() -> void:
	if runner == null:
		return
	var c: Dictionary = runner.current
	var white := Color(0.95, 0.96, 0.98)
	var dim := Color(0.70, 0.74, 0.80)

	# Panel
	draw_rect(Rect2(14, 14, 430, 214), Color(0, 0, 0, 0.45), true)

	var x := 26.0
	var y := 40.0
	var lh := 22.0
	draw_string(_font, Vector2(x, y), "pciebench-godot  ·  Prototyp Wiese", HORIZONTAL_ALIGNMENT_LEFT, -1, 18, white)
	y += lh + 4
	draw_string(_font, Vector2(x, y), "Abschnitt: %s" % str(c.get("section", "-")), HORIZONTAL_ALIGNMENT_LEFT, -1, 15, dim)
	y += lh
	var mib: int = c.get("stage_mib", 0)
	var inst := _fmt_int(int(float(c.get("bytes", 0)) / Config.BYTES_PER_INSTANCE))
	draw_string(_font, Vector2(x, y), "Stufe: %d MiB/Frame   Instanzen: %s" % [mib, inst], HORIZONTAL_ALIGNMENT_LEFT, -1, 15, dim)
	y += lh
	draw_string(_font, Vector2(x, y), "Phase: %s" % str(c.get("phase", "-")), HORIZONTAL_ALIGNMENT_LEFT, -1, 15, dim)
	y += lh

	var bw: float = c.get("bandwidth_gbs", 0.0)
	draw_string(_font, Vector2(x, y), "Bandbreite: %6.2f GB/s   (Satz %d)" % [bw, int(c.get("set_index", 0))], HORIZONTAL_ALIGNMENT_LEFT, -1, 16, Color(0.55, 0.9, 1.0))
	y += lh
	draw_string(_font, Vector2(x, y), "FPS: %6.1f   Frametime: %5.2f ms" % [float(c.get("fps", 0.0)), float(c.get("frametime_ms", 0.0))], HORIZONTAL_ALIGNMENT_LEFT, -1, 15, dim)
	y += lh
	draw_string(_font, Vector2(x, y), "set_buffer CPU: %5.2f ms   GPU: %5.2f ms" % [float(c.get("cpu_set_ms", 0.0)), float(c.get("gpu_ms", 0.0))], HORIZONTAL_ALIGNMENT_LEFT, -1, 15, dim)
	y += lh

	# Daten-Erzeugung
	var gp := 0.0
	if grass != null:
		gp = grass.gen_progress
	if gp < 1.0 and gp > 0.0:
		draw_string(_font, Vector2(x, y), "Daten werden erzeugt … %d%%" % int(gp * 100.0), HORIZONTAL_ALIGNMENT_LEFT, -1, 15, Color(1.0, 0.85, 0.4))

	# Bandbreiten-Balken
	var bar_x := 26.0
	var bar_y := 238.0
	var bar_w := 418.0
	draw_rect(Rect2(bar_x, bar_y, bar_w, 16), Color(1, 1, 1, 0.12), true)
	var frac := clampf(bw / maxf(_peak, 1.0), 0.0, 1.0)
	draw_rect(Rect2(bar_x, bar_y, bar_w * frac, 16), Color(0.4, 0.8, 1.0, 0.9), true)

	# Live-Kurve
	_draw_curve(Rect2(26, 266, 418, 90))

	# Prominentes Prompt-Banner (z.B. Link-Test: "… dann SPACE")
	var ph := String(c.get("phase", ""))
	if ph.find("SPACE") >= 0:
		var vps := get_viewport_rect().size
		var by := vps.y * 0.42
		draw_rect(Rect2(20, by, vps.x - 40, 46), Color(0.05, 0.05, 0.08, 0.85), true)
		draw_string(_font, Vector2(20, by + 29), ph, HORIZONTAL_ALIGNMENT_CENTER, vps.x - 40, 18, Color(1.0, 0.88, 0.45))

	# Link-Status (oben rechts)
	_draw_link()

func _draw_curve(r: Rect2) -> void:
	draw_rect(r, Color(0, 0, 0, 0.4), true)
	if _curve.size() < 2:
		return
	var mx := 1.0
	for v in _curve:
		mx = maxf(mx, v)
	var pts := PackedVector2Array()
	for i in _curve.size():
		var fx := r.position.x + r.size.x * float(i) / float(_curve.size() - 1)
		var fy := r.position.y + r.size.y * (1.0 - clampf(_curve[i] / mx, 0.0, 1.0))
		pts.append(Vector2(fx, fy))
	draw_polyline(pts, Color(0.5, 0.9, 1.0), 1.5, true)
	draw_string(_font, Vector2(r.position.x + 6, r.position.y + 16), "GB/s  (max %.1f)" % mx, HORIZONTAL_ALIGNMENT_LEFT, -1, 13, Color(0.7, 0.8, 0.9))

func _draw_link() -> void:
	if link == null:
		return
	var w := 300.0
	var vpw: float = get_viewport_rect().size.x
	var px := vpw - w - 14.0
	var py := 14.0
	draw_rect(Rect2(px, py, w, 150), Color(0, 0, 0, 0.45), true)
	var white := Color(0.95, 0.96, 0.98)
	var dim := Color(0.72, 0.76, 0.82)
	var amber := Color(1.0, 0.78, 0.35)
	var avail: bool = link.link_available()
	var is_disc: bool = Config.gpu_is_discrete()
	# Statusfarbe/-text: n/a (grau), wenn kein lesbarer PCIe-Link vorliegt.
	var col: Color = link.status_color()
	var lbl := "GRUEN: Link stabil auf Baseline"
	if not avail:
		col = Color(0.6, 0.62, 0.66)
		lbl = "PCIe-Link: n/a"
	else:
		match link.status_level():
			2: lbl = "ROT: Downgrade unter Baseline"
			1: lbl = "GELB: Baseline unter Maximum"
			_: lbl = "GRUEN: Link stabil auf Baseline"
	draw_rect(Rect2(px + 12, py + 14, 16, 16), col, true)
	var tx := px + 38.0
	var ty := py + 28.0
	draw_string(_font, Vector2(tx, ty), lbl, HORIZONTAL_ALIGNMENT_LEFT, -1, 15, white)
	ty += 22
	if not is_disc:
		draw_string(_font, Vector2(px + 12, ty), "%s: kein PCIe-Link" % Config.gpu_type_label(), HORIZONTAL_ALIGNMENT_LEFT, -1, 14, amber)
		ty += 20
		draw_string(_font, Vector2(px + 12, ty), "Messung = Speicherbandbreite (UMA)", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, amber)
	elif not avail:
		draw_string(_font, Vector2(px + 12, ty), "sysfs nicht lesbar — Verdikt via pciebench", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, dim)
	else:
		var cur: Dictionary = link.current
		var base: Dictionary = link.baseline
		var mc: Dictionary = link.max_caps
		var gpu_s := ("GPU %.1f" % float(cur.get("gpu_dpm_gts", 0.0))) if link.gpu_dpm_available() else "GPU n/a"
		draw_string(_font, Vector2(px + 12, ty), "jetzt:  %.1f GT/s  x%d  (%s)" % [cur.get("speed_gts", 0.0), int(cur.get("width", 0)), gpu_s], HORIZONTAL_ALIGNMENT_LEFT, -1, 14, dim)
		ty += 20
		draw_string(_font, Vector2(px + 12, ty), "Baseline: %.1f GT/s  x%d" % [base.get("speed_gts", 0.0), int(base.get("width", 0))], HORIZONTAL_ALIGNMENT_LEFT, -1, 14, dim)
		ty += 20
		var mc_s := ("%.1f GT/s  x%d" % [mc.get("speed_gts", 0.0), int(mc.get("width", 0))]) if mc.get("ok", false) else "n/a"
		draw_string(_font, Vector2(px + 12, ty), "Maximum:  %s" % mc_s, HORIZONTAL_ALIGNMENT_LEFT, -1, 14, dim)

func _fmt_int(n: int) -> String:
	var s := str(n)
	var out := ""
	var cnt := 0
	for i in range(s.length() - 1, -1, -1):
		out = s[i] + out
		cnt += 1
		if cnt % 3 == 0 and i > 0:
			out = "." + out
	return out
