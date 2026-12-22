# SPDX-License-Identifier: GPL-3.0-or-later
extends RefCounted
class_name LinkReport
## Erzeugt eine HTML-Ergebnisseite aus der kumulativen Link-Messpunkt-Datei.
## Vorgaben:
##  - Schwelle nur als Intervall zwischen GEMESSENEN Punkten (keine Extrapolation);
##    bei nur einem Punkt kein Schwellen-Satz.
##  - Prognosen (nicht gemessene Raten) strikt getrennt, mit Angabe der Datenbasis
##    (welche Stufen), je Stufe eine Zeile — aus dem gemessenen CPU-Kopie-Limit.
##  - Pro Punkt: Datum/Zeit, Label, erkannte Rate, Stufe(n), Renderer/Treiber.
## Ein Messpunkt enthaelt "stages": [{mib, godot:{A-optimiert,A-naiv}, verdict}, ...]
## und EIN "pciebench" (Link ist pro Punkt konstant). Alte, flache Punkte (ohne
## "stages") werden als Ein-Stufen-Punkt normalisiert.

const REPORT_PATH := "res://results/linktest_report.html"
const STD_RATES := [2.5, 5.0, 8.0, 16.0, 32.0]

static func gen_name(gts: float) -> String:
	if gts >= 31.0:
		return "Gen5"
	if gts >= 15.0:
		return "Gen4"
	if gts >= 7.0:
		return "Gen3"
	if gts >= 4.0:
		return "Gen2"
	if gts >= 2.0:
		return "Gen1"
	return "?"

static func esc(v) -> String:
	var t := str(v)
	t = t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;")
	return t

static func point_pcie(pt: Dictionary) -> Dictionary:
	return pt.get("pciebench", {})

## Normalisiert einen Punkt auf eine Liste von Stufen-Dicts (alt wie neu).
static func stages_of(pt: Dictionary) -> Array:
	if pt.has("stages"):
		return pt["stages"]
	return [{
		"mib": int(pt.get("stage_mib", 64)),
		"bytes": pt.get("bytes", 0),
		"instance_count": pt.get("instance_count", 0),
		"exp_staging_dma_ms": pt.get("exp_staging_dma_ms", 0.0),
		"godot": pt.get("godot", {}),
		"verdict": pt.get("verdict", {}),
	}]

## Punktweiter CPU-Kopie-Referenzwert (GB/s): Median der cpu-copy-Rate ueber Stufen, deren
## Frame bequem in den Staging-Puffer passt (staging >= 2*N). Dient als "lineare Erwartung".
static func point_cpu_ref_gbs(pt: Dictionary) -> float:
	var staging := int(pt.get("staging_bytes", 0))
	var unstalled: Array = []
	var all_rates: Array = []
	for s in stages_of(pt):
		var o: Dictionary = s.get("godot", {}).get("A-optimiert", {})
		var set_ms: float = o.get("cpu_set_ms_median", 0.0)
		var b := float(s.get("bytes", 0))
		if set_ms > 0.0 and b > 0.0:
			var r := b / (set_ms / 1000.0) / Config.GB
			all_rates.append(r)
			if staging > 0 and staging >= 2 * int(s.get("bytes", 0)):
				unstalled.append(r)
	var pool: Array = unstalled if not unstalled.is_empty() else all_rates
	if pool.is_empty():
		return 0.0
	pool.sort()
	return float(pool[pool.size() / 2])

## Frame-Zeit (ms) einer Messung aus der FPS. 0, wenn unbekannt.
static func frametime_ms(o: Dictionary) -> float:
	var fps: float = o.get("fps_mean", 0.0)
	return (1000.0 / fps) if fps > 0.0 else 0.0

## Ist der gemessene render-gpu-Wert plausibel? Unplausibel, wenn er ueber der Frame-Zeit
## liegt (physikalisch unmoeglich) — tritt bei Staging-Stalls auf. Dann NICHT fuers Verdikt nutzen.
static func render_plausible(o: Dictionary) -> bool:
	if not o.has("render_gpu_ms_mean"):
		return false
	var ft := frametime_ms(o)
	var r: float = o.get("render_gpu_ms_mean", 0.0)
	return r > 0.0 and ft > 0.0 and r <= ft

## Seriell-Modell: Durchsatz, wenn CPU-Kopie und Staging->VRAM-DMA vollstaendig nacheinander
## laufen: 1 / (1/cpu_copy + 1/dma). Alle Raten in GB/s. 0, wenn eine Rate fehlt.
static func serial_wall_gbs(cpu_copy_gbs: float, dma_gbs: float) -> float:
	if cpu_copy_gbs <= 0.0 or dma_gbs <= 0.0:
		return 0.0
	return 1.0 / (1.0 / cpu_copy_gbs + 1.0 / dma_gbs)

## Verdikt einer Stufe. Basis (PCIe/Render/CPU) aus Config.upload_verdict — ein unplausibler
## render-gpu-Wert (> Frame-Zeit) geht NICHT ein. Zusaetzlich zwei Staging-Kategorien, falls
## Staging < 2*N: "voll serialisiert" (gemessene wall ~ Seriell-Modell, ±15 %), sonst
## "teilweise serialisiert" (set_buffer > 120 % des linearen Werts). Immer frisch berechnet.
static func stage_verdict(st: Dictionary, pt: Dictionary) -> Dictionary:
	var pcie: Dictionary = point_pcie(pt)
	var o: Dictionary = st.get("godot", {}).get("A-optimiert", {})
	var h2d: float = pcie.get("h2d_gbs", 0.0)
	var wall: float = o.get("bw_wall_gbs", 0.0)
	# Plausibilitaetsfilter: unplausiblen render-gpu nicht fuers Verdikt verwenden.
	var render_for_verdict: float = float(o.get("render_gpu_ms_mean", 0.0)) if render_plausible(o) else 0.0
	var base := Config.upload_verdict(wall, h2d, o.get("cpu_set_ms_median", 0.0), render_for_verdict)
	if base.get("code", "") != "cpu":
		return base
	var staging := int(pt.get("staging_bytes", 0))
	var n := int(st.get("bytes", 0))
	var cpu_ref := point_cpu_ref_gbs(pt)
	if staging > 0 and n > 0 and cpu_ref > 0.0 and staging < 2 * n:
		var ws := serial_wall_gbs(cpu_ref, h2d)
		# Voll serialisiert: gemessene wall deckt sich mit dem Seriell-Modell (±15 %).
		if ws > 0.0 and wall > 0.0 and absf(wall - ws) <= 0.15 * ws:
			return {
				"verdict": "Staging-begrenzt (voll serialisiert)",
				"code": "staging", "ratio": base.get("ratio", 0.0), "wall_seriell": ws,
			}
		# Teilweise serialisiert: set_buffer selbst liegt deutlich ueber dem linearen Wert.
		var set_ms: float = o.get("cpu_set_ms_median", 0.0)
		var exp_ms := float(n) / (cpu_ref * Config.GB) * 1000.0
		if exp_ms > 0.0 and set_ms > 1.2 * exp_ms:
			return {
				"verdict": "Staging-begrenzt (teilweise serialisiert)",
				"code": "staging", "ratio": base.get("ratio", 0.0),
				"wall_seriell": ws, "exp_set_ms": exp_ms,
			}
	return base

## Aktualisiert die gespeicherten Verdikte aller Punkte auf den aktuellen Stand
## (inkl. Kategorie "Staging-begrenzt"). Das Messzeit-Verdikt bleibt als
## "verdict_at_measure" erhalten. Gibt true zurueck, wenn sich etwas geaendert hat.
static func refresh_verdicts(store: Dictionary) -> bool:
	var changed := false
	for pt in store.get("points", {}).values():
		if pt.has("stages"):
			for st in pt["stages"]:
				if st.has("verdict") and not st.has("verdict_at_measure"):
					st["verdict_at_measure"] = st["verdict"]
					changed = true
				var nv := stage_verdict(st, pt)
				if String(st.get("verdict", {}).get("code", "")) != String(nv.get("code", "")):
					changed = true
				st["verdict"] = nv
		else:
			if pt.has("verdict") and not pt.has("verdict_at_measure"):
				pt["verdict_at_measure"] = pt["verdict"]
				changed = true
			var sts := stages_of(pt)
			if not sts.is_empty():
				var nv2 := stage_verdict(sts[0], pt)
				if String(pt.get("verdict", {}).get("code", "")) != String(nv2.get("code", "")):
					changed = true
				pt["verdict"] = nv2
	return changed

static func _opt(st: Dictionary) -> Dictionary:
	return st.get("godot", {}).get("A-optimiert", {})

static func _naiv(st: Dictionary) -> Dictionary:
	return st.get("godot", {}).get("A-naiv", {})

static func _link_str(pt: Dictionary) -> String:
	return "%.1f GT/s ×%d (%s)" % [
		float(pt.get("measured_speed_gts", 0.0)), int(pt.get("measured_width", 0)),
		gen_name(float(pt.get("measured_speed_gts", 0.0)))]

static func _stage_by_mib(pt: Dictionary, mib: int) -> Dictionary:
	for st in stages_of(pt):
		if int(st.get("mib", -1)) == mib:
			return st
	return {}

static func _fmt_stage_list(mibs: Array) -> String:
	var parts := PackedStringArray()
	for m in mibs:
		parts.append("%d" % int(m))
	return ", ".join(parts)

## Nutzte dieser Punkt Godots Standard-Staging (128 MiB / 256 KB, unveraendertes Projekt)?
static func _is_godot_default(pt: Dictionary) -> bool:
	return int(pt.get("staging_max_mib", 0)) == 128 and int(pt.get("staging_block_kb", 0)) == 256

## Bezeichnung des neuen Engpasses hinter der Schwelle, aus der Menge der hoeheren Codes.
static func _higher_label(codes: Dictionary) -> String:
	var parts := PackedStringArray()
	if codes.has("cpu"):
		parts.append("zur CPU-Kopie")
	if codes.has("staging"):
		parts.append("zum Staging-Rückstau (Kopie+DMA)")
	if codes.has("render"):
		parts.append("zum Rendering")
	if parts.is_empty():
		return "zu einer anderen Grenze"
	return " bzw. ".join(parts)

## Schreibt die HTML-Seite; gibt den absoluten Pfad zurueck (oder "" bei Fehler).
static func write(store: Dictionary) -> String:
	var pts: Array = store.get("points", {}).values()
	pts.sort_custom(func(a, b): return float(a["measured_speed_gts"]) < float(b["measured_speed_gts"]))

	var H := PackedStringArray()
	H.append("<!DOCTYPE html>")
	H.append("<html lang=\"de\"><head><meta charset=\"utf-8\">")
	H.append("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">")
	H.append("<title>pciebench-godot — Link-Messpunkte</title>")
	H.append(_style())
	H.append("</head><body>")
	H.append("<h1>pciebench-godot — Link-Messpunkte</h1>")
	H.append("<p class=\"sub\">Erzeugt %s · %d Messpunkt(e). <b>Entscheidend:</b> wall-GB/s &amp; FPS (durch Upload/Render begrenzt); <code>set_buffer</code> ist nur die CPU-Staging-Kopie.</p>" % [
		esc(Time.get_datetime_string_from_system()), pts.size()])

	# Banner, falls ein Punkt ohne dedizierten PCIe-Link gemessen wurde (iGPU/virtuell/CPU).
	var nondisc := 0
	for pt in pts:
		if not bool(pt.get("is_discrete", true)):
			nondisc += 1
	if nondisc > 0:
		H.append("<p class=\"banner\">⚠ %d Messpunkt(e) auf nicht-dedizierter GPU (integriert/virtuell/CPU): <b>kein PCIe-Link</b> — die Werte messen Speicherbandbreite (UMA), nicht PCIe. Link-Schwelle und theoretische Link-Bandbreite gelten dort nicht.</p>" % nondisc)

	H.append(_threshold_html(pts))

	H.append("<h2>Messungen</h2>")
	if pts.is_empty():
		H.append("<p class=\"note\">Keine Messpunkte vorhanden.</p>")
	else:
		for pt in pts:
			H.append(_point_block(pt))

	H.append(_prediction_html(pts))

	H.append("<h2>Lesehilfe</h2>")
	H.append("<ul class=\"legend\">")
	H.append("<li><b>wall-GB/s</b> = N × FPS (tatsächlich pro Frame hochgeladene Datenmenge).</li>")
	H.append("<li><b>pcie-h2d</b> = pciebench Host→Device im gleichen Link-Zustand (DMA-Obergrenze), je Punkt einmal gemessen.</li>")
	H.append("<li><b>Verdikt</b>: wall ≥ %d %% von pcie-h2d → PCIe-begrenzt; sonst Render-begrenzt (plausible GPU-Zeit dominiert) bzw. CPU-Kopie-begrenzt.</li>" % int(Config.PCIE_BOUND_FRACTION * 100.0))
	H.append("<li><b>Staging-begrenzt</b> (nur bei Staging-Puffer &lt; 2×N): <i>voll serialisiert</i>, wenn die gemessene wall dem Seriell-Modell <code>1/(1/CPU-Kopie + 1/h2d)</code> entspricht (±15 %); <i>teilweise serialisiert</i>, wenn stattdessen set_buffer &gt; 120 % des linearen Werts. <b>wall seriell</b> ist dieser Modellwert.</li>")
	H.append("<li><b>render-gpu</b> = GPU-Zeit der Draw-Passes (ohne Upload-Transfer). Liegt der Messwert über der Frame-Zeit, ist er <span class=\"implausible\">unplausibel</span> (Rohwert in Klammern) und geht <i>nicht</i> ins Verdikt ein — ein bekanntes Artefakt bei Staging-Stalls. <b>erw. DMA</b> = erwartete Staging→VRAM-DMA bei theoretischer Link-Bandbreite.</li>")
	H.append("<li><b>set_buffer</b> bleibt konstant, solange der Staging-Buffer nicht staut (reine RAM-Kopie, link-unabhängig); staut er, steigt set_buffer über den linearen Wert.</li>")
	H.append("</ul>")
	H.append("<p class=\"foot\">pciebench-godot · GPU-Upload-Benchmark (Godot 4). Prognosezeilen sind klar als solche markiert und beruhen nicht auf einer Messung.</p>")
	H.append("</body></html>")

	var html := "\n".join(H)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("res://results"))
	var f := FileAccess.open(REPORT_PATH, FileAccess.WRITE)
	if f == null:
		push_error("Kann HTML-Report nicht schreiben: " + REPORT_PATH)
		return ""
	f.store_string(html)
	f.close()
	return ProjectSettings.globalize_path(REPORT_PATH)

static func _threshold_html(pts: Array) -> String:
	# Nur Punkte mit echtem PCIe-Link (dediziert + sysfs lesbar) ergeben eine Schwelle.
	var linked: Array = []
	for pt in pts:
		if bool(pt.get("is_discrete", true)) and bool(pt.get("link_available", true)):
			linked.append(pt)
	if linked.size() < 2:
		var s := "<h2>Schwelle</h2>"
		if linked.size() == 1:
			s += "<p class=\"note\">Nur ein Messpunkt mit PCIe-Link — für eine Schwelle mindestens zwei Link-Raten messen.</p>"
		elif linked.is_empty():
			s += "<p class=\"note\">Keine Messpunkte mit auslesbarem PCIe-Link (z. B. nur integrierte GPU) — keine Link-Schwelle.</p>"
		return s
	var sentences := PackedStringArray()
	# Benachbarte Punkte (nach Link-Rate) je gemeinsamer Stufe vergleichen.
	for i in range(linked.size() - 1):
		var lo: Dictionary = linked[i]
		var hi: Dictionary = linked[i + 1]
		var trans_mibs: Array = []
		var higher_codes := {}
		for st in stages_of(lo):
			var mib := int(st.get("mib", 0))
			var hst := _stage_by_mib(hi, mib)
			if hst.is_empty():
				continue
			var vlo := stage_verdict(st, lo)
			var vhi := stage_verdict(hst, hi)
			if vlo.get("code", "") == "pcie" and vhi.get("code", "") != "pcie":
				trans_mibs.append(mib)
				higher_codes[vhi.get("code", "")] = true
		if not trans_mibs.is_empty():
			trans_mibs.sort()
			sentences.append("Zwischen %s und %s wechselt der Engpass vom PCIe-Link %s. Ab %s bringt mehr Link-Bandbreite in diesem Upload-Pfad keinen Gewinn (gemessen bei %s MiB/Frame)." % [
				_link_str(lo), _link_str(hi), _higher_label(higher_codes), _link_str(hi), _fmt_stage_list(trans_mibs)])
	var out := "<h2>Schwelle</h2>"
	if sentences.is_empty():
		out += "<p class=\"note\">Kein Engpass-Wechsel im gemessenen Bereich (gleiche Begrenzung über die gemessenen Raten/Stufen).</p>"
	else:
		out += "<p class=\"threshold\">" + "<br>".join(sentences) + "</p>"
		out += "<p class=\"note\">Gilt bei ausreichendem Staging-Puffer (≥ 2× Upload pro Frame). Mit Godot-Standard-Staging bleiben Uploads &gt; 64 MiB/Frame seriell und damit von der Link-Rate abhängig.</p>"
	return out

static func _point_block(pt: Dictionary) -> String:
	var pcie := point_pcie(pt)
	var is_disc := bool(pt.get("is_discrete", true))
	var link_avail := bool(pt.get("link_available", true))
	var H := PackedStringArray()
	var is_default := _is_godot_default(pt)
	H.append("<div class=\"point%s\">" % (" godefault" if is_default else ""))
	var link_disp := _link_str(pt) if link_avail else "PCIe-Link n/a"
	var theo_disp := ("%.2f GB/s" % float(pt.get("theo_link_gbs", 0.0))) if link_avail else "n/a"
	var tag := " <span class=\"tag-default\">Godot-Standard (unverändertes Projekt)</span>" if is_default else ""
	H.append("<h3>%s — %s%s</h3>" % [esc(pt.get("label", "")), link_disp, tag])
	if is_default:
		H.append("<p class=\"note\">Mit Godots Standard-Staging (128 MiB) sind Uploads &gt; 64 MiB/Frame seriell und PCIe-abhängig; ab Staging &ge; 2× Upload ist die CPU-Kopie das Limit.</p>")
	H.append("<p class=\"pmeta\">📅 %s · 🖥 %s · pcie-h2d <b>%.2f</b> GB/s · rebar-wr %.2f · theo %s</p>" % [
		esc(pt.get("timestamp", "n/a")), esc(pt.get("renderer", "n/a")),
		pcie.get("h2d_gbs", 0.0), pcie.get("rebar_write_gbs", 0.0), theo_disp])
	if not is_disc:
		H.append("<p class=\"warn\">⚠ %s erkannt — kein dedizierter PCIe-Link; Werte = Speicherbandbreite (UMA).</p>" % esc(pt.get("gpu_type", "integrierte GPU")))
	elif not link_avail:
		H.append("<p class=\"warn\">⚠ PCIe-Link nicht auslesbar (sysfs n/a) — Verdikt stützt sich nur auf das pciebench-Verhältnis.</p>")
	H.append("<table class=\"grid\"><thead><tr>")
	for h in ["Stufe", "A-opt wall", "A-opt FPS", "A-naiv wall", "render-gpu", "erw. DMA", "set_buf opt/naiv", "wall seriell", "Verdikt"]:
		H.append("<th>%s</th>" % h)
	H.append("</tr><tr class=\"units\">")
	for u in ["MiB", "GB/s", "1/s", "GB/s", "ms", "ms", "ms", "GB/s", "(wall/h2d)"]:
		H.append("<th>%s</th>" % u)
	H.append("</tr></thead><tbody>")
	var staging := int(pt.get("staging_bytes", 0))
	var cpu_ref := point_cpu_ref_gbs(pt)
	var sts := stages_of(pt)
	sts.sort_custom(func(a, b): return int(a.get("mib", 0)) < int(b.get("mib", 0)))
	for st in sts:
		var o := _opt(st)
		var n := _naiv(st)
		var v := stage_verdict(st, pt)
		var code: String = v.get("code", "unklar")
		var nbytes := int(st.get("bytes", 0))
		# render-gpu: fehlend -> "n/a"; groesser als Frame-Zeit -> unplausibel (Rohwert in Klammern).
		var rnd := "n/a"
		if o.has("render_gpu_ms_mean"):
			if render_plausible(o):
				rnd = "%.2f" % float(o["render_gpu_ms_mean"])
			else:
				rnd = "<span class=\"implausible\">unplausibel</span> (%.0f)" % float(o["render_gpu_ms_mean"])
		# wall seriell: nur sinnvoll, wenn der Frame nicht in den Staging-Puffer passt (staging < 2*N).
		var ws_disp := "—"
		if staging > 0 and nbytes > 0 and staging < 2 * nbytes:
			var ws := serial_wall_gbs(cpu_ref, pcie.get("h2d_gbs", 0.0))
			if ws > 0.0:
				ws_disp = "%.2f" % ws
		H.append("<tr class=\"main\">")
		H.append("<td class=\"link\">%d</td>" % int(st.get("mib", 0)))
		H.append("<td class=\"strong\">%.2f</td>" % o.get("bw_wall_gbs", 0.0))
		H.append("<td class=\"strong\">%.1f</td>" % o.get("fps_mean", 0.0))
		H.append("<td>%.2f</td>" % n.get("bw_wall_gbs", 0.0))
		H.append("<td>%s</td>" % rnd)
		H.append("<td>%.1f</td>" % float(st.get("exp_staging_dma_ms", 0.0)))
		H.append("<td>%.2f / %.2f</td>" % [o.get("cpu_set_ms_median", 0.0), n.get("cpu_set_ms_median", 0.0)])
		H.append("<td>%s</td>" % ws_disp)
		H.append("<td><span class=\"badge %s\">%s</span><span class=\"ratio\">%.0f %%</span></td>" % [
			code, esc(v.get("verdict", "-")), v.get("ratio", 0.0) * 100.0])
		H.append("</tr>")
	H.append("</tbody></table></div>")
	return "\n".join(H)

## CPU-Kopie-Rate (GB/s) als Median der nicht-stauenden Stufen ALLER Punkte (link-unabhaengig).
static func _global_cpu_ref(pts: Array) -> float:
	var rates: Array = []
	for pt in pts:
		var staging := int(pt.get("staging_bytes", 0))
		for s in stages_of(pt):
			var o: Dictionary = s.get("godot", {}).get("A-optimiert", {})
			var set_ms: float = o.get("cpu_set_ms_median", 0.0)
			var b := float(s.get("bytes", 0))
			if set_ms > 0.0 and b > 0.0 and staging > 0 and staging >= 2 * int(s.get("bytes", 0)):
				rates.append(b / (set_ms / 1000.0) / Config.GB)
	if rates.is_empty():
		return 0.0
	rates.sort()
	return float(rates[rates.size() / 2])

## Prognose-Zelle: Seriell-Modellwert + Aenderung in % gegenueber dem gemessenen Gen4-Wert.
static func _pred_cell(ws: float, measured: float) -> String:
	if ws <= 0.0:
		return "n/a"
	if measured <= 0.0:
		return "≈ %.2f" % ws
	var d := (ws - measured) / measured * 100.0
	var sign := "+" if d >= 0.0 else "−"
	return "≈ %.2f <span class=\"ratio\">%s%.0f %%</span>" % [ws, sign, absf(d)]

static func _prediction_html(pts: Array) -> String:
	if pts.is_empty():
		return ""
	var a := _prediction_optimized(pts)
	var b := _prediction_godot_default(pts)
	if a == "" and b == "":
		return ""
	var H := PackedStringArray()
	H.append("<h2>Prognose <span class=\"tag-pred\">nicht gemessen</span></h2>")
	if a != "":
		H.append(a)
	if b != "":
		H.append(b)
	return "\n".join(H)

## Gruppe a) Optimiertes Projekt (Staging >= 2x N): Basis = Punkt mit groesstem Staging-Puffer.
static func _prediction_optimized(pts: Array) -> String:
	var top: Dictionary = pts[0]
	for pt in pts:
		var sp := float(pt.get("measured_speed_gts", 0.0))
		var tsp := float(top.get("measured_speed_gts", 0.0))
		if sp > tsp + 0.05 or (absf(sp - tsp) <= 0.05 and int(pt.get("staging_bytes", 0)) > int(top.get("staging_bytes", 0))):
			top = pt
	var max_speed := float(top.get("measured_speed_gts", 0.0))
	var width := int(top.get("measured_width", 0))
	if not bool(top.get("is_discrete", true)) or not bool(top.get("link_available", true)):
		return ""
	var next_rate := -1.0
	for r in STD_RATES:
		if r > max_speed + 0.1:
			next_rate = r
			break
	if next_rate < 0.0:
		return ""
	var theo := Config.theoretical_link_gbs(next_rate, width)
	var top_theo := float(top.get("theo_link_gbs", 0.0))
	var eff: float = (float(point_pcie(top).get("h2d_gbs", 0.0)) / top_theo) if top_theo > 0.0 else 0.0
	var h2d_next: float = theo * eff
	var cpu_ref_top := point_cpu_ref_gbs(top)
	var rows := PackedStringArray()
	var any_staging := false
	var sts := stages_of(top)
	sts.sort_custom(func(a, b): return int(a.get("mib", 0)) < int(b.get("mib", 0)))
	for st in sts:
		var v := stage_verdict(st, top)
		var code: String = v.get("code", "")
		if code == "pcie" or code == "unklar":
			continue
		if code == "staging":
			any_staging = true
			var ws_next := serial_wall_gbs(cpu_ref_top, h2d_next)
			var ws_disp := ("≈ %.2f" % ws_next) if ws_next > 0.0 else "n/a"
			rows.append("<tr class=\"main\"><td class=\"link\">%d</td><td>%.2f</td><td class=\"strong\">%s</td><td><span class=\"badge staging\">%s</span><span class=\"tag-pred\">Prognose (Seriell-Modell)</span></td></tr>" % [
				int(st.get("mib", 0)), theo, ws_disp, esc(v.get("verdict", "-"))])
		else:
			var wall: float = _opt(st).get("bw_wall_gbs", 0.0)
			rows.append("<tr class=\"main\"><td class=\"link\">%d</td><td>%.2f</td><td class=\"strong\">≈ %.2f</td><td><span class=\"badge %s\">%s</span><span class=\"tag-pred\">Prognose</span></td></tr>" % [
				int(st.get("mib", 0)), theo, wall, code, esc(v.get("verdict", "-"))])
	if rows.is_empty():
		return ""
	var H := PackedStringArray()
	H.append("<h3>a) Optimiertes Projekt (Staging ≥ 2× N)</h3>")
	var basis := "Datenbasis: Messpunkt „%s\" bei %s, Stufen %s MiB, Staging-Puffer %d MiB." % [
		esc(top.get("label", "")), _link_str(top), _fmt_stage_list(_mibs_of(top)), int(top.get("staging_max_mib", 0))]
	var stagingnote := (" Staging-begrenzte Stufen über das Seriell-Modell 1/(1/CPU-Kopie + 1/h2d) mit h2d ≈ %.1f GB/s (theoretisch × Effizienz %.0f %%) geschätzt." % [h2d_next, eff * 100.0]) if any_staging else " Erwartete wall je Stufe aus dem dort gemessenen (link-unabhängigen) Limit."
	H.append("<p class=\"note\">%s%s Keine Messung — nur Erwartung.</p>" % [basis, stagingnote])
	H.append("<table class=\"grid pred\"><thead><tr><th>Stufe (→ %s)</th><th>theo</th><th>erwartete wall</th><th>Erwartung</th></tr>" % gen_name(next_rate))
	H.append("<tr class=\"units\"><th>MiB</th><th>GB/s</th><th>GB/s</th><th></th></tr></thead><tbody>")
	for r in rows:
		H.append(r)
	H.append("</tbody></table>")
	return "\n".join(H)

## Gruppe b) Godot-Standard (128 MiB Staging): Basis = Default-Punkt; staging-begrenzte Stufen
## per Seriell-Modell bei Gen3 (gemessenes h2d) und Gen5 (theoretisch × Gen4-Effizienz).
static func _prediction_godot_default(pts: Array) -> String:
	var dp: Dictionary = {}
	for pt in pts:
		if _is_godot_default(pt):
			dp = pt
			break
	if dp.is_empty() or not bool(dp.get("is_discrete", true)) or not bool(dp.get("link_available", true)):
		return ""
	var cpu_ref := _global_cpu_ref(pts)
	if cpu_ref <= 0.0:
		return ""
	var width := int(dp.get("measured_width", 0))
	# Gen3-h2d: gemessen, falls ein 8-GT/s-Punkt vorliegt.
	var h2d_gen3 := 0.0
	for pt in pts:
		if absf(float(pt.get("measured_speed_gts", 0.0)) - 8.0) <= 0.2 and bool(pt.get("link_available", true)):
			h2d_gen3 = float(point_pcie(pt).get("h2d_gbs", 0.0))
			break
	# Gen5-h2d: theoretisch × gemessene Gen4-Effizienz des Default-Punkts.
	var dp_theo := float(dp.get("theo_link_gbs", 0.0))
	var eff: float = (float(point_pcie(dp).get("h2d_gbs", 0.0)) / dp_theo) if dp_theo > 0.0 else 0.0
	var theo_gen5 := Config.theoretical_link_gbs(32.0, width)
	var h2d_gen5: float = theo_gen5 * eff
	var ws_gen3 := serial_wall_gbs(cpu_ref, h2d_gen3)
	var ws_gen5 := serial_wall_gbs(cpu_ref, h2d_gen5)
	var rows := PackedStringArray()
	var sts := stages_of(dp)
	sts.sort_custom(func(a, b): return int(a.get("mib", 0)) < int(b.get("mib", 0)))
	for st in sts:
		if stage_verdict(st, dp).get("code", "") != "staging":
			continue
		var meas: float = _opt(st).get("bw_wall_gbs", 0.0)
		rows.append("<tr class=\"main\"><td class=\"link\">%d</td><td>%.2f</td><td class=\"strong\">%s</td><td class=\"strong\">%s</td></tr>" % [
			int(st.get("mib", 0)), meas, _pred_cell(ws_gen3, meas), _pred_cell(ws_gen5, meas)])
	if rows.is_empty():
		return ""
	var gen3_disp := ("%.2f (gemessen)" % h2d_gen3) if h2d_gen3 > 0.0 else "n/a"
	var H := PackedStringArray()
	H.append("<h3>b) Godot-Standard (128 MiB Staging)</h3>")
	H.append("<p class=\"note\">Datenbasis: Messpunkt „%s\" (Staging %d MiB) bei %s. CPU-Kopie-Rate %.1f GB/s (Median nicht-stauender Stufen aller Punkte); h2d Gen3 %s, Gen5 ≈ %.1f (theo %.1f × Effizienz %.0f %%). Seriell-Modell 1/(1/CPU-Kopie + 1/h2d); Δ gegenüber gemessener Gen4-wall. Keine Messung — nur Erwartung.</p>" % [
		esc(dp.get("label", "")), int(dp.get("staging_max_mib", 0)), _link_str(dp), cpu_ref, gen3_disp, h2d_gen5, theo_gen5, eff * 100.0])
	H.append("<table class=\"grid pred\"><thead><tr><th>Stufe</th><th>gemessen Gen4</th><th>→ Gen3</th><th>→ Gen5</th></tr>")
	H.append("<tr class=\"units\"><th>MiB</th><th>GB/s</th><th>GB/s (Δ)</th><th>GB/s (Δ)</th></tr></thead><tbody>")
	for r in rows:
		H.append(r)
	H.append("</tbody></table>")
	return "\n".join(H)

static func _mibs_of(pt: Dictionary) -> Array:
	var out := []
	for st in stages_of(pt):
		out.append(int(st.get("mib", 0)))
	out.sort()
	return out

static func _style() -> String:
	return """<style>
:root{color-scheme:dark light}
body{font:15px/1.5 system-ui,sans-serif;max-width:1000px;margin:2rem auto;padding:0 1rem;background:#0f1216;color:#e6e9ee}
h1{font-size:1.5rem;margin:0 0 .2rem}
h2{font-size:1.1rem;margin:1.8rem 0 .5rem;border-bottom:1px solid #2a3340;padding-bottom:.25rem}
h3{font-size:1rem;margin:1.1rem 0 .1rem}
.sub{color:#9aa6b2;margin:.2rem 0 1rem}
code{background:#1b222b;padding:.05rem .3rem;border-radius:4px}
.threshold{background:#13202b;border-left:3px solid #4aa3df;padding:.6rem .9rem;border-radius:6px;font-weight:600}
.note{color:#9aa6b2}
.banner{background:#3a1212;border-left:3px solid #f06a6a;color:#f3c0c0;padding:.6rem .9rem;border-radius:6px;font-weight:600}
.warn{background:#2a2410;border-left:3px solid #f0b86a;color:#f0d6a6;padding:.3rem .6rem;border-radius:5px;font-size:.86rem;margin:.1rem 0 .5rem}
.point{margin:.3rem 0 1.2rem}
.point.godefault{border:1px solid #d8a34a;border-radius:8px;padding:.2rem .8rem .6rem;background:#1a1712}
.tag-default{display:inline-block;background:#3a2a12;color:#f0b86a;border-radius:6px;padding:.05rem .5rem;font-size:.72rem;margin-left:.5rem;vertical-align:middle}
.implausible{color:#f06a6a;font-weight:700}
.pmeta{color:#8b97a4;font-size:.84rem;margin:.1rem 0 .4rem}
table.grid{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums}
.grid th,.grid td{padding:.35rem .55rem;text-align:right}
.grid thead th{background:#1b222b;color:#c7d0da;font-weight:600;border-bottom:1px solid #2a3340}
.grid tr.units th{background:#151b22;color:#7f8b98;font-weight:400;font-size:.8rem;border-bottom:1px solid #2a3340}
.grid td.link,.grid th:first-child{text-align:left}
.grid td.strong{font-weight:700;color:#fff}
.grid tbody tr:nth-child(odd){background:#121820}
.gen{color:#7f8b98;font-size:.78rem;margin-left:.4rem}
.badge{display:inline-block;padding:.08rem .45rem;border-radius:10px;font-size:.78rem;font-weight:700}
.badge.pcie{background:#3a2a12;color:#f0b86a}
.badge.cpu{background:#122a3a;color:#6ab6f0}
.badge.render{background:#2a1230;color:#c78af0}
.badge.staging{background:#102a28;color:#5fd6c0}
.badge.unklar{background:#2a2a2a;color:#aaa}
.ratio{display:block;color:#7f8b98;font-size:.76rem}
.grid.pred{border:1px dashed #5a6b55;border-radius:6px}
.tag-pred{display:inline-block;background:#1f2a14;color:#9fcf6a;border:1px dashed #5a6b55;border-radius:6px;padding:.03rem .4rem;font-size:.74rem;margin-left:.4rem;vertical-align:middle}
.legend{color:#c7d0da}
.foot{color:#7f8b98;font-size:.82rem;margin-top:2rem}
</style>"""
