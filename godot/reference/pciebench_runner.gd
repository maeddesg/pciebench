# SPDX-License-Identifier: GPL-3.0-or-later
extends RefCounted
class_name PciebenchReference
## Ruft am Ende optional ./pciebench -t h2d -j als DMA-Referenz auf und parst das JSON.

static func run_h2d() -> Dictionary:
	return run("h2d", 0)

## Beliebigen Test mit optionaler Dauer (-d) ausfuehren. duration_s<=0 -> pciebench-Default.
static func run(test: String, duration_s: int) -> Dictionary:
	var path := Config.pciebench_path()
	if not FileAccess.file_exists(path):
		return {"ok": false, "error": "pciebench nicht gefunden: " + path}
	var args: Array = ["-t", test, "-j"]
	if duration_s > 0:
		args.append("-d")
		args.append(str(duration_s))
	var output: Array = []
	var code := OS.execute(path, args, output, false)
	var text := "\n".join(output)
	if code != 0:
		return {"ok": false, "error": "exit %d" % code, "raw": text}
	# JSON aus der Ausgabe herausloesen (falls Begleittext dabei ist).
	var start := text.find("{")
	var stop := text.rfind("}")
	if start >= 0 and stop > start:
		text = text.substr(start, stop - start + 1)
	var parsed = JSON.parse_string(text)
	if parsed == null or typeof(parsed) != TYPE_DICTIONARY:
		return {"ok": false, "error": "JSON nicht parsebar", "raw": text}
	# Alle Ergebniszeilen nach Testnamen indizieren (rebar liefert rebar_write/rebar_read).
	var by_test := {}
	if parsed.has("results"):
		for r in parsed["results"]:
			if typeof(r) == TYPE_DICTIONARY and r.has("test"):
				by_test[r["test"]] = r
	return {"ok": true, "json": parsed, "h2d": by_test.get("h2d", {}), "results_by_test": by_test}
