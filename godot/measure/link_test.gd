# SPDX-License-Identifier: GPL-3.0-or-later
extends Node
class_name LinkTest
## Link-Messpunkt (--link-test). Misst bei der AKTUELL anliegenden Link-Rate; der Test
## greift NICHT in die DPM-/Link-Einstellung ein. Du stellst die Rate selbst ein
## (DPM per sudo, BIOS/UEFI, oder amdgpu.pcie_gen_cap beim Boot) und startest den Test.
## Jeder Lauf misst A-optimiert, A-naiv sowie pciebench h2d + rebar und haengt den
## Messpunkt an eine kumulative Vergleichsdatei an, verschluesselt nach der GEMESSENEN
## Rate (nicht nach pp_dpm_pcie-Index). So werden Laeufe ueber BIOS-/DPM-Wechsel hinweg
## in einer Tabelle vergleichbar. Entscheidend ist wall-GB/s und FPS (set_buffer dient
## nur als CPU-Staging-Aufschluesselung).
##   --label=&lt;name>  benennt den Messpunkt (sonst "&lt;GT/s> x&lt;width>")
##   --lt-reset       leert die Vergleichsdatei vor diesem Lauf

var _grass: GrassSection
var _link: PcieLinkMonitor
var _hud
var _bytes := 0
var current := {"phase": "init", "section": "Link-Test", "stage_mib": 64, "bytes": 0,
	"fps": 0.0, "frametime_ms": 0.0, "bandwidth_gbs": 0.0, "set_index": 0,
	"cpu_set_ms": 0.0, "gpu_ms": 0.0, "mode": ""}
var finished := false
var results := {}

const STORE_PATH := "res://results/linktest_points.json"

func configure(grass: GrassSection, link: PcieLinkMonitor, hud) -> void:
	_grass = grass
	_link = link
	_hud = hud

func start() -> void:
	_run()

func _run() -> void:
	for i in 3:
		await get_tree().process_frame

	# Reiner Anzeige-Modus: Tabelle aus der Vergleichsdatei, ohne zu messen.
	if Config.lt_show:
		var store := _load_store()
		results = store
		finished = true
		if store["points"].is_empty():
			print(">>> Keine Messpunkte in ", ProjectSettings.globalize_path(STORE_PATH))
		else:
			# Verdikte auf aktuellen Stand bringen (verdict_at_measure bleibt erhalten).
			if LinkReport.refresh_verdicts(store):
				_save_store(store)
				print(">>> Verdikte in der Vergleichsdatei aktualisiert (Messzeit-Wert als verdict_at_measure bewahrt).")
			_print_table(store, "(nur Anzeige)")
		await _wait(5.0)
		get_tree().quit()
		return

	if not _grass.layout_ok():
		print("SUMMARY FEHLER: Layout nicht verifiziert")
		get_tree().quit()
		return

	# Volle Messdauer ausser im Schnelllauf (--lt-auto).
	var full := not Config.lt_auto
	var warm := Config.warmup_s if full else 0.4
	var dur := Config.measure_s if full else 0.8
	var pcie_dur := 4 if full else 1

	# Aktuelle Link-Rate lesen (der Test aendert sie NICHT).
	var link: Dictionary = _link.read_now()
	var speed: float = link.get("speed_gts", 0.0)
	var width: int = int(link.get("width", 0))
	var label: String = Config.lt_label if not Config.lt_label.is_empty() else "%.1fGT/s x%d" % [speed, width]
	var theo := Config.theoretical_link_gbs(speed, width)

	# pciebench EINMAL pro Punkt (Link ist waehrend des Laufs konstant).
	current["phase"] = "%s — pciebench h2d …" % label
	await get_tree().process_frame
	var pb_h2d: Dictionary = PciebenchReference.run("h2d", pcie_dur)
	current["phase"] = "%s — pciebench rebar …" % label
	await get_tree().process_frame
	var pb_rebar: Dictionary = PciebenchReference.run("rebar", pcie_dur)
	var pcie := _extract_pcie(pb_h2d, pb_rebar)

	print("--- Messpunkt \"%s\": %.1f GT/s x%d | pciebench h2d %.2f GB/s | theo %.2f GB/s ---" % [
		label, speed, width, pcie.get("h2d_gbs", 0.0), theo])

	# Staging-Puffer-Groesse (fuer Staging-Rueckstau-Diagnose, s. Verdikt "Staging-begrenzt").
	var staging_mib := int(ProjectSettings.get_setting("rendering/rendering_device/staging_buffer/max_size_mb", 128))
	var staging_block_kb := int(ProjectSettings.get_setting("rendering/rendering_device/staging_buffer/block_size_kb", 256))
	var staging_bytes := staging_mib * Config.MIB

	# Stufen bei DIESEM Link messen (Verdikt pro Stufe). --lt-stages schraenkt ein.
	var stage_list: Array = Config.lt_stages if not Config.lt_stages.is_empty() else Config.stages
	var stages_out: Array = []
	for mib in stage_list:
		current["stage_mib"] = mib
		current["phase"] = "%s — Stufe %d MiB: erzeuge Daten …" % [label, mib]
		var info: Dictionary = await _grass.build_stage_async(mib, func(_p): pass)
		_bytes = info["bytes"]
		current["bytes"] = _bytes
		current["phase"] = "%s — Stufe %d MiB: messe …" % [label, mib]
		var a_opt := await _measure_godot(true, dur, warm)
		var a_naiv := await _measure_godot(false, dur, warm)
		var exp_dma_ms := (float(_bytes) / (theo * Config.GB) * 1000.0) if theo > 0.0 else 0.0
		var sv := Config.upload_verdict(
			a_opt["bw_wall_gbs"], pcie.get("h2d_gbs", 0.0),
			a_opt["cpu_set_ms_median"], a_opt.get("render_gpu_ms_mean", 0.0))
		stages_out.append({
			"mib": mib,
			"bytes": _bytes,
			"instance_count": info["instance_count"],
			"exp_staging_dma_ms": exp_dma_ms,
			"godot": {"A-optimiert": a_opt, "A-naiv": a_naiv},
			"verdict_at_measure": sv,
		})
		print("    Stufe %4d MiB (%d Halme): Aopt wall %.2f GB/s @ %.0f FPS | render-gpu %.2f ms | %s (%.0f %% h2d)" % [
			mib, int(info["instance_count"]), a_opt["bw_wall_gbs"], a_opt["fps_mean"],
			a_opt.get("render_gpu_ms_mean", 0.0), sv.get("verdict", "-"), sv.get("ratio", 0.0) * 100.0])

	var point := {
		"label": label,
		"timestamp": Time.get_datetime_string_from_system(),
		"measured_speed_gts": speed,
		"measured_width": width,
		"gpu_dpm_gts": link.get("gpu_dpm_gts", 0.0),
		"detected_link": link,
		"theo_link_gbs": theo,
		"renderer": _renderer_summary(),
		"gpu_type": Config.gpu_type_label(),
		"is_discrete": Config.gpu_is_discrete(),
		"link_available": link.get("link_ok", false),
		"gpu_dpm_available": link.get("gpu_dpm_ok", false),
		"staging_max_mib": staging_mib,
		"staging_block_kb": staging_block_kb,
		"staging_bytes": staging_bytes,
		"pciebench": pcie,
		"stages": stages_out,
	}
	# Verdikt je Stufe final ableiten (inkl. Kategorie "Staging-begrenzt", die den
	# punktweiten CPU-Kopie-Referenzwert und die Staging-Groesse braucht).
	for st in point["stages"]:
		st["verdict"] = LinkReport.stage_verdict(st, point)

	# Kumulative Vergleichsdatei (Schluessel = Label; mehrere Laeufe mergen).
	var store := _load_store()
	if store["points"].has(label):
		print(">>> Hinweis: Messpunkt \"%s\" existierte bereits und wird ueberschrieben (nutze --label fuer eigene Namen)." % label)
	store["points"][label] = point
	# Auch die bereits gespeicherten Punkte auf den aktuellen Verdikt-Stand bringen.
	LinkReport.refresh_verdicts(store)
	_save_store(store)

	# Einzel-Snapshot zusaetzlich ablegen.
	var snap := {
		"tool": "pciebench-godot link-point",
		"godot_version": Engine.get_version_info()["string"],
		"measure_s": dur,
		"warmup_s": warm,
		"pciebench_measure_s": pcie_dur,
		"stages_mib": Config.stages,
		"link_max": _link.max_caps,
		"point": point,
	}
	var path := ResultsWriter.save_named(snap, "linktest")

	results = store
	finished = true
	current["phase"] = "Messpunkt \"%s\" gespeichert. (schliesst gleich; ESC = sofort)" % label
	_print_table(store, path)
	# Finite Messung: schliesst sich selbst (ESC beendet frueher).
	await _wait(6.0)
	get_tree().quit()

## Laedt die kumulative Vergleichsdatei; bei --lt-reset oder Fehler frischer Stand.
func _load_store() -> Dictionary:
	var empty := {"tool": "pciebench-godot link-points", "points": {}}
	if Config.lt_reset:
		return empty
	if not FileAccess.file_exists(STORE_PATH):
		return empty
	var f := FileAccess.open(STORE_PATH, FileAccess.READ)
	if f == null:
		return empty
	var txt := f.get_as_text()
	f.close()
	var parsed = JSON.parse_string(txt)
	if typeof(parsed) != TYPE_DICTIONARY or not parsed.has("points"):
		print(">>> Warnung: Vergleichsdatei unlesbar, starte neu.")
		return empty
	return parsed

func _save_store(store: Dictionary) -> void:
	var f := FileAccess.open(STORE_PATH, FileAccess.WRITE)
	if f == null:
		print(">>> FEHLER: kann Vergleichsdatei nicht schreiben: ", STORE_PATH)
		return
	f.store_string(JSON.stringify(store, "  "))
	f.close()

func _measure_godot(opt: bool, dur: float, warm := 0.4) -> Dictionary:
	_grass.set_mode_optimized(opt)
	current["mode"] = _grass.mode_name()
	# Warm-up
	var tw := Time.get_ticks_usec() + int(warm * 1_000_000.0)
	while Time.get_ticks_usec() < tw:
		_grass.upload_frame()
		await get_tree().process_frame
	var vp := get_viewport().get_viewport_rid()
	var calls := PackedFloat64Array()
	var dts := PackedFloat64Array()
	var gpu_sum := 0.0
	var gpu_n := 0
	var cpu_sum := 0.0
	var cpu_n := 0
	var prev := Time.get_ticks_usec()
	var t_end := Time.get_ticks_usec() + int(dur * 1_000_000.0)
	while Time.get_ticks_usec() < t_end:
		var cs := _grass.upload_frame()
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var dt := float(now - prev) / 1_000_000.0
		prev = now
		calls.append(cs)
		dts.append(dt)
		# Render-Zeit der Draw-Passes (umfasst NICHT den Upload-Transfer).
		var g := RenderingServer.viewport_get_measured_render_time_gpu(vp)
		var c := RenderingServer.viewport_get_measured_render_time_cpu(vp)
		if g > 0.0:
			gpu_sum += g
			gpu_n += 1
		if c > 0.0:
			cpu_sum += c
			cpu_n += 1
		current["cpu_set_ms"] = cs
		current["gpu_ms"] = g
		current["frametime_ms"] = dt * 1000.0
		current["fps"] = (1.0 / dt) if dt > 0.0 else 0.0
		current["bandwidth_gbs"] = float(_bytes) * current["fps"] / Config.GB
	var cs_med := _median(calls)
	var ft_mean := 0.0
	var fps := 0.0
	if dts.size() > 0:
		var sum := 0.0
		for d in dts:
			sum += d
		ft_mean = sum / float(dts.size()) * 1000.0
		fps = float(dts.size()) / sum
	return {
		"cpu_set_ms_median": cs_med,
		"cpu_copy_gbs": (float(_bytes) / (cs_med / 1000.0) / Config.GB) if cs_med > 0.0 else 0.0,
		"fps_mean": fps,
		"frametime_ms_mean": ft_mean,
		"bw_wall_gbs": float(_bytes) * fps / Config.GB,
		"render_gpu_ms_mean": (gpu_sum / float(gpu_n)) if gpu_n > 0 else 0.0,
		"render_cpu_ms_mean": (cpu_sum / float(cpu_n)) if cpu_n > 0 else 0.0,
	}

func _extract_pcie(h2d_res: Dictionary, rebar_res: Dictionary) -> Dictionary:
	var out := {"h2d_ok": h2d_res.get("ok", false), "rebar_ok": rebar_res.get("ok", false)}
	if h2d_res.get("ok", false):
		var h: Dictionary = h2d_res.get("h2d", {})
		out["h2d_gbs"] = h.get("mean_gbs", 0.0)
		out["h2d_link_gts"] = h.get("link_gts", 0.0)
	if rebar_res.get("ok", false):
		var bt: Dictionary = rebar_res.get("results_by_test", {})
		out["rebar_write_gbs"] = bt.get("rebar_write", {}).get("mean_gbs", 0.0)
		out["rebar_read_gbs"] = bt.get("rebar_read", {}).get("mean_gbs", 0.0)
	return out

## Renderer-/Treiber-Zeile fuer die Nachvollziehbarkeit (Vulkan/RADV, GPU, Mesa-Version).
func _renderer_summary() -> String:
	var di := OS.get_video_adapter_driver_info()
	var drv := ""
	if di.size() >= 2 and not str(di[1]).strip_edges().is_empty():
		drv = "%s %s" % [di[0], di[1]]
	elif di.size() >= 1 and not str(di[0]).strip_edges().is_empty():
		drv = str(di[0])
	var base := "Vulkan %s — %s" % [
		RenderingServer.get_video_adapter_api_version(),
		RenderingServer.get_video_adapter_name()]
	return "%s (%s)" % [base, drv] if not drv.is_empty() else base

func _median(a: PackedFloat64Array) -> float:
	if a.is_empty():
		return 0.0
	var s := a.duplicate()
	s.sort()
	return s[s.size() / 2]

func _wait(sec: float) -> void:
	var t_end := Time.get_ticks_usec() + int(sec * 1_000_000.0)
	while Time.get_ticks_usec() < t_end:
		await get_tree().process_frame

## Vergleichstabelle aller kumulierten Messpunkte (je Stufe eine Zeile),
## sortiert nach gemessener Link-Rate und Stufe. Entscheidend: wall-GB/s & FPS.
func _print_table(store: Dictionary, path: String) -> void:
	var pts: Array = store["points"].values()
	pts.sort_custom(func(a, b): return float(a["measured_speed_gts"]) < float(b["measured_speed_gts"]))
	print("")
	print("============== LINK-MESSPUNKTE (kumuliert, %d) ==============" % pts.size())
	print("ENTSCHEIDEND: wall-GB/s & FPS. set_buffer = reine CPU-Staging-Kopie (nur Aufschluesselung).")
	print("")
	var header := "%-14s %-11s %5s %9s %8s %9s %9s %9s %8s %-18s" % [
		"Messpunkt", "Link", "Stufe", "Aopt-wall", "Aopt-FPS", "Anv-wall",
		"rnd-gpu", "pcie-h2d", "sb-opt", "Verdikt"]
	print(header)
	print("Stufe=MiB; GB/s bzw. FPS; rnd-gpu/sb-opt=ms; pcie-h2d je Punkt (Link konstant).")
	print("-".repeat(header.length()))
	for pt in pts:
		var p: Dictionary = pt.get("pciebench", {})
		var h2d: float = p.get("h2d_gbs", 0.0)
		var link_str := "%.1f x%d" % [float(pt.get("measured_speed_gts", 0.0)), int(pt.get("measured_width", 0))]
		var first := true
		for st in LinkReport.stages_of(pt):
			var opt: Dictionary = st.get("godot", {}).get("A-optimiert", {})
			var naiv: Dictionary = st.get("godot", {}).get("A-naiv", {})
			var v := LinkReport.stage_verdict(st, pt)
			print("%-14s %-11s %5d %9.2f %8.1f %9.2f %9.2f %9.2f %8.2f %-18s" % [
				(str(pt.get("label", "")).substr(0, 14) if first else ""),
				(link_str if first else ""),
				int(st.get("mib", 0)),
				opt.get("bw_wall_gbs", 0.0), opt.get("fps_mean", 0.0),
				naiv.get("bw_wall_gbs", 0.0), opt.get("render_gpu_ms_mean", 0.0),
				h2d, opt.get("cpu_set_ms_median", 0.0),
				"%s %.0f%%" % [v.get("verdict", "-"), v.get("ratio", 0.0) * 100.0]])
			first = false
	print("-".repeat(header.length()))
	var report := LinkReport.write(store)
	if not report.is_empty():
		print("Ergebnisseite (HTML): ", report)
	print("Snapshot: ", path)
	print("Vergleichsdatei: ", ProjectSettings.globalize_path(STORE_PATH))
	print("Mehr Messpunkte: Link anders einstellen (DPM/BIOS/pcie_gen_cap) und erneut starten.")
	print("  Eigener Name: --label=<name>.  Tabelle leeren: --lt-reset.")
	print("============================================================")
