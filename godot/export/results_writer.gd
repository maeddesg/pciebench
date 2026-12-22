# SPDX-License-Identifier: GPL-3.0-or-later
extends RefCounted
class_name ResultsWriter
## Schreibt die Ergebnisse als JSON mit Zeitstempel nach godot/results.

static func save(data: Dictionary) -> String:
	return save_named(data, "wiese")

static func save_named(data: Dictionary, prefix: String) -> String:
	var abs_dir := ProjectSettings.globalize_path(Config.RESULTS_DIR)
	DirAccess.make_dir_recursive_absolute(abs_dir)
	var stamp := Time.get_datetime_string_from_system().replace(":", "-")
	var fname := Config.RESULTS_DIR + "/%s_%s.json" % [prefix, stamp]
	var f := FileAccess.open(fname, FileAccess.WRITE)
	if f == null:
		push_error("Kann Ergebnisdatei nicht schreiben: " + fname)
		return ""
	f.store_string(JSON.stringify(data, "\t"))
	f.close()
	return ProjectSettings.globalize_path(fname)
