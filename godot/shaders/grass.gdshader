// SPDX-License-Identifier: GPL-3.0-or-later
shader_type spatial;
render_mode cull_disabled, diffuse_burley;

// Wind-/Biege-Shader. Per-Instanz: COLOR (Farbe), INSTANCE_CUSTOM.x (Phase),
// INSTANCE_CUSTOM.y (Hoehe). Biegung nimmt zur Halmspitze zu (VERTEX.y in 0..1).

void vertex() {
	float phase = INSTANCE_CUSTOM.x;
	float t = TIME;
	float bend = VERTEX.y * VERTEX.y; // nichtlinear: Spitze biegt staerker
	VERTEX.x += sin(t * 1.6 + phase) * 0.16 * bend;
	VERTEX.z += cos(t * 1.25 + phase * 0.7) * 0.09 * bend;
}

void fragment() {
	ALBEDO = COLOR.rgb;
	ROUGHNESS = 0.92;
	SPECULAR = 0.1;
}
