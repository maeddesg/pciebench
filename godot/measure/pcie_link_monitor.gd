# SPDX-License-Identifier: GPL-3.0-or-later
extends Node
class_name PcieLinkMonitor
## Protokolliert den PCIe-Link waehrend des Laufs (Entscheidung 4):
##  - Baseline = Link-Status beim Start des Laufs (nicht fest 16 GT/s).
##  - Gelb (Dauerhinweis): Baseline liegt unter max_link_speed/max_link_width.
##  - Rot: Link faellt WAEHREND des Laufs unter die Baseline (mit Zeit + Abschnitt).
## Hinweis: Ursache fuer Gen4 statt Gen5 ist NICHT geklaert. Es wird nur der Zustand
## angezeigt, keine Ursache (kein "Riser") angenommen.

var baseline := {}
var current := {}
var max_caps := {}
var events: Array = []
var context := {"section": "", "stage_mib": 0, "phase": "init"}

var _accum := 0.0
var _interval := 0.25
var _started_usec := 0

func _ready() -> void:
	_started_usec = Time.get_ticks_usec()
	var msp := _read_raw(Config.root_port_path("max_link_speed"))
	var mw := _read_raw(Config.root_port_path("max_link_width"))
	max_caps = {
		"speed_gts": _parse_gts(msp["text"]),
		"width": (int(mw["text"].strip_edges()) if mw["ok"] else 0),
		"ok": msp["ok"] and mw["ok"],
	}
	current = _read()
	baseline = current.duplicate()

func _process(delta: float) -> void:
	_accum += delta
	if _accum < _interval:
		return
	_accum = 0.0
	var now := _read()
	if now["link_ok"] and baseline.get("link_ok", false):
		if now["speed_gts"] < baseline["speed_gts"] - 0.01 or now["width"] < baseline["width"]:
			_log_event(now)
	current = now

func _read() -> Dictionary:
	# Root-Port-Link: generische PCIe-sysfs (jeder Hersteller). pp_dpm_pcie: AMD-spezifisch.
	# Fehlt eine Datei -> Feld "nicht verfuegbar" (ok=false), KEIN Fehler. Verdikt stuetzt
	# sich weiterhin auf den Root-Port-Link bzw. (ohne sysfs) auf das pciebench-Verhaeltnis.
	var sp := _read_raw(Config.root_port_path("current_link_speed"))
	var w := _read_raw(Config.root_port_path("current_link_width"))
	var gpu := _read_raw(Config.gpu_path("pp_dpm_pcie"))  # AMD/amdgpu, optional
	return {
		"speed_gts": _parse_gts(sp["text"]),
		"width": (int(w["text"].strip_edges()) if w["ok"] else 0),
		"gpu_dpm_gts": (_parse_gpu_active(gpu["text"]) if gpu["ok"] else 0.0),
		"link_ok": sp["ok"] and w["ok"],
		"gpu_dpm_ok": gpu["ok"],
	}

## true, wenn der Root-Port-Link (generische PCIe-sysfs) gelesen werden konnte.
func link_available() -> bool:
	return bool(current.get("link_ok", false))

## true, wenn AMDs pp_dpm_pcie vorhanden ist (sonst "n/a", kein Fehler).
func gpu_dpm_available() -> bool:
	return bool(current.get("gpu_dpm_ok", false))

## Aktuellen Link-Zustand sofort lesen (z.B. fuer den Link-Test zur Bestaetigung).
func read_now() -> Dictionary:
	current = _read()
	return current

func _log_event(now: Dictionary) -> void:
	var ev := {
		"t_s": float(Time.get_ticks_usec() - _started_usec) / 1_000_000.0,
		"section": context["section"],
		"stage_mib": context["stage_mib"],
		"phase": context["phase"],
		"speed_gts": now["speed_gts"],
		"width": now["width"],
		"baseline_speed_gts": baseline["speed_gts"],
		"baseline_width": baseline["width"],
	}
	events.append(ev)
	push_warning("PCIe-Downgrade unter Baseline: %s" % str(ev))

func baseline_below_max() -> bool:
	if baseline.is_empty() or max_caps.is_empty():
		return false
	if not max_caps.get("ok", false) or not baseline.get("link_ok", false):
		return false
	return baseline["speed_gts"] < max_caps["speed_gts"] - 0.01 or baseline["width"] < max_caps["width"]

func is_below_baseline() -> bool:
	if current.is_empty() or baseline.is_empty():
		return false
	if not current.get("link_ok", false) or not baseline.get("link_ok", false):
		return false
	return current["speed_gts"] < baseline["speed_gts"] - 0.01 or current["width"] < baseline["width"]

# status: 0 = ok (gruen), 1 = gelb (Baseline < max), 2 = rot (unter Baseline).
# Downgrades in Phase "build" (Datenerzeugung, GPU idle) werden NICHT rot gezeigt,
# nur protokolliert -> hier auf Gelb zurueckgestuft.
func status_level() -> int:
	var in_build := String(context.get("phase", "")).begins_with("build")
	if is_below_baseline() and not in_build:
		return 2
	if baseline_below_max() or is_below_baseline():
		return 1
	return 0

func status_color() -> Color:
	match status_level():
		2: return Color(0.9, 0.2, 0.2)
		1: return Color(0.95, 0.75, 0.15)
		_: return Color(0.25, 0.85, 0.35)

## Liest eine sysfs-Datei zeilenweise. Rueckgabe {ok, text}; ok=false, wenn die Datei
## fehlt (kein Fehler, kein push_error). sysfs meldet 4096 Byte, liefert aber kuerzer ->
## get_as_text() wuerde "r != len" werfen, daher zeilenweise.
func _read_raw(path: String) -> Dictionary:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {"ok": false, "text": ""}
	var lines := PackedStringArray()
	while not f.eof_reached():
		lines.append(f.get_line())
	f.close()
	return {"ok": true, "text": "\n".join(lines)}

func _parse_gts(s: String) -> float:
	# z.B. "16.0 GT/s PCIe" -> 16.0
	var t := s.strip_edges()
	var sp := t.split(" ")
	if sp.size() > 0 and sp[0].is_valid_float():
		return sp[0].to_float()
	return 0.0

func _parse_gpu_active(txt: String) -> float:
	# pp_dpm_pcie (AMD/amdgpu): aktive Stufe ist mit '*' markiert, z.B. "1: 16.0GT/s, x16 616Mhz *"
	for line in txt.split("\n"):
		if line.find("*") >= 0:
			var gi := line.find("GT/s")
			if gi > 0:
				var start := gi
				while start > 0 and (line[start - 1].is_valid_int() or line[start - 1] == "." ):
					start -= 1
				var num := line.substr(start, gi - start)
				if num.is_valid_float():
					return num.to_float()
	return 0.0
